/*
 * Lightweight virtual thermal budget (energy-bucket) daemon for HiMedia RK3368.
 *
 * The RK3368 SoC on this board has no working TSADC temperature sensor, and
 * sustained 8-core load at 1200+1416 MHz (1.30 V) overheats the RK808 PMIC
 * (TSD = 140 C) within ~27-31 s without active cooling.
 *
 * This daemon models accumulated heat relative to the 10-minute-verified
 * passive steady-state baseline (cpu0=1008 + cpu4=1200 MHz @ 1.175 V):
 *
 *   P_rel = (V / 1.175)^2 * ((f_l * u_l + f_b * u_b) / (1008000 + 1200000))
 *   E    <- clamp(E + (P_rel - P_SAFE) * dt, 0, E_MAX)
 *
 * Short bursts and light/single-cluster loads (<= 4 cores) run at full
 * 1200+1416 MHz (1.30 V). Once E reaches E_HIGH (~1.5 s of full 8-core
 * 1200+1416 load, using 2x charge weighting when P_rel >= 1.35),
 * scaling_max_freq is capped to 1008+1200 MHz (1.175 V). After load drops
 * and E drains to E_LOW, full boost is restored.
 *
 * Build (cross):
 *   aarch64-linux-gnu-gcc -O2 -Wall -Wextra -o thermal-budget tools/thermal_budget.c
 */
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define CPU0_CUR_FREQ  "/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq"
#define CPU4_CUR_FREQ  "/sys/devices/system/cpu/cpu4/cpufreq/scaling_cur_freq"
#define CPU0_MAX_FREQ  "/sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq"
#define CPU4_MAX_FREQ  "/sys/devices/system/cpu/cpu4/cpufreq/scaling_max_freq"
#define REGULATOR_DIR  "/sys/class/regulator"
#define PROC_STAT      "/proc/stat"

#define BOOST_L_KHZ    "1200000\n"
#define BOOST_B_KHZ    "1416000\n"
#define SAFE_L_KHZ     "1008000\n"
#define SAFE_B_KHZ     "1200000\n"

#define BASE_V_UV      1175000.0
#define BASE_FREQ_SUM  (1008000.0 + 1200000.0)
#define P_SAFE         0.95   /* slight margin under verified 604 s baseline */
#define P_SPIKE        1.35   /* full 8-core 1.30 V wall -> 2x charge rate */
#define E_HIGH         1.50   /* ~1.5 s of full 8-core 1200+1416 @ 1.30 V */
#define E_LOW          0.00   /* fully drain before restoring boost */
#define E_MAX          4.00   /* cap accumulated debt for quick recovery */
#define POLL_NS        200000000L /* 200 ms */
#define NUM_CPUS       8

static volatile sig_atomic_t running = 1;

struct cpu_times {
    unsigned long long total;
    unsigned long long idle;
};

static void handle_sig(int sig) {
    (void)sig;
    running = 0;
}

static void write_str(const char *path, const char *val) {
    int fd = open(path, O_WRONLY);
    if (fd < 0)
        return;
    (void)!write(fd, val, strlen(val));
    close(fd);
}

static unsigned long long read_ull(const char *path) {
    char buf[64];
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return 0;
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 0)
        return 0;
    buf[n] = '\0';
    return strtoull(buf, NULL, 10);
}

static int find_vdd_arm(char *out, size_t out_sz) {
    DIR *d = opendir(REGULATOR_DIR);
    if (!d)
        return -1;
    struct dirent *ent;
    char path[512];
    char name[64];
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "regulator.", 10) != 0)
            continue;
        snprintf(path, sizeof(path), REGULATOR_DIR "/%s/name", ent->d_name);
        int fd = open(path, O_RDONLY);
        if (fd < 0)
            continue;
        ssize_t n = read(fd, name, sizeof(name) - 1);
        close(fd);
        if (n <= 0)
            continue;
        name[n] = '\0';
        name[strcspn(name, "\r\n")] = '\0';
        if (strcmp(name, "vdd_arm") == 0) {
            snprintf(out, out_sz, REGULATOR_DIR "/%s/microvolts", ent->d_name);
            closedir(d);
            return 0;
        }
    }
    closedir(d);
    return -1;
}

static int read_cpu_times(struct cpu_times t[NUM_CPUS]) {
    FILE *fp = fopen(PROC_STAT, "r");
    if (!fp)
        return -1;
    char line[256];
    int found = 0;
    while (fgets(line, sizeof(line), fp)) {
        int id;
        unsigned long long user, nice, sys, idle, iowait, irq, softirq, steal;
        if (sscanf(line, "cpu%d %llu %llu %llu %llu %llu %llu %llu %llu",
                   &id, &user, &nice, &sys, &idle, &iowait, &irq, &softirq, &steal) == 9) {
            if (id >= 0 && id < NUM_CPUS) {
                t[id].idle = idle + iowait;
                t[id].total = user + nice + sys + idle + iowait + irq + softirq + steal;
                found++;
            }
        }
    }
    fclose(fp);
    return (found == NUM_CPUS) ? 0 : -1;
}

static double monotonic_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static void apply_limits(int throttled) {
    if (throttled) {
        write_str(CPU0_MAX_FREQ, SAFE_L_KHZ);
        write_str(CPU4_MAX_FREQ, SAFE_B_KHZ);
    } else {
        write_str(CPU0_MAX_FREQ, BOOST_L_KHZ);
        write_str(CPU4_MAX_FREQ, BOOST_B_KHZ);
    }
}

int main(int argc, char **argv) {
    int verbose = (argc > 1 && strcmp(argv[1], "-v") == 0);
    setvbuf(stderr, NULL, _IONBF, 0);

    signal(SIGTERM, handle_sig);
    signal(SIGINT, handle_sig);

    char vdd_path[512] = {0};
    if (find_vdd_arm(vdd_path, sizeof(vdd_path)) != 0) {
        fprintf(stderr, "thermal-budget: warning: vdd_arm regulator not found, assuming 1.30 V when boosted\n");
    } else {
        fprintf(stderr, "thermal-budget: using %s\n", vdd_path);
    }

    struct cpu_times prev[NUM_CPUS] = {0};
    struct cpu_times curr[NUM_CPUS] = {0};
    read_cpu_times(prev);
    double last_t = monotonic_sec();

    double energy = 0.0;
    int throttled = 0;
    apply_limits(0);
    fprintf(stderr, "thermal-budget: started (BOOST=1200+1416, SAFE=1008+1200, E_HIGH=%.1f, E_LOW=%.1f)\n",
            E_HIGH, E_LOW);

    struct timespec ts = { .tv_sec = 0, .tv_nsec = POLL_NS };
    while (running) {
        nanosleep(&ts, NULL);
        double now = monotonic_sec();
        double dt = now - last_t;
        last_t = now;
        if (dt <= 0.0 || dt > 5.0)
            dt = 0.2;

        if (read_cpu_times(curr) != 0)
            continue;

        unsigned long long dl_tot = 0, dl_busy = 0;
        unsigned long long db_tot = 0, db_busy = 0;
        for (int i = 0; i < 4; i++) {
            unsigned long long dtot = (curr[i].total >= prev[i].total) ? (curr[i].total - prev[i].total) : 0;
            unsigned long long didle = (curr[i].idle >= prev[i].idle) ? (curr[i].idle - prev[i].idle) : 0;
            dl_tot += dtot;
            dl_busy += (dtot >= didle) ? (dtot - didle) : 0;
        }
        for (int i = 4; i < 8; i++) {
            unsigned long long dtot = (curr[i].total >= prev[i].total) ? (curr[i].total - prev[i].total) : 0;
            unsigned long long didle = (curr[i].idle >= prev[i].idle) ? (curr[i].idle - prev[i].idle) : 0;
            db_tot += dtot;
            db_busy += (dtot >= didle) ? (dtot - didle) : 0;
        }
        memcpy(prev, curr, sizeof(prev));

        double u_l = (dl_tot > 0) ? ((double)dl_busy / (double)dl_tot) : 0.0;
        double u_b = (db_tot > 0) ? ((double)db_busy / (double)db_tot) : 0.0;
        unsigned long long f_l = read_ull(CPU0_CUR_FREQ);
        unsigned long long f_b = read_ull(CPU4_CUR_FREQ);
        unsigned long long v_uv = vdd_path[0] ? read_ull(vdd_path) : (throttled ? 1175000ULL : 1300000ULL);
        if (v_uv == 0)
            v_uv = throttled ? 1175000ULL : 1300000ULL;

        double v_ratio = (double)v_uv / BASE_V_UV;
        double p_rel = (v_ratio * v_ratio) *
                       (((double)f_l * u_l + (double)f_b * u_b) / BASE_FREQ_SUM);

        double delta_p = p_rel - P_SAFE;
        if (delta_p > 0.0 && p_rel >= P_SPIKE)
            delta_p *= 2.0;

        energy += delta_p * dt;
        if (energy < 0.0)
            energy = 0.0;
        if (energy > E_MAX)
            energy = E_MAX;

        if (!throttled && energy >= E_HIGH) {
            throttled = 1;
            apply_limits(1);
            fprintf(stderr, "thermal-budget: BOOST -> SAFE (energy=%.2f, p_rel=%.2f, u=%.2f/%.2f, f=%llu/%llu, v=%llu)\n",
                    energy, p_rel, u_l, u_b, f_l, f_b, v_uv);
        } else if (throttled && energy <= E_LOW) {
            throttled = 0;
            apply_limits(0);
            fprintf(stderr, "thermal-budget: SAFE -> BOOST (energy=%.2f, p_rel=%.2f, u=%.2f/%.2f, f=%llu/%llu, v=%llu)\n",
                    energy, p_rel, u_l, u_b, f_l, f_b, v_uv);
        } else if (verbose) {
            fprintf(stderr, "thermal-budget: [%s] energy=%.2f p_rel=%.2f u=%.2f/%.2f f=%llu/%llu v=%llu\n",
                    throttled ? "SAFE" : "BOOST", energy, p_rel, u_l, u_b, f_l, f_b, v_uv);
        }
    }

    /* Fail safe on exit: never leave the SoC uncapped without monitoring. */
    apply_limits(1);
    fprintf(stderr, "thermal-budget: stopped, restored safe cap 1008+1200\n");
    return 0;
}

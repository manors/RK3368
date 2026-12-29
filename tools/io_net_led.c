/*
 * Lightweight native activity LED daemon for HiMedia RK3368 bi-color LED.
 * Monitors eMMC (/sys/block/mmcblk0/stat) and all non-lo network interfaces
 * (/sys/class/net/ * /statistics/{rx,tx}_bytes), pulsing the red LED on activity
 * while leaving it blue when idle.
 *
 * Build (cross):
 *   aarch64-linux-gnu-gcc -O2 -Wall -Wextra -o io-net-led tools/io_net_led.c
 */
#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define LED_TRIGGER    "/sys/class/leds/himedia:red:activity/trigger"
#define LED_BRIGHTNESS "/sys/class/leds/himedia:red:activity/brightness"
#define DISK_STAT      "/sys/block/mmcblk0/stat"
#define NET_DIR        "/sys/class/net"
#define POLL_NS        50000000L /* 50 ms */
#define NET_THRESHOLD  512ULL    /* >= 512 B / 50 ms (~10 KiB/s) */
#define DISK_THRESHOLD 16ULL     /* >= 16 sectors (8 KiB) / 50 ms */

static volatile sig_atomic_t running = 1;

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

static unsigned long long read_disk(int fd) {
    char buf[512];
    if (fd < 0)
        return 0;
    ssize_t n = pread(fd, buf, sizeof(buf) - 1, 0);
    if (n <= 0)
        return 0;
    buf[n] = '\0';

    unsigned long long f[7] = {0};
    if (sscanf(buf, "%llu %llu %llu %llu %llu %llu %llu",
               &f[0], &f[1], &f[2], &f[3], &f[4], &f[5], &f[6]) < 7)
        return 0;
    return f[2] + f[6]; /* sectors read + sectors written */
}

static unsigned long long read_net(void) {
    DIR *d = opendir(NET_DIR);
    if (!d)
        return 0;
    unsigned long long total = 0;
    struct dirent *ent;
    char path[512];
    while ((ent = readdir(d)) != NULL) {
        if (ent->d_name[0] == '.' || strcmp(ent->d_name, "lo") == 0)
            continue;
        snprintf(path, sizeof(path), NET_DIR "/%s/statistics/rx_bytes", ent->d_name);
        total += read_ull(path);
        snprintf(path, sizeof(path), NET_DIR "/%s/statistics/tx_bytes", ent->d_name);
        total += read_ull(path);
    }
    closedir(d);
    return total;
}

int main(void) {
    signal(SIGTERM, handle_sig);
    signal(SIGINT, handle_sig);

    write_str(LED_TRIGGER, "none\n");

    int led_fd = open(LED_BRIGHTNESS, O_WRONLY);
    if (led_fd < 0) {
        perror("open " LED_BRIGHTNESS);
        return 1;
    }
    int disk_fd = open(DISK_STAT, O_RDONLY);

    unsigned long long last_disk = read_disk(disk_fd);
    unsigned long long last_net = read_net();
    int state = 0;
    (void)!write(led_fd, "0\n", 2);

    struct timespec ts = { .tv_sec = 0, .tv_nsec = POLL_NS };
    while (running) {
        nanosleep(&ts, NULL);
        unsigned long long d = read_disk(disk_fd);
        unsigned long long n = read_net();
        unsigned long long dd = (d >= last_disk) ? (d - last_disk) : 0;
        unsigned long long dn = (n >= last_net)  ? (n - last_net)  : 0;
        int active = (dd >= DISK_THRESHOLD) || (dn >= NET_THRESHOLD);
        last_disk = d;
        last_net = n;

        int new_state = (active && state == 0) ? 1 : 0;
        if (new_state != state) {
            (void)!write(led_fd, new_state ? "1\n" : "0\n", 2);
            state = new_state;
        }
    }

    (void)!write(led_fd, "0\n", 2);
    if (disk_fd >= 0)
        close(disk_fd);
    close(led_fd);
    return 0;
}

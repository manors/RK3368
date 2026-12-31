/*
 * Adapt RK3368 VOP WIN0 to the live display timing (e.g. 720p or 1080p)
 * while keeping the Linux simpledrm framebuffer fixed at 1280x720 ARGB8888
 * at 0x3dc00000. Uses WIN0's built-in hardware scaler when dst != 1280x720,
 * so switching monitors never requires rebuilding the DTB.
 *
 * Requires CONFIG_STRICT_DEVMEM=n.
 */
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <unistd.h>

#define VOP_BASE            0xff930000UL
#define VOP_SIZE            0x1000UL
#define HDMI_PHY_BASE       0xff98c000UL
#define HDMI_PHY_SIZE       0x1000UL
#define HDMI_PHY_CONF0      0x0000
#define HDMI_PHY_STAT0      0x0010

#define REG_CFG_DONE        0x0000
#define WIN0_CTRL0          0x0030
#define WIN0_CTRL1          0x0034
#define WIN0_VIR            0x003c
#define WIN0_YRGB_MST       0x0040
#define WIN0_ACT_INFO       0x0048
#define WIN0_DSP_INFO       0x004c
#define WIN0_DSP_ST         0x0050
#define WIN0_SCL_FACTOR_Y   0x0054
#define WIN0_SCL_FACTOR_C   0x0058
#define DSP_HACT_ST_END     0x018c
#define DSP_VACT_ST_END     0x0194

#define FB_ADDR             0x3dc00000U
#define SRC_W               1280U
#define SRC_H               720U

static inline uint32_t vop_read(volatile uint8_t *base, uint32_t off) {
    return *(volatile uint32_t *)(base + off);
}

static inline void vop_write(volatile uint8_t *base, uint32_t off, uint32_t val) {
    *(volatile uint32_t *)(base + off) = val;
}

/*
 * On cold boot, U-Boot can power up the DW-HDMI PHY before clocks/sink
 * termination settle, leaving either RX_SENSE0..3=0 (STAT0 == 0x03) or
 * the PHY TMDS output state machine stuck even when STAT0 == 0xf3.
 * Whenever HPD is high, unconditionally toggling PDDQ/TXPWRON via
 * HDMI_PHY_CONF0 (0x10 -> 50 ms -> restore) resets the link cleanly on
 * both 720p and 1080p monitors.
 */
static void ensure_hdmi_phy_ready(int fd) {
    volatile uint8_t *phy = mmap(NULL, HDMI_PHY_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, HDMI_PHY_BASE);
    if (phy == MAP_FAILED) {
        perror("mmap HDMI_PHY");
        return;
    }

    uint32_t conf0 = vop_read(phy, HDMI_PHY_CONF0);
    uint32_t stat0 = vop_read(phy, HDMI_PHY_STAT0);
    if (stat0 & 0x02U) {
        uint32_t restore = (conf0 & 0x08U) ? conf0 : 0x2eU;
        printf("hdmi: re-triggering PHY (conf0=0x%02x stat0=0x%02x)\n", conf0, stat0);
        vop_write(phy, HDMI_PHY_CONF0, 0x10U); /* PDDQ=1, TXPWRON=0 */
        usleep(50000);
        vop_write(phy, HDMI_PHY_CONF0, restore);

        unsigned int waited_ms = 0;
        for (int i = 0; i < 20; i++) {
            usleep(50000);
            waited_ms += 50;
            stat0 = vop_read(phy, HDMI_PHY_STAT0);
            if ((stat0 & 0xf3U) == 0xf3U)
                break;
        }
        printf("hdmi: post-toggle stat0=0x%02x (%u ms)\n", stat0, waited_ms);
    } else {
        printf("hdmi: no HPD (conf0=0x%02x stat0=0x%02x), skipping PHY toggle\n", conf0, stat0);
    }

    munmap((void *)phy, HDMI_PHY_SIZE);
}

int main(void) {
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd < 0) {
        perror("open /dev/mem");
        return 1;
    }

    volatile uint8_t *vop = mmap(NULL, VOP_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, VOP_BASE);
    if (vop == MAP_FAILED) {
        perror("mmap VOP");
        close(fd);
        return 1;
    }

    uint32_t hact = vop_read(vop, DSP_HACT_ST_END);
    uint32_t vact = vop_read(vop, DSP_VACT_ST_END);
    uint32_t hst = (hact >> 16) & 0x1fff;
    uint32_t hend = hact & 0x1fff;
    uint32_t vst = (vact >> 16) & 0x1fff;
    uint32_t vend = vact & 0x1fff;
    uint32_t dst_w = (hend > hst) ? (hend - hst) : 0;
    uint32_t dst_h = (vend > vst) ? (vend - vst) : 0;

    printf("before: ctrl0=0x%08x vir=0x%08x mst=0x%08x act=0x%08x dsp=0x%08x st=0x%08x\n",
           vop_read(vop, WIN0_CTRL0), vop_read(vop, WIN0_VIR),
           vop_read(vop, WIN0_YRGB_MST), vop_read(vop, WIN0_ACT_INFO),
           vop_read(vop, WIN0_DSP_INFO), vop_read(vop, WIN0_DSP_ST));
    printf("timing: hst=%u hend=%u vst=%u vend=%u => dst %ux%u (src %ux%u)\n",
           hst, hend, vst, vend, dst_w, dst_h, SRC_W, SRC_H);

    if (dst_w < 320 || dst_h < 200 || dst_w > 4096 || dst_h > 2160) {
        fprintf(stderr, "unexpected active timing, aborting\n");
        munmap((void *)vop, VOP_SIZE);
        close(fd);
        return 1;
    }

    /* WIN0_CTRL0: bit0=en, bits[3:1]=format (0=ARGB8888), bits[7:5]=lb_mode */
    uint32_t lb_mode = (SRC_W <= 1280U) ? 5U : (SRC_W <= 1920U) ? 4U : (SRC_W <= 2560U) ? 3U : 2U;
    uint32_t ctrl0 = vop_read(vop, WIN0_CTRL0);
    ctrl0 = (ctrl0 & ~(0x0eU | (0x07U << 5))) | 0x01U | (lb_mode << 5); /* enable + ARGB8888 + lb_mode */

    /*
     * Rockchip RK3368 VOP scale factor formula (from drivers/gpu/drm/rockchip):
     *   SCALE_NONE (0): 0x1000
     *   SCALE_UP   (1): ((src - 1) << 16) / (dst - 1)   (GET_SCL_FT_BIC)
     *   SCALE_DOWN (2): ((src - 1) << 12) / (dst - 1)   (GET_SCL_FT_BILI_DN)
     */
    uint32_t hmode = (dst_w > SRC_W) ? 1U : ((dst_w < SRC_W) ? 2U : 0U);
    uint32_t vmode = (dst_h > SRC_H) ? 1U : ((dst_h < SRC_H) ? 2U : 0U);
    uint32_t scl_x = (hmode == 1U) ? (((SRC_W - 1U) << 16) / (dst_w - 1U))
                   : (hmode == 2U) ? (((SRC_W - 1U) << 12) / (dst_w - 1U))
                   : 0x1000U;
    uint32_t scl_y = (vmode == 1U) ? (((SRC_H - 1U) << 16) / (dst_h - 1U))
                   : (vmode == 2U) ? (((SRC_H - 1U) << 12) / (dst_h - 1U))
                   : 0x1000U;
    uint32_t scl = (scl_y << 16) | (scl_x & 0xffffU);

    uint32_t ctrl1 = vop_read(vop, WIN0_CTRL1);
    ctrl1 = (ctrl1 & ~(0x0fU << 16)) | (hmode << 16) | (vmode << 18);

    uint32_t act_info = ((SRC_H - 1U) << 16) | (SRC_W - 1U);
    uint32_t dsp_info = ((dst_h - 1U) << 16) | (dst_w - 1U);
    uint32_t vir = (vop_read(vop, WIN0_VIR) & ~0xffffU) | SRC_W;
    uint32_t st = (vst << 16) | hst;

    vop_write(vop, WIN0_CTRL0, ctrl0);
    vop_write(vop, WIN0_CTRL1, ctrl1);
    vop_write(vop, WIN0_VIR, vir);
    vop_write(vop, WIN0_YRGB_MST, FB_ADDR);
    vop_write(vop, WIN0_ACT_INFO, act_info);
    vop_write(vop, WIN0_DSP_INFO, dsp_info);
    vop_write(vop, WIN0_DSP_ST, st);
    vop_write(vop, WIN0_SCL_FACTOR_Y, scl);
    vop_write(vop, WIN0_SCL_FACTOR_C, scl);
    vop_write(vop, REG_CFG_DONE, 1);

    printf("after:  ctrl0=0x%08x ctrl1=0x%08x vir=0x%08x mst=0x%08x act=0x%08x dsp=0x%08x st=0x%08x scl=0x%08x\n",
           ctrl0, ctrl1, vir, FB_ADDR, act_info, dsp_info, st, scl);

    munmap((void *)vop, VOP_SIZE);
    ensure_hdmi_phy_ready(fd);
    close(fd);
    return 0;
}

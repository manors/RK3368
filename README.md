# RK3368 Mainline Linux Bring-up (HiMedia TV Box)

为老款海美迪（HiMedia）RK3368 电视盒（1 GiB RAM / 7.22 GiB eMMC）适配并持久化 **主线 Linux 6.12 LTS** 与 **Debian 13 (`trixie`) arm64** 无头（headless）系统的逆向分析笔记、设备树、内核配置及构建工具集。

**核心目标**：零内核源码补丁运行主线 Linux，释放老旧 Android 3.10.0 系统限制，获得可长期维护的现代 Linux 环境。

---

## 已验证特性

- **CPU**：8× Cortex-A53（PSCI v1.0），全部在线
- **内存 / Swap**：`963 MiB` RAM（开机约 `819 MiB` 可用）+ `481 MiB` `zram0`（内置 `lzo-rle`）
- **存储 (eMMC)**：`7.22 GiB` eMMC，已持久化重建为干净的 **8 分区布局**（`uboot`/`trust`/`misc` 原位不动，独立 `4M` `baseparamer` 与 `16M` `logo`，等大 `32M` `boot`/`recovery`），`rootfs` 约 **`7.0 GiB`（可用 `5.9 GiB`）**
- **PMIC (`rk808`)**：14 路 regulator 全部正常注册并启用（纯 DTS `input-enable;` 修复 IRQ 方向冲突）
- **硬件复位**：通过独立 `cru_srst`（`0xff760280 = 0xfdb9`）`syscon-reboot` 节点绕过 2015 版 BL3-1 PSCI 挂起，`reboot` 命令秒级硬复位
- **网络**：
  - 有线网卡 `end0`：RMII + `ICPlus IP101G`（`stmmac-0:01`）
  - USB Wi-Fi `wlx<MAC>`：`05e3:0608` Hub + `0bda:0179`（Realtek RTL8188EU，主线 `rtl8xxxu` 原生驱动，开机自动加载固件）
  - 通过 DTS `vcc_host`（`GPIO0_PA4` 高有效）与 `vcc_wifi`（`GPIO3_PA5` 低有效）常开 regulator 保证冷热启动均自动枚举
- **启动链**：原厂 2014.10 U-Boot 补丁至 `bootdelay=1`（可串口中断进入 `rkboot #`），`recovery`（`mmcblk0p7`）保留与 `boot`（`mmcblk0p6`）同款的 Linux 6.12 救援内核，全程 `systemd --failed` 为 `0` 项
  - **物理救砖键**：按住板载恢复按钮上电可进入 RockUSB 刷机模式（接 USB 主机时）；未接 USB 或等待超时（`Usb Timeout, Return for boot recovery!`）后会自动引导 `recovery` 分区
- **红外与指示灯**：`gpio-ir-receiver`（`GPIO3_PD6`，NEC 协议已 udev 持久化）实测通过；三脚双色电源灯（`GPIO3_PD5`）由轻量 C 守护进程 `io-net-led` 驱动（空闲蓝灯，eMMC/网络活动按 `512 B / 50 ms` 门限闪烁红灯）
- **网络对时**：已启用 `systemd-timesyncd`（`ntp.aliyun.com` / `ntp.tencent.com` / `pool.ntp.org`），解决无 RTC 电池导致的 `apt` 证书错误
- **HDMI 控制台显示（零内核源码补丁）**：通过在主线 DTS 中补齐原厂 U-Boot 识别的最小占位节点（`/fb`、`lcdc0`、`hdmi@ff980000`、`display-timings/timing1`）点亮 HDMI，配合 `1280×720` `simpledrm`（`16 MiB` 预留内存）与 `vop_fb_init.c` 自动识别实际时序做硬件缩放（自适应 `720p`/`1080p`），并在 `HPD=1` 时无条件 `50 ms` 翻转 `HDMI_PHY_CONF0` 实现冷启动自愈（U-Boot 侧跳过零延时 HPD 检测防止回落 CVBS `720×288`）

---

## 目录结构

```text
.
├── configs/
│   └── himedia_rk3368.fragment   # 基于 arm64 defconfig 的精简主线内核配置片段
├── doc/
│   ├── analysis.md               # 硬件分析、分区布局、静态 busybox 方案、踩坑记录与验收报告
│   ├── hardware-dts.md           # 原厂设备树与 boot.img / RSCE 格式对照参考
│   └── ttl_boot.log              # 原厂 TTL 引导日志
├── dts/
│   └── rk3368-himedia-box.dts    # 主线 Linux 6.12 设备树（零内核源码补丁）
├── overlay/                      # rootfs 静态配置与 systemd 单元覆盖层
│   ├── etc/                      # fstab、zramswap、networkd、journald、timesyncd、udev、systemd units
│   └── usr/local/sbin/           # 目标机辅助脚本（rtl8xxxu-rebind.sh）
├── src/                          # 目标机原生 C 程序与守护进程源码
│   ├── io_net_led.c              # 轻量原生 C 双色 LED 活动指示守护进程（eMMC + 网络 TX/RX）
│   ├── thermal_budget.c          # 轻量原生 C 虚拟热预算（漏桶降频）守护进程
│   └── vop_fb_init.c             # 轻量原生 C VOP WIN0 扩屏与 HDMI 冷启动自愈工具
├── tools/                        # 宿主机构建 / 打包 / 补丁 / 串口辅助脚本
│   ├── build_busybox_static.sh   # 交叉编译静态 aarch64 busybox（补齐原厂 Android 缺失工具）
│   ├── build_debian_rootfs.sh    # 构建 Debian 13 (trixie) arm64 rootfs 及可选 ext4 镜像
│   ├── build_kernel.sh           # 一键拉取/编译 Linux 6.12 LTS、DTB 并打包 boot.img
│   ├── pack_rk_boot.py           # Rockchip 2014.10 兼容 boot.img 打包器（16K 页 + RSCE + 空 cpio）
│   ├── patch_uboot_bootdelay.py  # U-Boot bootdelay 补丁工具（含 CRC32/SHA1 重算）
│   └── uboot_boot_recovery.py    # 串口重启并中断 U-Boot 进入 rkboot # / 启动 recovery 的辅助脚本
├── .gitignore                    # 忽略 backup/、镜像与构建产物
└── README.md
```

---

## `tools/` 工具介绍

| 脚本 | 作用 | 常用命令 |
| :--- | :--- | :--- |
| `build_kernel.sh` | 拉取 `linux-6.12.y`、合并 `himedia_rk3368.fragment`、编译 `Image` 与 `rk3368-himedia-box.dtb` 并打包为 `boot.img` | `bash tools/build_kernel.sh`（仅改 DTS 时可加 `DTB_ONLY=1`） |
| `pack_rk_boot.py` | 将未压缩 ARM64 `Image`、空 gzipped newc cpio ramdisk 与 Rockchip `RSCE`（含 `rk-kernel.dtb`）打包为 `ANDROID!` 16 KB 页 `boot.img` | `python3 tools/pack_rk_boot.py --kernel Image --dtb rk3368-himedia-box.dtb --out backup/boot.img` |
| `patch_uboot_bootdelay.py` | 校验原厂 `uboot.img` SHA256 后修补 4 份 `LOADER  ` 副本（`bootdelay`、跳过零延时 HDMI HPD 检测、放宽 PLL 锁定超时），自动重算 CRC32 和 SHA1 | `python3 tools/patch_uboot_bootdelay.py --in backup/partitions/uboot.img.gz --out backup/uboot_bootdelay1_hdmi.img --delay 1` |
| `build_busybox_static.sh` | 交叉编译静态 `aarch64` `busybox`（含 `dd`/`sha256sum`/`head`/`tar`/`gzip`/`nc` 等），供纯净原厂 Android `su` 下使用 | `bash tools/build_busybox_static.sh` |
| `src/io_net_led.c` | 原生 C 双色 LED 活动指示守护进程（`10 KB`、`~428K` 内存），监听 eMMC 与非 `lo` 网卡流量（门限 `512 B / 50 ms`） | `aarch64-linux-gnu-gcc -O2 -o io-net-led src/io_net_led.c` |
| `src/vop_fb_init.c` | 原生 C 工具（`13 KB`），读取 VOP 有效时序做 `WIN0` 硬件缩放适配 `720p`/`1080p`，并在 `HPD=1` 时翻转 `HDMI_PHY_CONF0`（`0x10 -> 50 ms -> 0x2e`）完成冷启动自愈 | `aarch64-linux-gnu-gcc -O2 -o vop-fb-init src/vop_fb_init.c` |
| `src/thermal_budget.c` | 原生 C 虚拟热预算守护进程（`19 KB`），按 `V^2 * f * load` 漏桶积分防止 RK808 无风扇持续满载过热复位 | `aarch64-linux-gnu-gcc -O2 -o thermal-budget src/thermal_budget.c` |
| `build_debian_rootfs.sh` | 基于 `debootstrap` + `qemu-aarch64-static` 构建 Debian 13 (`trixie`) arm64 rootfs，支持代理环境变量、`AUTH_KEYS` 与可选 `EXT4_OUT` | `sudo -E NO_CHECK_GPG=1 AUTH_KEYS=~/.ssh/authorized_keys EXT4_OUT=./backup/trixie_rootfs.img bash tools/build_debian_rootfs.sh` |
| `uboot_boot_recovery.py` | 向串口发送重启并连续发送 `Ctrl+C` 捕获 `rkboot #`，随后执行指定命令（如 `bootrk recovery`） | `python3 tools/uboot_boot_recovery.py --port /dev/ttyUSB0 --cmd "bootrk recovery"` |

> 所有脚本均运行在 x86_64 Linux / WSL 宿主机，默认将输出写入仓库下的 `backup/` 目录（已被 `.gitignore` 忽略），可通过环境变量覆盖。

---

## 后续开发指引

### 1. 从纯净原厂 Android 复现完整流程
原厂 Android (`Linux 3.10.0`) 连接 TTL（`ttyS1` / `115200 8N1`）执行 `su` 即可获 root，但无预装 SSH 且工具极度精简：
1. 在宿主机运行 `build_busybox_static.sh` 生成 `backup/busybox-aarch64-static`，通过 U 盘或 `adb` 放到盒子的 `/data/local/tmp/busybox` 并 `chmod +x`。
2. 使用 `/data/local/tmp/busybox dd` / `sha256sum` 完整备份原厂分区（至少保留 `uboot`、`trust`、`boot`、`recovery`、`baseparamer`、`hiprivate`）。
3. 使用 `patch_uboot_bootdelay.py --delay 1` 生成可打断且防 CVBS 回落的 U-Boot，写入 `mmcblk0p1` 并回读校验 SHA256。
4. 运行 `build_kernel.sh` 生成 `backup/boot_8p_720p.img`（约 `23.06 MiB`）；将 `logo_ceratopsian.bmp`（`3.52 MiB`）写入独立 `logo` 分区（`mmcblk0p5@24M`），内核先刷入 `recovery`（`mmcblk0p7@72M`）作为救援内核。
5. 运行 `build_debian_rootfs.sh`（设置 `EXT4_OUT=./backup/trixie_rootfs.img`）在宿主机直接生成 `640M` `ext4` 镜像（`LABEL=rootfs`）。
6. 用 `/data/local/tmp/busybox dd` 将 `trixie_rootfs.img` 写入 `/dev/block/mmcblk0` 的 `104M` 偏移（`mmcblk0p8` 起始位置），将 `boot_8p_720p.img` 写入 `mmcblk0p6@40M` 并回读校验。
7. 重启进入 Debian 13 后，执行 `resize2fs /dev/mmcblk0p8` 在线扩容至约 **`7.0 GiB`**。

具体示例命令与分区偏移说明见 [doc/analysis.md](doc/analysis.md)。

### 2. 日常内核与设备树迭代
- **只修改 DTS**（例如新增 LED、I2C/SPI/GPIO 外设）：编辑 `dts/rk3368-himedia-box.dts` 后执行 `DTB_ONLY=1 bash tools/build_kernel.sh`，几秒即可重新打包。
- **修改内核选项**：编辑 `configs/himedia_rk3368.fragment` 后执行 `bash tools/build_kernel.sh`。注意 `boot`/`recovery` 分区上限为 `32 MiB`，请勿开启无关平台或 `CONFIG_DEBUG_INFO`。
- **关键坑点**：
  - Rockchip `rk29xxnand` 会对 `mtdparts` 偏移自动加 `+4 MiB`，主线 `blkdevparts` 必须使用物理偏移（`uboot@8M`，`baseparamer@20M`，`logo@24M`，`boot@40M`，`recovery@72M`，`rootfs@104M`）。
  - 需保持 `CONFIG_PARTITION_ADVANCED=y` 与 `CONFIG_CMDLINE_FORCE=y`，防止旧 U-Boot 强制覆盖 `bootargs`。
  - 修改 `uboot` 或 `boot` 时务必先保留可启动的 `recovery` 分区与 `bootdelay=1`，避免变砖。

### 3. 可选扩展方向
- **RTC**：该设备无 RTC 电池，`hym8563` 探测报 `-6` 属正常现象，已由 `systemd-timesyncd` 网络对时覆盖。
- **Wi-Fi 管理与 DNS**：当前 `build_debian_rootfs.sh` 已内置 `systemd-networkd` 通配规则与 `wpa_supplicant`；如需更友好配置可安装 `systemd-resolved` 或 `network-manager`。
- **硬件按键 / 独立 Logo 定制**：更换开机 Logo 只需直接写入 `mmcblk0p5`（不超过 `8 MiB` 的 BMP），无需重打包内核。

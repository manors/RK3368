# RK3368 盒子逆向分析与主线化笔记

> 本文档记录 HiMedia RK3368 盒子的硬件分析结论、主线内核适配过程、分区持久化方案与踩坑记录。

---

## 一、设备与目标

- **目标**：为这台老款海美迪（HiMedia）RK3368 盒子适配并持久化较新的主线 Linux 内核（6.12 LTS），配合现代 Debian arm64 rootfs，打造一台**可稳定运行主线 Linux** 的无头（headless）设备。
- **调试条件**：
  - TTL 串口：`uart1`（`ttyS1`，`115200 8N1`，原厂 Android 下执行 `su` 可直接获取 root）

---

## 二、硬件组成（实测核验）

| 模块 | 实测信息 | 主线 Linux（6.x）兼容性 | 备注 |
| :--- | :--- | :--- | :--- |
| **SoC / CPU** | Rockchip RK3368，`8x Cortex-A53`（2 簇 × 4 核，`r0p3`，312–1512 MHz），Flags 含 `aes pmull sha1 sha2 crc32` | 原生支持 | AArch64 |
| **内存** | **990 MiB** 可用 + **508 MiB zram swap** | 原生支持 | U-Boot 显示 `128 MiB` 仅为自身内存池 |
| **存储 (eMMC)** | `NCard`（`manfid: 0x88`, `oemid: 0x0103`），`15,140,864` 扇区（**7.22 GiB**），16 分区 | 原生支持 | 无 NAND（`nandc` 探测失败） |
| **PMIC** | **`rk808`**（I2C `0-001b`） | 原生支持 | `0-0040`（`syr82x`）探测失败，未焊接 |
| **RTC** | **`hym8563`**（I2C `0-0051`） | 原生支持 | — |
| **CVBS** | **`gm7122_tve`**（I2C `1-0044`） | 无需关注 | 无头模式不用 |
| **串口控制台** | **`ttyS1`（`ff190000.serial`）** | 原生支持 | **不是常见的 `ttyS2`** |
| **有线网卡** | `ff290000.eth`（`stmmac`），**RMII**，TX delay `0x30`、RX delay `0x10`，PHY ID **`0x02430c54`**（IC+ IP101G/GR），MAC `<REDACTED>` | 原生支持（`icplus` / `CONFIG_ICPLUS_PHY`） | 百兆 RMII，切勿误配为 RGMII |
| **Wi-Fi** | USB **`0bda:0179`**（Realtek RTL8188EU，挂在 `05e3:0608` Hub 下），当前驱动 `rtl8188eu` | 原生支持（`rtl8xxxu`） | **已修正**：非 SDIO `rtl8189es` |
| **USB** | EHCI `ff500000` + OHCI `ff520000` + DWC OTG `ff580000` | 原生支持 | — |
| **GPU / VPU** | PowerVR Rogue G6110；RK VPU / HEVC | 主线无可用 GPU 加速驱动 | 无头 CLI 场景无需 GPU/硬解 |

### 启动链与原厂系统状态
- **U-Boot**：`2014.10-RK3368-10-00002-g19a1e56`（2015-11-26），Boot ver `2015-07-23#2.27`。
- **安全启动**：`SecureBootEn = 0, SecureBootLock = 0`（未锁定，允许自由替换内核/DTB/U-Boot）。
- **ATF / PSCI**：`PSCI v1.0`（standard PSCI v0.2 IDs），8 核全部正常拉起。
- **原厂内核**：`Linux 3.10.0 aarch64`（2015-11-19）。
- **原厂用户态**：**Android**（无预装 SSH / Debian 环境）。连接 TTL（`ttyS1`）进入 shell 后执行 `su` 可直接获得 root 权限，仅提供 Android `toolbox` 与非常有限的 `busybox` 工具集。
- **复现说明**：本文档后续设备端操作均基于 **原厂 Android + 交叉编译静态 `busybox`**（[build_busybox_static.sh](../tools/build_busybox_static.sh)，放至 `/data/local/tmp/busybox`），无需提前植入 Debian chroot 或 SSH。

### 原厂 Android（`su` + 静态 `busybox`）操作方案

静态编译 `busybox` 即可覆盖全部设备端命令，`ext4` 镜像打包则直接放在 x86_64 宿主机完成：

| 步骤 | 执行位置 | 依赖命令 |
| :--- | :--- | :--- |
| 备份分区 / 校验 | 原厂 Android（`su`） | `/data/local/tmp/busybox dd`、`sha256sum`、`gzip`、`nc`（或 U 盘中转） |
| 刷写 `uboot` / `boot` / `recovery` 并回读校验 | 原厂 Android（`su`） | `/data/local/tmp/busybox dd ... conv=fsync`、`head -c`、`sha256sum` |
| 构建 Debian 13 `ext4` 镜像 | x86_64 宿主机 | [build_debian_rootfs.sh](../tools/build_debian_rootfs.sh)（设置 `EXT4_OUT` 直接输出 `640M` `ext4` 镜像） |
| 写入 `rootfs` 至 `104M` 偏移（`mmcblk0p8`） | 原厂 Android（`su`） | `/data/local/tmp/busybox dd if=... of=/dev/block/mmcblk0 bs=1M seek=104 conv=fsync` |
| 在线扩容至 `7.0 GiB` | 启动后的 Debian 13 | `resize2fs /dev/mmcblk0p8`（系统已自带 `e2fsprogs`） |

示例（在原厂 Android TTL `su` 下，假设静态 `busybox` 位于 `/data/local/tmp/busybox`，镜像已通过 U 盘或 `busybox nc` 传至 `/data/local/tmp/`）：

```sh
BB=/data/local/tmp/busybox
# 1. 刷入 bootdelay=1（含 HDMI 防 CVBS 回落补丁）的 U-Boot 并回读校验
$BB dd if=/data/local/tmp/uboot_bootdelay1_hdmi.img of=/dev/block/mmcblk0p1 bs=1M conv=fsync
$BB sync
$BB sha256sum /dev/block/mmcblk0p1

# 2. 写入宿主机构建好的 Debian 13 ext4 镜像至 104M 偏移（mmcblk0p8 起始位置）
$BB dd if=/data/local/tmp/trixie_rootfs.img of=/dev/block/mmcblk0 bs=1M seek=104 conv=fsync

# 3. 写入 720p BMP 至 logo (mmcblk0p5)，主线内核至 boot (mmcblk0p6) 并回读校验
$BB dd if=/data/local/tmp/logo_ceratopsian.bmp of=/dev/block/mmcblk0p5 bs=1M conv=fsync
$BB dd if=/data/local/tmp/boot_8p_720p.img of=/dev/block/mmcblk0p6 bs=1M conv=fsync
$BB sync
$BB head -c $(wc -c < /data/local/tmp/boot_8p_720p.img) /dev/block/mmcblk0p6 | $BB sha256sum
```

---

## 三、eMMC 分区布局（`mmcblk0`）

| 分区 | 别名 | 大小 | 说明 |
| :--- | :--- | :--- | :--- |
| `mmcblk0p1` | `uboot` | 4M | 原厂 U-Boot（关键，勿覆盖） |
| `mmcblk0p2` | `trust` | 4M | ATF / PSCI 固件（关键，勿覆盖） |
| `mmcblk0p3` | `misc` | 4M | 启动控制标志 |
| `mmcblk0p4` | `boot` | 32M | 当前 `3.10.0` 内核 + ramdisk + dtb |
| `mmcblk0p5` | `recovery` | 32M | Recovery（测试新内核优先目标） |
| `mmcblk0p6` | `backup` | 112M | 原厂备份分区 |
| `mmcblk0p7` | `cache` | 128M | Android cache |
| `mmcblk0p8` | `system` | 1G | Android system |
| `mmcblk0p9` | `metadata` | 16M | Android metadata |
| `mmcblk0p10` | `baseparamer` | 4M | 基础硬件/显示参数 |
| `mmcblk0p11` | `userdata` | 2G | Android data |
| `mmcblk0p12` | `radical_update` | 64M | 升级分区 |
| `mmcblk0p13` | `logo` | 16M | 开机 Logo |
| `mmcblk0p14` | `hiinfo` | 16M | 厂商设备信息 |
| `mmcblk0p15` | `hiprivate` | 16M | 厂商私有参数（MAC/SN 等） |
| `mmcblk0p16` | `user` | 3.8G | 原厂用户数据分区 |

---

## 四、技术路线评估

1. **主线 Linux（6.1 / 6.6 / 6.12 LTS）+ Debian 12/13 arm64（推荐）**
   - 无头/控制台场景不依赖 PowerVR GPU 和 VPU 硬解。
   - 关键外设（8x A53、PSCI、`rk808`、`uart1`、`dwmmc`、`gmac RMII + IP101G/GR`、USB `0bda:0179` Wi-Fi、`hym8563`）均为主线原生支持。
   - 彻底摆脱 Android 残留与 `3.10.0` 内核 syscall 限制，1GB 内存利用率最大化。
2. **PX5 Linux 4.19 BSP 内核（备选）**
   - 与 RK3368 同源，Android 10 下自带 PowerVR KM/UM 与 VPU 支持；但在 Debian glibc 下闭源 Android Bionic GPU 用户态库无法直接使用，因此对无头 CLI 价值不大，仅作为主线适配受阻时的对照备选。
   - 相关参考仓库：`Crux4000/citaq-h10-android10`、`rockchip-linux/kernel`（官方原生最高 `4.4`）、`rockchip-linux/rkbin`。
3. **保留 3.10.0 内核（仅限过渡）**
   - 内核过老（2015 年），现代 `glibc`/运行时可能缺少关键 syscall（`getrandom`/`clone3`/`statx` 等），不适合作为长期方案。

---

## 五、踩坑记录

1. **仓库分支名误导**：`TinkerBoard-Android/rockchip-android-device-rockchip-rk3368a` 的 `android10-rk3399` 分支只是 device 配置仓库（不含完整内核源码），分支名是 Tinker Board 2（RK3399）统一同步 Android 10 SDK 时的命名。
2. **Wi-Fi 型号以 `lsusb` 为准**：原厂启动日志打印 `wifi_chip_type = rtl8189es`，但实际上那是公版 DTS 残留，SDIO 总线为空；真实 Wi-Fi 是 USB 的 **`0bda:0179`（RTL8188EU）**，主线可直接用 `rtl8xxxu`。
3. **串口不是 `ttyS2`**：该板控制台是 **`ttyS1`（`0xff190000`）**，写主线 DTS 时必须将 `stdout-path` 和 `console=` 指向 `uart1` / `ttyS1`。
4. **网卡是 RMII 而非 RGMII**：PHY ID 为 `0x02430c54`（IC+ IP101G/GR），需启用 `CONFIG_ICPLUS_PHY` 并配成 `rmii` 模式。
5. **U-Boot 的 `128 MiB` 不是物理内存**：实际传递给内核的 DDR bank 为 `1022 MB`（系统可用约 `990 MiB`）。
6. **传输性能提示**：通过 USB 2.4GHz Wi-Fi 拉取 7.22 GiB 整盘镜像耗时较长，大文件压缩建议放在宿主机侧执行（`dd` 走 SSH 流式传输，宿主机 `gzip -1` 压缩）。
7. **实时设备树打包坑点**：
   - `/proc/device-tree` 是指向 `/sys/firmware/devicetree/base` 的符号链接，直接 `tar -C /proc device-tree`（不加 `-h`）只会打包软链本身（136 字节）；应改为 `tar -C /sys/firmware/devicetree base`。
   - `base/tp-fw/tp_fw` 在 sysfs 中报告的长度与实际可读长度不一致（`File shrank by 123392 bytes; padding with zeros`），会导致 `tar` 返回退出码 `1`，需容忍退出码或排除该节点。
8. **主线 `arm64 defconfig` 体积超限**：默认 `defconfig` 编译出的 `Image` 高达 **45 MB**，超过 `32 MB` 的 `boot`/`recovery` 分区；裁剪非 Rockchip `ARCH_*` 及 `ACPI/PCI/DRM/SOUND/MEDIA` 后降至 **23 MB**（打包后 `22.42 MiB`）。
9. **配置片段依赖降级**：`CONFIG_DWMAC_ROCKCHIP` 和 `CONFIG_RTL8XXXU` 即使写了 `=y`，若上游依赖（`STMMAC_PLATFORM` / `RFKILL` / `CFG80211` / `MAC80211`）仍为 `=m`，会被 `olddefconfig` 自动降级为 `=m`；必须在 fragment 中同时显式设为 `=y`。
10. **eMMC 无 MBR/GPT 分区表 + Rockchip `+4 MiB` 偏移坑点**：
    - 实测 `mmcblk0` 前 512+ 字节为全零（无 MBR/GPT 签名）；`0x400000`（4M）与 `0x600000`（6M）存放 Rockchip `PARM`（`parameter`），**`uboot`（`LOADER  `）实际位于 `0x800000`（8M）**！
    - 老内核 `rk29xxnand` 会自动给所有 `mtdparts` 偏移加上 **`+4 MiB`（`0x2000` 扇区）**；主线使用 `blkdevparts=mmcblk0:...` 时必须使用真实物理偏移（`4M@8M(uboot),...,32M@52M(recovery),...,-(user)`，`user` 始于 `3528M`）。
    - 另外 `CONFIG_CMDLINE_PARTITION` 依赖 **`CONFIG_PARTITION_ADVANCED=y`**，缺它会被静默丢弃。
    - 主线需同时开启 `CONFIG_CMDLINE_FORCE=y` 覆盖原厂 2014.10 U-Boot 强行传入的旧 `bootargs`。
11. **原厂 U-Boot `bootdelay=0` 位置、强制覆盖与校验算法（已验证生效 `rkboot #`）**：
    - `uboot` 分区（4 MB）内含 **4 份完全相同的 1 MB `LOADER  ` 副本**（`@0x0`, `@0x100000`, `@0x200000`, `@0x300000`）。
    - 仅改默认环境变量 `+0x42489`（`bootdelay=0->5`）无效，因为 `board_late_init`（VA `0x20e408`）会强制将非零 `bootdelay` 重置为 `"0"`；且最终需在 `autoboot_command()`（VA `0x2110ac`，文件偏移 `+0x118ac`）将 `ldr w20, [x1, #2280]`（`0xb948e834`）改为 `mov w20, #5`（`0x528000b4`）。
    - 头部（`0x00..0x7ff`，payload 始于 `0x800`、长度 `0x54404`）两重校验均已通过 [patch_uboot_bootdelay.py](../tools/patch_uboot_bootdelay.py) 精确重算并在真机验证成功中断到 **`rkboot #`**（`Hit any key to stop autoboot:  5`）：
      - **CRC32**（`@0x18`）：Rockchip 自定义 MSB-first CRC32（`poly = 0x04c10db7`, `init = 0`，不取反）覆盖 `payload`。
      - **SHA1**（`@0x20`, 长度 `0x14`）：`SHA1(payload + load_addr_le32 + size_le32 + hash_len_le32)`。
12. **Rockchip 2014.10 `bootrk` 不接受空 ramdisk**：`ramdisk_size == 0` 会报 `ERROR: [rk_load_image_from_storage]: bootrk: failed to read ramdisk`；需要在 [pack_rk_boot.py](../tools/pack_rk_boot.py) 中默认塞入一个空的 gzipped newc cpio（仅含 `TRAILER!!!`）。
13. **`rk808` IRQ 引脚方向冲突与 14 路 regulator（已纯 DTS 完整修复并真机验证）**：
    - 在 `rkboot #` 下实测 `io -4 -r 0xff750000 -l 8` 得 `SWPORTA_DDR = 0x00401032`，bit 5（`GPIO0_A5` / `pmic_int`）与 bit 1（`GPIO0_A1` / `rtc_int`）均被原厂引导置为 output，导致主线 `gpio-rockchip` 拒绝锁成 IRQ。在 `pinctrl` 中添加 `input-enable;` 后零内核补丁解决。
    - `rk808` 的 `DCDC_REG3`（`vcc_ddr`）为硬件固定轨，不能写 `regulator-min/max-microvolt`。
    - `LDO_REG1`（`vcc_flash`）不写 `min/max` 保留硬件原值后 **14 路 regulator 全部注册成功、零 `rk808` 报错**（真机实测 `vcc_flash=2.2V`、`vdd10_lcd=1.0V`、`vdd_arm=1.1V`、`vdd_logic=1.1V`、`vcc_io=3.3V`、`vccio_sd=3.3V`、`vcca_33=3.3V`、`vdd_10=1.0V`、`vcca_18=1.8V`、`vcc_18=1.8V`、`vccio18_lcd=1.8V`）。
14. **RTL8188EU 固件缺失**：主线 `rtl8xxxu` 已原生识别 USB `0bda:0179`（RTL8188EU rev D），但需在 rootfs 中安装 `firmware-realtek` 提供 `/lib/firmware/rtlwifi/rtl8188eufw.bin`。
15. **老内核 `3.10.0` 缺失系统调用实锤**：串口日志中 Debian 12 的 `dropbear`、`bash`、`sync`、`ntpdig`、`ldconfig` 频繁触发 `do_ni_syscall`：
    - `syscall 278`（`getrandom`）
    - `syscall 293`（`rseq`）
    - `syscall 436`（`close_range`）
16. **2015 版 BL3-1 的 PSCI `SYSTEM_RESET` 挂起（已纯 DTS 解决并真机验证）**：在 `6.12` 中即使 `rk808` 正常，执行 `echo b > /proc/sysrq-trigger` 仍会卡在 `PSCI Affinity Map`（PSCI 优先级 `129` 压过了 `clk-rk3368` 注册的 CRU 复位 `128`）。通过新增独立节点 `cru_srst: syscon@ff760280` 与 `syscon-reboot`（`offset = <0x0>`, `value = <0xfdb9>`, `priority = <200>`）覆盖 PSCI 复位，**真机实测 `sysrq: Resetting` 秒级硬复位回到 `U-Boot 2014.10`**。
17. **Ubuntu 22.04 `qemu-aarch64-static` 构建 Debian 13 `trixie`**：需 `sudo -E NO_CHECK_GPG=1` 跳过过旧的宿主机 keyring；`second-stage` 中 `perl` 解析索引和 `libc-bin` 触发器在模拟环境下较慢，属正常现象。
18. **USB Hub 与 Wi-Fi 电源控制 GPIO（已纯 DTS 修复并真机验证）**：
    - 从原厂 `device-tree` 查得 `host_drv_gpio = <&gpio0 RK_PA4>`（**高有效**）控制板载 USB 2.0 Hub（`05e3:0608`）供电；`WIFI,poweren_gpio = <&gpio3 RK_PA5>`（**实测低有效**）控制 RTL8188EU（`0bda:0179`）供电。
    - 之前从 Android `3.10.0` 热重启到 `6.12` 时因原厂已拉高/拉低引脚而偶然正常；从 `recovery` 再次重启后 USB Hub/Wi-Fi 消失。
    - 在 [rk3368-himedia-box.dts](../dts/rk3368-himedia-box.dts) 中添加 `vcc_host`（`GPIO0_PA4` `enable-active-high` `regulator-always-on`）和 `vcc_wifi`（`GPIO3_PA5` `GPIO_ACTIVE_LOW` `regulator-always-on`）后，**每次重启均 2.94s 自动枚举并加载固件**。
19. **Debian 13 `systemd` 网卡可预测命名与 `.network` 权限**：
    - `eth0` 重命名为 `end0`，`wlan0` 重命名为 `wlx<MAC>`，需同步修改 `wpa_supplicant@<iface>.service` 与 `systemd-networkd` 匹配规则（`Name=end* eth*` / `Name=wl*`）。
    - `/etc/systemd/network/*.network` 权限必须为 `644`（若为 `600`，`systemd-network` 用户无法读取，接口会停留在 `unmanaged` 状态）。
20. **`zramswap.service` 报错 `Module zram not found`**：主线裁剪内核将 `zram` 编译为内置（`=y`），`/usr/sbin/zramswap` 无条件执行 `modprobe zram` / `modprobe -r zram` 导致失败；改为先检查 `[ -b "${SWAP_DEV}" ]` 与 `[ -d /sys/module/zram ]` 后即正常启用，同时内置算法为 `lzo-rle` / `lzo`（非 `zstd`）。
21. **无 `sudo` 环境下在目标机打包 `ext4` rootfs**：Android `3.10.0` 下的 loop 设备节点位于 `/dev/block/loop*`（`mount -o loop` 易失败）且 `/tmp` 仅为 64M tmpfs；直接在 `/`（剩余 3G）解压后使用 `mkfs.ext4 -F -L rootfs -m 1 -d <dir> <imgfile> 640M` 在用户态一次打包成功，无需 loop 挂载。

---

## 七、里程碑：主线 Linux 6.12.123 LTS + Debian 13.8 (`trixie`) 持久化完成（已验证）

- **内核**：`Linux 6.12.123-himedia-rk3368-dirty SMP PREEMPT aarch64`（**零内核源码补丁**），持久化刷入 `boot`（`mmcblk0p6`，SHA256 回读一致）；`recovery`（`mmcblk0p7`）保留同款内核作为救援；U-Boot 保持 `bootdelay=1`。
- **系统**：**Debian `13.8` (`trixie`) arm64**，`systemd` 启动至 `rk3368 login:` 全程（含前次关机）约 **19.9s**，**`systemctl --failed` 为 0 项**。
- **最终 eMMC 8 分区布局（`PARM` + `blkdevparts`，`0..104M` 4M 对齐，底层引导 → 静态配置/资源 → 双等大内核 → 系统数据）**：
  - `mmcblk0p1` `4M@8M(uboot)` — `bootdelay=1` + HDMI HPD 跳过 + PLL 超时放宽（原位不动）
  - `mmcblk0p2` `4M@12M(trust)` — ATF/BL3-1（原位不动）
  - `mmcblk0p3` `4M@16M(misc)` — 启动标志（原位不动）
  - `mmcblk0p4` `4M@20M(baseparamer)` — 48B 原始显示预设（`1920x1080@60` + `720x576i@50`；清零即可改为 EDID 自动协商）
  - `mmcblk0p5` `16M@24M(logo)` — 独立裸 BMP 开机 Logo（U-Boot `0x21851c` 直接读前 `8 MiB`，当前 `720p` BMP 占 `3.52 MiB`）
  - `mmcblk0p6` `32M@40M(boot)` — 持久化 Linux 6.12.123（剥离 Logo 后 **`23.06 MiB`**，余量 ~`9 MiB`）
  - `mmcblk0p7` `32M@72M(recovery)` — 救援 Linux 6.12.123（与 `boot` 等大，**`23.06 MiB`**）
  - `mmcblk0p8` `-(rootfs)`（`104M..end`）— ext4 `LABEL=rootfs`（`7.0G` 总容量 / `5.9G` 可用）
- **冷启动 HDMI 自愈（`vop_fb_init.c`）**：冷启动时 U-Boot 可能在时钟/端接就绪前上电 DW-HDMI PHY，导致 `RX_SENSE0..3=0`（`STAT0 == 0x03`）或 TMDS 状态机卡死（即使 `STAT0 == 0xf3`）。`vop-fb-init` 在 `HPD=1` 时无条件翻转 `HDMI_PHY_CONF0`（`0x10 -> 50 ms -> 0x2e`），实测在 `720p` 与 `1080p` 双显示器上均可稳定冷启动自愈。
- **硬件与服务验收**：
  - **CPU**：8 核在线（PSCI v1.0），**`reboot` 命令**经 `syscon-reboot`（CRU `0xff760280 = 0xfdb9`）硬复位正常。
  - **内存与 Swap**：`979 MiB` 总内存 / **`842 MiB` 可用** + **`489.9 MiB` `zram0`（`lzo-rle`）**。
  - **PMIC (`rk808`)**：14 路 regulator 全部注册并 enabled，零报错。
  - **USB Hub & Wi-Fi (`rtl8xxxu`)**：`vcc_host` + `vcc_wifi` 自动上电，`2.94s` 加载 `rtl8188eufw.bin`（`rev 28.0`），`wpa_supplicant` 自动关联、`systemd-networkd` DHCP 在线，实测上传速率 **2.8–4.6 MB/s**，`ping` 外网延迟 ~21.6ms，免密 SSH 正常。
  - **有线网卡 (`end0`)**：`ICPlus IP101G stmmac-0:01` 正常附着。

---

## 六、参考资料与备份记录

- 原厂引导日志：[ttl_boot.log](ttl_boot.log)
- 本地备份目录：`backup/`（已被 `.gitignore` 忽略，含设备私有分区与整盘镜像，勿提交；**总计 2.0 GB**，全部通过 `gzip -t` 完整性校验，校验文件位于 `backup/SHA256SUMS`）
  - `emmc_head_4M.img.gz`（364 KB）：eMMC 前 4MB 原始扇区
  - `partitions/*.img.gz`（约 36 MB）：`uboot`、`trust`、`misc`、`boot`、`recovery`、`backup`、`baseparamer`、`logo`、`hiinfo`、`hiprivate`
  - `device-tree.tar.gz`（92 KB）：`/sys/firmware/devicetree/base` 实时设备树
  - `mmcblk0_full.img.gz`（1.7 GB）：整盘 eMMC（7.22 GiB 原始）流式压缩镜像
  - `debian12_rootfs.tar.gz`（220 MB）：`mmcblk0p16` 上 Debian 12 arm64 rootfs 打包
  - `metadata.txt`（2.8 KB）：内核 cmdline、分区表与 `by-name` 映射

---

## 八、RK808 PMIC 过热复位排查与 CPUFreq 稳定性实测

### 1. 问题定位与硬件限制
- **现象**：8 核持续满载跑 ARMv8 加密基准（`openssl speed -evp aes-128-cbc/sha256/sha512 -multi 8`）时，无风扇情况下会出现瞬时硬复位；热成像确认**热点位于 `rk808` PMIC 芯片**（封装表面轻松达到 **`80°C+`**）。
- **RK808 规格与寄存器（`regmap/0-001b`）**：
  - 工作结温 $T_J$：**`-40°C ~ 125°C`**；`BUCK1`（`vdd_arm`）额定最大 **`5 A`**。
  - 实测 `THERMAL_REG (0x22) = 0x00`：默认 **`HOTDIE_TEMP = 85°C`**、**`TSD_TEMP = 140°C`**（硬件过热关断，重启后状态位清零）。
  - 封装表面 `80°C` 时，内部硅片结温通常高出 `15~35°C+`，持续大电流很快触及 `140°C` 触发 `TSD` 硬复位。
- **架构与主线驱动限制**：
  - RK3368 为同构双簇 8 核（`cpu0..3` 与 `cpu4..7` 均为 `Cortex-A53` / `CPU part: 0xd03`），独立时钟域（`ARMCLKL` / `ARMCLKB`），但**共用同一路 `rk808 DCDC_REG1`（`vdd_arm`）**，电压取两簇最大值。
  - 主线 `drivers/clk/rockchip/clk-rk3368.c` 的 `rk3368_cpuclkb_rates[]` 硬编码了频点白名单：`312, 408, 600, 696, 816, 1008, 1200, 1416, 1488, 1512 MHz`。零补丁下在 DTS 中新增 `1296 / 1344 MHz` 会被驱动静默回落至 `1200 MHz`。
  - 原厂方案及主线中 `TSADC` 均无有效 CPU 温度读数，内核无法做常规 thermal throttling。

### 2. 控制变量实测矩阵（`openssl speed -multi 8`）

| 测试条件 | 频率 (`cpu0` + `cpu4`) | `vdd_arm` | 散热 | `AES-128-CBC` (16K) | 结果 |
| --- | --- | --- | --- | --- | --- |
| 4 大核连续 | `600 + 1416 MHz` | `1.300 V` | 无风扇 | `4.22 GB/s` | ✅ 通过（~180 s，排除 `1416 MHz` 本身不稳） |
| 8 核间歇突发 | `1200 + 1416 MHz` | `1.300 V` | 无风扇 | — | ✅ 通过（18 × 2s ON / 5s OFF，排除瞬态跌落） |
| 8 核连续（对照） | `1200 + 1416 MHz` | `1.300 V` | **加风扇** | `7.84 GB/s` | ✅ 通过（182 s，`load 7.75`） |
| 8 核连续 | `1200 + 1416 MHz` | `1.300 V` | 无风扇 | `7.84 GB/s` | ❌ ~27–31 s 硬复位 |
| 8 核连续 | `1008 + 1416 MHz` | `1.300 V` | 无风扇 | `7.25 GB/s` | ❌ ~107–112 s 硬复位 |
| 8 核连续（临时降压） | `1200 + 1416 MHz` | `1.250 V` | 无风扇 | `7.84 GB/s` | ❌ ~118–122 s 硬复位 |
| 8 核连续（降频+降压） | `1008 + 1416 MHz` | `1.250 V` | 无风扇 | `7.26 GB/s` | ❌ ~209–215 s 硬复位（第 2 轮复位） |
| 8 核连续（余温下） | `1200 + 1200 MHz` | `1.250 V` | 无风扇 | — | ❌ ~52–60 s 硬复位 |
| **8 核连续烤机（原厂电压）** | **`1008 + 1200 MHz`** | **`1.175 V`** | **无风扇** | **`6.62 GB/s`** | **✅ 604 s 全程通过（`load 8.10`）** |

> 结论：
> 1. 发热与 `vdd_arm` 电压相关性远大于频率（$P_{\text{dyn}} = C \cdot V^2 \cdot f$，开关损耗 $\propto I^2 R$）。
> 2. **无风扇纯软件最稳组合**为 **`cpu0=1008 MHz` + `cpu4=1200 MHz`（`vdd_arm=1.175 V`）**，仅用原厂电压即稳定跑完 10 分钟 8 核满载（`AES-128-CBC` `6.62 GB/s` / `SHA-256` `3.66 GB/s` / `SHA-512` `0.89 GB/s`）。
> 3. 若需长期跑满 `1200 + 1416 MHz`，需给 **RK808 芯片本体**补充主动风冷或低热阻散热桥（如 `0.5~1 mm` 薄导热垫 + 金属垫高块，不宜用 `5 mm` 厚旧硅胶垫）。

### 3. 虚拟热预算守护进程（`tools/thermal_budget.c`）
- 针对 `TSADC` 不可用的限制，新增轻量原生 C 守护进程 [thermal_budget.c](../tools/thermal_budget.c)（`19 KB`，零外部依赖，托管为 `thermal-budget.service`）。
- 每 `200 ms` 读取两簇实际 CPU 利用率（`/proc/stat`）、频率与 `vdd_arm`，按归一化功耗 $P_{\text{rel}} = (V / 1.175)^2 \cdot (f_l u_l + f_b u_b)/(1008+1200)$ 做漏桶积分（`P_SAFE = 0.95`，`E_HIGH = 1.5` / `E_LOW = 0.0` / `E_MAX = 4.0`，当 `p_rel >= 1.35` 即 8 核满血 `1.300 V` 时按 **2 倍速率**加权积分）：
  - **短时突发与轻中载（单核/≤4 核，`p_rel < 0.95`）**：全开 `1200 + 1416 MHz @ 1.300 V`，不触发退档。
  - **8 核持续满载**：约 **1.5–2 s** 内即主动退档至 `1008 + 1200 MHz @ 1.175 V` 稳态安全区；持续满载期间（`p_rel = 1.00 > 0.95`）保持 `SAFE` 状态不抖动。
  - **退档后恢复满血预估时间**：`E_HIGH = 1.5`、`E_MAX = 4.0`、`P_SAFE = 0.95`、`E_LOW = 0.0`。刚退档即转为空闲/轻载（`p_rel ≈ 0~0.15`）约需 **`1.6–2.0 s`**；长时间满载打满 `E_MAX = 4.0` 后转为空闲/轻载约需 **`4.2–5.0 s`** 自动恢复 `BOOST`。
  - **实测结果**：连续多轮短周期/长周期混合 8 核压测（`OpenSSL` 多核、Python 综合测试、`bc`）全程零重启，轻载间隙自动 `SAFE -> BOOST` 恢复满血。
  - **退出保护**：进程退出时自动将频率上限恢复至安全的 `1008 + 1200 MHz`。

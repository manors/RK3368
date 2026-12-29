# 原厂设备树与启动镜像分析（供主线 DTS 编写对照）

> 提取自原厂设备树与 `boot.img`。

---

## 一、`boot.img` 镜像格式（原厂 U-Boot 2014.10 兼容）

| 字段 | 值 | 说明 |
| :--- | :--- | :--- |
| Magic | `ANDROID!` | 标准 Android Boot Image Header |
| `page_size` | `16384` (16 KB) | **关键**：非常见的 2048/4096 |
| `kernel` | `Image`（未压缩 ARM64 `MZ`/`ARMd`） | `kernel_addr = 0x60408000` |
| `ramdisk` | gzip 压缩 cpio | `ramdisk_addr = 0x62000000` |
| `second` | Rockchip **`RSCE`** 资源镜像 | `second_addr = 0x60f00000` |
| `RSCE` Entry 0 | `rk-kernel.dtb`（offset = 2 扇区 = 1024 字节） | 纯 Python 即可打包 |

---

## 二、核心硬件节点映射

### 1. GPIO 银行与关键引脚
- `gpio0` = `ff750000`
- `gpio3` = `ff7a0000`

### 2. 串口控制台（`serial@ff190000` / `uart1`）
- `pinctrl`：`GPIO0_C4` / `GPIO0_C5`（mux 3，`uart1-xfer`）
- 时钟：`24 MHz`（`0x16e3600`）
- 主线 `chosen`：`stdout-path = "serial1:115200n8";`（`earlycon=uart8250,mmio32,0xff190000`）

### 3. 有线网卡（`eth@ff290000` / `gmac`）
- `phy-mode = "rmii"`
- `clock_in_out = "output"`
- `tx_delay = <0x30>`、`rx_delay = <0x10>`
- 复位引脚：`snps,reset-gpio = <&gpio3 RK_PB4 GPIO_ACTIVE_LOW>`（`gpio3` pin 12，低有效）
- 供电：`vcc_lan`（来自 RK808，3.3V，常开）
- PHY 芯片：ID `0x02430c54`（IC+ IP101G / IP101GR，需开启 `CONFIG_ICPLUS_PHY`）

### 4. PMIC（`rk808@1b` on `i2c0@ff650000`）
- 中断：`gpio0` pin 5（`GPIO0_A5`），`rockchip,system-power-controller;`
- 全部 Regulator 配置（单位 mV）：

| RK808 通道 | 原厂名称 | 电压范围 | 备注 |
| :--- | :--- | :--- | :--- |
| DCDC1 | `vdd_arm` | 700–1500 | boot-on, always-on |
| DCDC2 | `vdd_logic` | 700–1200 | boot-on, always-on |
| DCDC3 | `vcc_ddr` | 1200 | boot-on, always-on |
| DCDC4 | `vccio` | 3300 | boot-on, always-on |
| LDO1 | `vcc_flash` | 1800 | boot-on, always-on |
| LDO2 | `vcca_33` | 3300 | boot-on, always-on |
| LDO3 | `vdd_10` | 1000 | always-on |
| LDO4 | `vcca_18` | 1800 | boot-on, always-on |
| LDO5 | `vccio_sd` | 1800–3300 | boot-on, always-on |
| LDO6 | `vdd10_lcd` | 1100 | boot-on, always-on |
| LDO7 | `vcc_18` | 1800 | boot-on, always-on |
| LDO8 | `vccio18_lcd` | 1800 | boot-on, always-on |
| SWITCH1 / LDO9 | `vcc_sd` | 1800–3300 | boot-on, always-on |
| SWITCH2 / LDO10 | `vcc_lan` | 3300 | boot-on, always-on |

### 5. RTC（`hym8563@51` on `i2c0@ff650000`）
- 中断：`gpio0` pin 1（`GPIO0_A1`，下降沿触发）

### 6. 存储控制器
- **eMMC（`ff0f0000`）**：`bus-width = <8>`，`supports-highspeed`、`DDR`、`mmc-hs200`
- **TF 卡槽（`ff0c0000`）**：`bus-width = <4>`，`broken-cd`（无热插拔检测中断，需轮询），`vmmc-supply`

### 7. USB
- EHCI：`ff500000`
- OHCI：`ff520000`
- DWC OTG：`ff580000`
- 外挂 `05e3:0608` USB 2.0 4 口 Hub + `0bda:0179`（Realtek RTL8188EU Wi-Fi，主线 `rtl8xxxu`）

### 8. LED
- `power-led`（三脚双色单引脚控制）：`gpios = <&gpio3 RK_PD5 GPIO_ACTIVE_HIGH>`（`gpio3` pin 29），实测高电平为**蓝色**（默认常亮）、低电平为**红色**

### 9. 红外（IR）
- 原厂为 `pwm@ff680030`（`rockchip,remotectl-pwm`），`pwm3-pin` 实测为 `GPIO3_PD6`（`gpio3` pin 30，非主线 `rk3368.dtsi` 中的 `GPIO3_PD5`）
- 主线改用 `gpio-ir-receiver`（`GPIO_ACTIVE_LOW` + `input-enable`）

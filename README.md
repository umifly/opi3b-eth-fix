# Orange Pi 3B (v1.1.1) 网口补丁与官方固件构建

![Hardware](https://img.shields.io/badge/Board-Orange%20Pi%203B%20v1.1.1-orange)
![SoC](https://img.shields.io/badge/SoC-Rockchip%20RK3566-blue)
![PHY](https://img.shields.io/badge/PHY-Motorcomm%20YT8531C-green)
![Upstream](https://img.shields.io/badge/Upstream-orangepi--build%20(next)-informational)

面向 **Orange Pi 3B v1.1.1（RK3566 + YT8531C）** 的有线网口（GMAC1 / RGMII）修复方案与自动化固件构建仓库。

提供两种使用方式：
- **预打补丁官方固件（GitHub Actions 自动构建 & Releases 发布）**：基于上游 `orangepi-xunlong/orangepi-build`（官方分支），在内核编译阶段原生打入设备树（DTS）补丁，一次并行产出 **Server 无桌面版** 与 **XFCE 桌面版**，刷机即用，无需额外用户态常驻脚本。
- **现成系统一键热修复脚本（`opi3b-eth-100m-fix.sh`）**：无需重刷镜像，可在已安装的官方镜像 或 Armbian 系统中直接修复并持久化，同时内置只读状态诊断与一键卸载。

> [!WARNING]
> **仅适用于 Orange Pi 3B `v1.1` / `v1.1.1`（3.3V PHY）硬件版本！**  
> `v2.1` 改版已切换为 1.8V PHY 供电与独立设备树（`rk3566-orangepi-3b-v2.1.dtb`），请先核对 PCB 丝印版本号后再刷入或运行热修复脚本。

---

## 问题背景与实测定位

部分 **Orange Pi 3B v1.1.1** 板卡在刷入官方或 Armbian `vendor 6.1` 等默认镜像后，会出现典型症状：**插上网线后网口灯正常亮起、`Link is Up` 协商成功，但 DHCP 反复超时、无法获取 IPv4 地址、ARP/Ping 全部无回应。**

实测定位结果如下：
- **RX 方向正常**：千兆下由局域网主机连发 `200 × 1400B` UDP 大包，板卡硬件计数全部无误接收，新增 `mmc_rx_crc_error = 0`、`GBSR idle_err = 0`。
- **TX 方向驱动能力不足**：默认设备树将 GMAC1 6 根 TX 引脚（`TXD0..3`、`TXCLK`、`TXEN`）设为低驱动强度（`level 1/2`，GRF 寄存器 `0x03`/`0x07`），导致发包信号畸变、对端无法识别。
- **不同驱动强度与速率下的实测对比（`1472B` 大包）**：

| 链路速率 | `drv=0x03/0x07`（默认） | `drv=0x0f` | `drv=0x1f` | `drv=0x3f` (`drv_level_5`) |
| --- | :---: | :---: | :---: | :---: |
| **1000Mbps** (125MHz) | 0%（全丢） | 0% | 0% | 视板卡体质（部分板卡仍丢 30%–70%） |
| **100Mbps** (25MHz) | 0%（全丢） | 40%–100% | **100% 零丢包** | **100% 零丢包（实测 `100/100`，`0` CRC 错）** |

因此本仓库默认提供经过实测最稳妥的 **`100m` 模式**（`drv_level_5` + 内核原生 `max-speed = <100>`），同时保留社区 **`1000m-tuned` 模式**（`drv_level_5` + `tx_delay=0x49 / rx_delay=0x00`）供千兆余量正常的 `v1.1.1` 板卡选用。

---

## 核心特性

- **纯内核设备树级修复**：通过覆写 `rk3566-orangepi-3b.dts` 实现引脚驱动强度提升与速率上限控制，不修改共享 `rk3568-pinctrl.dtsi`，不影响 `v2.1` 或其他 RK3566 板卡，不依赖 `/dev/mem` 或用户态后台服务。
- **Server + XFCE 双版本并行构建**：GitHub Actions 通过 Matrix 在独立 Runner 上同时构建无桌面服务器版与 XFCE 桌面版，并自动附带 `SHA256SUMS.txt` 发布到 **GitHub Releases**。
- **CI 内置 DTB 强校验**：编译完成后自动解包 `linux-dtb-*.deb`，用 `dtc` 反编译 `rk3566-orangepi-3b.dtb` 逐脚核验全部 6 根 TX 引脚的 `drive-strength = <0x05>` 以及 `max-speed` / `tx_delay` / `rx_delay`，杜绝静默产出未生效的镜像。
- **兼容 5.10 & 6.6 双内核分支**：分别维护精准匹配 `orange-pi-5.10-rk35xx`（`legacy`）与 `orange-pi-6.6-rk35xx`（`current`）上下文的独立补丁；其中 6.6 补丁还一并修复了上游遗漏的 `motorcomm,clk-out-frequency-hz = <125000000>;`（防止 6.6 主线 `motorcomm` 驱动关闭 YT8531 125MHz 时钟输出导致 GMAC1 无法收发包）。

---

## 快速开始

### 方式一：直接下载预构建固件刷机（推荐）

1. 前往本仓库的 **[Releases](../../releases)** 页面，按需下载对应镜像：
   - **服务器版（无桌面）**：文件名包含 `server` 的 `*.img.xz`
   - **桌面版（XFCE）**：文件名包含 `desktop_xfce` 的 `*.img.xz`
   - **单独升级 DTB（可选）**：如已刷官方同内核镜像，可直接下载 `linux-dtb-*.deb` 安装覆盖
2. 核对 `SHA256SUMS.txt` 校验和后，使用 [BalenaEtcher](https://etcher.balena.io/) 或 [Rufus](https://rufus.ie/) 将镜像写入 TF 卡。
3. 插入香橙派 3B 通电开机，插上网线即可自动以 `100Mbps/Full` 通过 DHCP 获取 IP（官方默认账号/密码通常为 `orangepi` / `orangepi`，`root` / `orangepi`）。

### 方式二：在已有系统上免重刷热修复

如果你当前已经刷好官方 `1.0.8` / `1.0.2` 或 Armbian，不想重刷系统，可直接将 [opi3b-eth-100m-fix.sh](./opi3b-eth-100m-fix.sh) 拷贝到板子上运行（零外部依赖，仅需系统自带 `python3` 与 `systemd`）：

```bash
# 安装并立即生效（同时配置开机自启）
sudo bash opi3b-eth-100m-fix.sh

# 只读查看当前服务、GRF 寄存器、PHY 通告与链路状态
sudo bash opi3b-eth-100m-fix.sh --status

# 卸载并清理（重启后恢复出厂默认）
sudo bash opi3b-eth-100m-fix.sh --uninstall
```

### 方式三：Fork 并自行通过 GitHub Actions 构建

1. Fork 本仓库（或将本目录推送至你自己的 GitHub 仓库）。
2. 确认仓库 **Settings → Actions → General → Workflow permissions** 已允许 `Read and write permissions`（工作流已声明 `permissions: contents: write`）。
3. 打开 **Actions → Build Orange Pi 3B Official Firmware → Run workflow**，按需调整参数并运行：

| 输入参数 | 默认值 | 可选项与说明 |
| --- | --- | --- |
| `branch` | `legacy` | `legacy`（5.10，对应官方 `1.0.8`）/ `current`（6.6） |
| `release` | `bookworm` | `bookworm`（Debian 12）/ `jammy`（Ubuntu 22.04）/ `bullseye`（Debian 11） |
| `build_opt` | `image` | `image`（完整刷机镜像）/ `kernel`（仅编译内核与 DTB `.deb`，约 10–15 分钟，适合快速验证） |
| `variants` | `both` | `both`（并行构建 **Server + XFCE**）/ `server` / `xfce`（仅 `build_opt=image` 时生效） |
| `eth_patch_mode` | `100m` | `100m`（百兆零丢包推荐）/ `1000m-tuned`（千兆调参）/ `none`（原版对照） |
| `download_mirror` | `official` | `official`（海外 GitHub Runner 推荐）/ `china` |
| `publish_release` | `true` | `true`（构建成功后自动汇总发布到 GitHub Releases）/ `false`（仅上传 Actions Artifacts） |

> [!TIP]
> 首次运行如果想快速验证整条 CI 链路与 Releases 权限，可以先将 `build_opt` 设为 `kernel` 试跑一次；确认通过后再切回 `image` + `both` 正式出包。

---

## 补丁模式与技术细节

### 1. 补丁模式对照

| 模式 (`eth_patch_mode`) | `&gmac1` 属性变更 | TX 引脚驱动强度 | 适用场景 |
| --- | --- | --- | --- |
| `100m`（默认） | 新增 `max-speed = <100>;`（保留 `tx_delay=0x30 / rx_delay=0x10`） | 6 根 TX 引脚均为 `drv_level_5` | **推荐**：所有出现千兆丢包或发包异常的 `v1.1.1` 板卡 |
| `1000m-tuned` | 改为 `tx_delay = <0x49>; rx_delay = <0x00>;`（不限速） | 6 根 TX 引脚均为 `drv_level_5` | 社区 Issue `#135` 方案，适合千兆链路余量足够的 `v1.1.1` 板卡 |
| `none` | 无修改 | 保持默认（`level 1/2`） | 仅用于原版行为对照测试 |

### 2. 涉及的 GMAC1 TX 引脚与 GRF 寄存器

| 信号名 | 引脚 | pinctrl 组 | 默认值 | 修复后 (`drv_level_5`) | 对应 RK3566 GRF 寄存器 |
| --- | --- | --- | :---: | :---: | :---: |
| `TXD2` / `TXD3` | `GPIO3_A2` / `GPIO3_A3` | `gmac1m0_rgmii_bus` | `level 2` (`0x07`) | `level 5` (`0x3f`) | `0xFDC60284` → `0x3f3f` |
| `TXCLK` | `GPIO3_A6` | `gmac1m0_rgmii_clk` | `level 1` (`0x03`) | `level 5` (`0x3f`) | `0xFDC6028C` → `0x033f` |
| `TXD0` | `GPIO3_B5` | `gmac1m0_tx_bus2` | `level 2` (`0x07`) | `level 5` (`0x3f`) | `0xFDC60298` → `0x3f03` |
| `TXD1` / `TXEN` | `GPIO3_B6` / `GPIO3_B7` | `gmac1m0_tx_bus2` | `level 2` / 默认 | `level 5` (`0x3f`) | `0xFDC6029C` → `0x3f3f` |

---

## 刷机后验证

通电开机后，通过串口（`1500000` 波特率）或 SSH 登录执行以下命令确认补丁已生效：

```bash
# 1. 查看链路速率与双工（100m 模式下应为 100 / full）
cat /sys/devices/platform/fe010000.ethernet/net/*/speed
cat /sys/devices/platform/fe010000.ethernet/net/*/duplex

# 2. 查看内核建链日志与分配到的 IP 地址
dmesg | grep -iE 'fe010000|Link is '
ip -br addr

# 3. 大包稳定性测试（将 192.168.1.1 替换为你的实际网关）
ping -c 100 -i 0.01 -s 1472 192.168.1.1
```

预期结果：`Link is Up - 100Mbps/Full`、自动获取 IPv4 地址、100 个 `1472B` 大包 `0% packet loss`。

---

## 仓库目录结构

```text
.
├── .github/workflows/
│   └── build-orangepi3b.yml                    # GitHub Actions 并行构建与 Releases 发布工作流
├── patches/
│   ├── rockchip-rk356x-legacy/                 # 5.10 官方内核补丁 (orange-pi-5.10-rk35xx)
│   │   ├── 100m/0001-opi3b-gmac1-100m-drv5.patch
│   │   └── 1000m-tuned/0001-opi3b-gmac1-1000m-drv5.patch
│   └── rockchip-rk356x-current/                # 6.6 内核补丁 (orange-pi-6.6-rk35xx)
│       ├── 100m/0001-opi3b-gmac1-100m-drv5.patch
│       └── 1000m-tuned/0001-opi3b-gmac1-1000m-drv5.patch
├── scripts/
│   └── verify-dtb.sh                           # CI 自动反编译校验 rk3566-orangepi-3b.dtb
├── opi3b-eth-100m-fix.sh                       # 现成系统免重刷一键热修复脚本
└── README.md
```

---

## 常见问题（FAQ）

<details>
<summary><strong>Q1: 为什么有些 v1.1.1 板卡在 1000m-tuned 模式下仍然丢包？</strong></summary>

在实测中，部分 `v1.1.1` 板卡即使将 6 根 TX 引脚拉满至硬件上限 `0x3f`（`drv_level_5`）并遍历 `tx_delay` / `rx_delay` 窗口，在 125MHz（千兆）下仍会丢包，而在 25MHz（百兆）下可稳定达到 0% 丢包。这通常与单板 `VCCIO6` / `3.3V` 供电余量、外部 5V 电源纹波或批次阻容一致性有关。建议先更换足功率 5V 电源测试；若仍丢包，直接选用默认的 `100m` 模式即可稳定使用。
</details>

<details>
<summary><strong>Q2: 为什么工作流固定使用 ubuntu-22.04 Runner 而不是 ubuntu-latest？</strong></summary>

上游 `orangepi-xunlong/orangepi-build` 的宿主机依赖脚本（`scripts/general.sh`）目前仍声明安装 `python2` 与 `libpython2.7-dev`，而 `ubuntu-24.04` 官方软件源已移除相关软件包。固定使用 `ubuntu-22.04` 可保证上游构建脚本正常通过。
</details>

<details>
<summary><strong>Q3: 只想升级当前系统的 DTB，不想重刷整个镜像可以吗？</strong></summary>

可以。在 Actions 中以 `build_opt=kernel` 运行（或从完整 Release 中单独下载 `linux-dtb-*.deb`），将其拷贝到同内核版本的 Orange Pi 3B 系统上执行 `sudo dpkg -i linux-dtb-*.deb && sudo reboot` 即可生效。
</details>

---

## 致谢与声明

- 上游构建框架与内核源码：[orangepi-xunlong/orangepi-build](https://github.com/orangepi-xunlong/orangepi-build)、[orangepi-xunlong/linux-orangepi](https://github.com/orangepi-xunlong/linux-orangepi)
- 社区问题追踪参考：`orangepi-xunlong/linux-orangepi#135`、`orangepi-xunlong/orangepi-build#323`
- 本仓库为社区维护的补丁与自动化构建配置，与迅龙软件（Orange Pi 官方）无隶属关系，刷机与硬件寄存器修改请务必确认板卡版本并做好数据备份。
- 最后，fku orangepi

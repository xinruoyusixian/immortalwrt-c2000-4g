# ImmortalWrt for 鲲鹏 C2000 4G 版

基于 [ImmortalWrt openwrt-25.12](https://github.com/immortalwrt/immortalwrt) 的定制固件，
通过 GitHub Actions 在线编译，刷机后**插卡即用**，无需手工配置 4G。

## 设备信息

- **真实硬件**：鲲鹏 C2000 4G 版（MT7620A / ramips-mt7620 / mipsel_24kc，单核 128MB RAM，16MB Flash）
- **4G 模块**：美格 SLM750（USB QMI，`/dev/cdc-wdm0` + `wwan0` + ttyUSB0~3）
- **固件 profile**：`lenovo_newifi-y1`（C2000 与 Lenovo Y1 硬件同源）
- **设备树里的 "Lenovo Y1" 只是固件标识**，不是真实型号

## 功能特性

- ✅ 基础硬件全部驱动（WiFi 双频、LAN/WAN）
- ✅ 4G 插卡自动识别拨号（QMI，APN `3gnet`，IPv4+IPv6 双栈）
- ✅ 挂载点（block-mount）+ SD 卡槽支持（MT7620 板载 MMC 控制器）
- ✅ TTYD 网页终端
- ✅ FileManager 文件管理
- ✅ Argon 主题（中文）
- ✅ 短信收发（sms-tool-js）
- ✅ ZRAM 内存压缩

## 目录结构

```
.
├── .github/workflows/build.yml     # GitHub Actions 云编译流程
├── configs/
│   └── c2000-4g.seed.config        # 编译配置种子（包选择）
└── files/etc/config/               # 预置 UCI 配置（刷机即用）
    ├── network                     # 4G / VLAN / WAN-LAN 端口映射
    ├── firewall                    # 4G 已加入 wan 区
    ├── wireless                    # SSID=ImmortalWrt 双频
    ├── system                      # 时区 CST-8 + NTP
    └── dhcp                        # dnsmasq
```

## 使用方法

### 1. 创建仓库并推送

本仓库内容由 WorkBuddy 生成在本地 `c2000-4g-builder/` 目录。首次使用：

```bash
# 在 GitHub 网页新建一个空仓库（例如 immortalwrt-c2000-4g），然后：
cd c2000-4g-builder
git init
git add .
git commit -m "Initial C2000 4G firmware builder"
git branch -M main
git remote add origin https://github.com/<你的账号>/immortalwrt-c2000-4g.git
git push -u origin main
```

### 2. 触发编译

推送后 Actions 自动编译；也可在 Actions 页面手动点 **Run workflow**。

编译约需 30-90 分钟（取决于 GitHub  runner）。完成后在 Actions 运行页底部
**Artifacts** 下载 `immortalwrt-c2000-4g-<编号>`。

### 3. 刷机

1. 先备份当前配置：`sysupgrade -b /tmp/backup.tar.gz` 并下载
2. 在 Breed/U-Boot 里刷入 `*-squashfs-factory.bin`；
   若已是 ImmortalWrt 可用 `*-squashfs-sysupgrade.bin`
3. 首次建议**不保留配置**刷入（预置配置已在固件里）

### 4. 验证

```bash
ifstatus 4G | grep '"up"'          # 应为 true
ip route | grep default            # 应 via wwan0
ip -6 route | grep default         # 应 via wwan0
```

LuCI 里确认：4G 接口已连接、短信插件可用、TTYD/FileManager 正常、Argon 主题生效。

## ⚠️ 端口映射（关键，已按实机修正）

Y1 固件 DTS 里 `mediatek,portmap = "llllw"`（4LAN+1WAN），但 C2000 只有 1LAN+1WAN，
**物理端口与固件 VLAN 编号是反的**：

| 物理口 | 内核端口 | VLAN 子接口 | 用途 |
|---|---|---|---|
| LAN 口（接电脑） | port 4 | `eth0.2` | LAN，发 192.168.5.x |
| WAN 口（接上级） | port 0 | `eth0.1` | WAN，DHCP 从上级拿 IP |

默认固件把 `eth0.1` 当 LAN、`eth0.2` 当 WAN，正好反了 → 电脑插 LAN 口拿不到 IP。

**修正方式（已写入 `files/etc/config/network`）**：
- `br-lan` 只含 `eth0.2`（物理 LAN 口）
- `wan`/`wan6` 用 `eth0.1`（物理 WAN 口），DHCP 从上级拿 IP
- 4G QMI 作为备用上行

> 25.12 镜像未打包 `swconfig` 命令，UCI 里的 `switch_vlan` 在运行时不生效，
> 真正起作用的是 `br-lan` 与 `wan` 各自绑定的 VLAN 子接口。
> 已验证：WAN 拿到上级 `192.168.100.188/24`，LAN 电脑拿到 `192.168.5.120`。

## ⚠️ SD 卡（关键，需重编固件才生效）

**排查结论**：C2000 的 SD 槽走 MT7620 板载 MMC 控制器（`mmc@10130000`，
`compatible = "mediatek,mt7620-mmc"`），不是 USB 读卡器。先后定位出三层原因，
每层都必须修好才能读到卡：

| 层 | 问题 | 修复 |
|---|---|---|
| 1 | 内核没装 MMC 驱动 | seed 加 `kmod-mmc` + **`kmod-sdhci-mt7620`**（生成 `mtk_sd.ko`，正好匹配 `mediatek,mt7620-mmc`）。**不要**用 `kmod-mmc-mtk`（主线 `mtk-sd.ko`，of_match 不含该 compatible，永不 probe，且与前者 CONFLICTS 互斥） |
| 2 | 设备树里 `mmc@10130000` 是 `status = "disabled"` | 追加 `&sdhci { status = "okay"; };` 到 `mt7620a_lenovo_newifi-y1.dts` |
| 3 | **引脚组被 `state_default` 以 gpio 功能独占** | 从 `mt7620a_lenovo_newifi-y1.dtsi` 的 `&state_default` 中删除 `nd_sd`，让 SD 控制器独占该组 |

第 3 层是最后定位到的根因。实机 dmesg：
```
pin io45 already requested by pinctrl; cannot claim for 10130000.mmc
mtk-msdc 10130000.mmc: Error applying setting
```
`/sys/kernel/debug/pinctrl/pinctrl-handles` 显示 `group: nd_sd function: gpio`，
对应 Y1 板级 dtsi 里的 `groups = "uartf", "wled", "nd_sd"; function = "gpio";`。
删掉 `nd_sd` 后，`&sdhci` 的 `pinctrl-0 = <&sdhci_pins>`（`function = "sd"`）才能申请成功。

> 注：`mt7620a.dtsi` 里 `sdhci_pins` 节点、`pinctrl-0/1` 绑定、regulator 都已存在，
> **不需要重复添加**；重复声明反而会造成同名节点冲突。`function` 实际值是 `"sd"`。

### A / B 两个变体

驱动 Kconfig 里 `CONFIG_MTK_MMC_CD_POLL=n`（厂商驱动不做卡检测轮询），
卡座是否有 CD 引脚未知，因此每次编译同时产出两份固件：

| 变体 | 差异 | 适用 |
|---|---|---|
| **A** | 仅修引脚组冲突 | 卡座带 CD 引脚，或控制器可自动检测 |
| **B** | 额外在 `&sdhci` 加 `broken-cd;` | 卡座无 CD 引脚，靠 MMC 轮询检测 |

**建议先刷 B**（覆盖无 CD 的常见情况）；若 B 无卡检测再试 A。
两者只有 DTB 不同，其余包与配置完全一致。

刷入新固件后验证：
```bash
ls /dev/mmcblk*                    # 应出现 mmcblk0 / mmcblk0p1
dmesg | grep -iE 'mmc|sdhci|mtk'  # 不应再有 "already requested by pinctrl"
cat /proc/partitions               # 应列出 mmcblk0
```
然后在 LuCI「系统 → 挂载点」里启用挂载，FileManager 即可访问。

> 编译流程会在打包前反编译最终 DTB 做硬校验：`state_default` 不得再含 `nd_sd`、
> `sdhci_pins` 仍须存在、`mmc@10130000` 状态为 `okay`、变体 B 必须含 `broken-cd`，
> 任一不满足即终止，避免编出仍读不到 SD 的固件。

## 相关链接

- ImmortalWrt 主线：https://github.com/immortalwrt/immortalwrt （v25.12）
- Firmware Selector（不编译的备选）：https://firmware-selector.immortalwrt.org/
- WWAN 包：https://github.com/immortalwrt/wwan-packages
- 恩山 C2000 4G 原帖：https://www.right.com.cn/forum/thread-8471848-1-12.html

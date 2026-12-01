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
- ✅ **板载 SD 卡（TF 槽）支持** —— `kmod-mmc-mtk` + DTS 补丁（2026-12-02 启用）
- ✅ 挂载点（block-mount）+ U 盘 / USB 存储
- ✅ TTYD 网页终端
- ✅ FileManager 文件管理
- ✅ Argon 主题（中文）
- ✅ 短信收发（sms-tool-js）
- ✅ ZRAM 内存压缩

## 目录结构

```
.
├── .github/workflows/build.yml     # GitHub Actions 云编译流程（含 SD 卡 DTS 补丁）
├── configs/
│   └── c2000-4g.seed.config        # 编译配置种子（包选择，含 SD 驱动）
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
ifstatus wan | grep '"up"'           # WAN 口 DHCP（应为 true）
ip route | grep default              # 应 via <上级网关>
# SD 卡（板载 TF 槽）：
dmesg | grep -iE 'mmc|sdhci|mtk-sd'   # 应有 mmc0 初始化、mtk-sd 探针成功
ls /dev/mmcblk*                      # 应出现 mmcblk0
# 挂载（若有分区）：
mkdir -p /mnt/sdcard && mount /dev/mmcblk0p1 /mnt/sdcard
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

## ⚠️ 端口映射（WAN / LAN）—— 已根治 169

C2000 的物理口布局与 Lenovo Y1 原生 DTS **相反**：

| 物理口 | switch | 接口 | 角色 |
|---|---|---|---|
| LAN 口 | port4 | `eth0.2` | `br-lan` = 192.168.5.1/24（DHCP 服务器） |
| WAN 口 | port0/1 | `eth0.1` | `wan` / `wan6` = DHCP 客户端 |

Y1 原生配置是 `br-lan=eth0.1` / `wan=eth0.2`，会把插在 LAN 口的电脑配到 WAN 侧，
导致电脑拿到 `169.254.x.x`。这正是此前"刷了固件还是 169"的根因。

**关键：`files/etc/uci-defaults/99-c2000-network`** —— Y1 原生 `board.json` 始终是
`lan=eth0.1`，且 sysupgrade"保留配置"会把旧的 `/etc/config/network` 带回来。
该脚本在固件**首次启动**时强制覆写 network 为正确映射，因此：

- 刷机时**无论勾不勾"保留配置"**，端口映射都会被自动纠正；
- 脚本只在首次启动执行一次，之后你手动改的配置不会被覆盖。

验证（刷机后）：
```bash
cat /etc/config/network     # br-lan -> eth0.2, wan -> eth0.1
ifstatus lan                # 192.168.5.1/24
ip addr show eth0.2         # 插电脑的 LAN 口
```
电脑接 LAN 口应拿到 `192.168.5.x`；WAN 口接上级路由应拿到上级网段地址。

## ⚠️ 端口映射（实机验证 2026-12-02，映射正确无需改）

| 物理口 | 内核端口 | 接口 | 角色 |
|---|---|---|---|
| LAN 口（接电脑） | port 4 | `eth0.2` → `br-lan` | `192.168.5.1/24` DHCP 服务端 |
| WAN 口（接上级） | port 0 | `eth0.1` | DHCP 客户端 |

实测证据：插 LAN 时 `dmesg` 显示 `port 4 link up`；换插 WAN 后 `port 4 link down` → `port 0 link up`，
WAN 口成功从上级路由 DHCP 拿到 IP。映射正确，**无需改动**。

> 注意：WAN 口是 DHCP 客户端，接电脑时两边都拿不到 IP 属正常；电脑必须接 LAN 口。
> 真正起作用的是 `br-lan` 绑定 `eth0.2`、`wan` 绑定 `eth0.1`（见 `files/etc/uci-defaults/99-c2000-network`）。

## SD 卡（2026-12-02 重新启用）

C2000 的 SD 槽走 MT7620 板载 MMC：`sdhci: mmc@10130000`，
compatible `mediatek,mt7620-mmc`，由 mainline 驱动 `CONFIG_MMC_MTK`（mtk-sd.c）驱动。

之前固件读不到 SD 卡的三层原因，现已全部在本方案解决：

1. **驱动缺失** → 加入 `kmod-mmc-mtk`（依赖 `kmod-mmc`）。
   注意 `kmod-sdhci-mt7620` 与它 `CONFLICT`，不能用错。
2. **DTS 节点 disabled** → build.yml 自动追加 `&sdhci { status = "okay"; };`
3. **引脚冲突** → `&state_default` 的 gpio 组从 `"uartf", "wled", "nd_sd"`
   改为 `"uartf", "wled"`，把 `nd_sd` 引脚还给 SDIO 控制器。

⚠️ **硬件风险**：C2000 贴牌板的 SD 卡槽是否真接在 MT7620 的 `nd_sd` 引脚上，
软件无法确认。刷机后务必按上面验证步骤检查 `dmesg | grep mmc` 与 `/dev/mmcblk*`。
若仍读不到，说明 PCB 未把卡槽接到 SDIO 引脚，属硬件限制（可在 Breed 刷回旧固件）。

## 相关链接

- ImmortalWrt 主线：https://github.com/immortalwrt/immortalwrt （v25.12）
- Firmware Selector（不编译的备选）：https://firmware-selector.immortalwrt.org/
- WWAN 包：https://github.com/immortalwrt/wwan-packages
- 恩山 C2000 4G 原帖：https://www.right.com.cn/forum/thread-8471848-1-12.html

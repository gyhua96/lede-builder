# OpenWrt (LEDE) 自动化固件构建仓库

基于 GitHub Actions 的 OpenWrt (Lean's LEDE) 自动化编译工作流。

---

## 项目目录结构

```text
├── .github/
│   └── workflows/
│       └── build-openwrt.yml         # GitHub Actions 自动化编译流水线
├── config/
│   ├── jdcloud_re-ss-01.seed.config  # 京东云 AX1800 Pro (IPQ60xx) 专属差异配置
│   └── phicomm_k2p.seed.config       # 斐讯 K2P (MT7621) 专属差异配置
├── custom/
│   ├── jdcloud_re-ss-01.sh           # 京东云 AX1800 Pro 专属定制脚本 (FitImageLzma / 6MB红线 / Swap / 漫游)
│   └── phicomm_k2p.sh                # 斐讯 K2P 专属定制脚本 (开源 mt7615e 驱动 / 精简闪存 / 漫游)
├── custom.sh                         # 通用定制分发脚本入口 (按平台自动路由)
└── README.md
```

---

## 预置特性与配置

1. **默认管理 IP**：主路由 JDCloud 默认 `10.0.0.1`，副路由 K2P 纯 AP 模式默认 `10.0.0.2`（上级网关/DNS 指向 `10.0.0.1`，子网掩码 `255.255.255.0`）。
2. **默认无线网络与防休眠掉线**：
   - WiFi 默认开启（`disabled=0`），SSID 默认为 `LEDE-WIFI`（5G 频段自动带 `_5G` 后缀）。
   - **5G 信道与统一无缝漫游调优**：JDCloud 默认锁定 **40 信道**（HE80，非 DFS），K2P 默认锁定 **161 信道**（VHT80，非 DFS），两者天然错开同频干扰且避开常见默认主信道（36/48/149）；主副路由 5 GHz 统一采用 **802.11k/v 无缝漫游配置**（`ieee80211k=1`、`rrm_neighbor_report=1`、`rrm_beacon_report=1`、`bss_transition=1`、`wnm_sleep_mode=0`、`ieee80211r=0`），避免异构跨内核（`ath11k` 6.12 ↔ `mt7615e` 5.10）组网下 802.11r FT 兼容性断流；2.4 GHz 统一保持纯 WPA2-PSK。
   - 默认使用 `psk2` 加密，密码为 `1234567890`（支持在 Workflow 中自定义或留空设为无密码）。
   - **防待机掉线与快速清僵尸 STA 调优**：2.4G IoT 保持 `disassoc_low_ack=0` + `max_inactivity=600` 防止息屏/休眠设备被误踢；5G 启用 `disassoc_low_ack=1` + `max_inactivity=300` 快速释放静默漫游离开的旧 STA；全频段保留空闲轮询探测（`skip_inactivity_poll=0`，超时先发 Null Data 探测确认真实掉线而非直接强踢）。
3. **WAN 口支持 PPPoE / DHCP 与千兆硬件卸载协同**：
   - 默认通过 DHCP 上网；在 Actions 中传入 `wan_proto=pppoe` 及宽带账号密码即可刷机自动拨号，预设 `keepalive='5 5'`。
   - **QCA NSS 千兆硬件卸载与多 AP 漫游修复**：JDCloud 保留 `CONFIG_KERNEL_DEBUG_FS=y` 供 `qca-nss-ecm` 正常运行，并在构建期为 `qca-nss-ecm` 启用 **`ECM_BAND_STEERING_ENABLE=y`**（对齐上游 `qosmio/nss-packages` 提交 `8fb422e4`），让 `ecm.ko` 注册 `br_fdb_update_register_notify` 桥接端口迁移回调，根治终端在主路由 `wlan0` 与外部 AP（如 K2P）间漫游时 NSS 加速流残留旧端口导致的 10 秒+ 断流卡顿；同时关闭与之冲突的 `firewall4` 软件/硬件 `flow_offloading` 与树外 `fullcone` NAT，避免与 Passwall2 产生卸载冲突。
4. **IPv6 协议栈防假死优化**：
   - 调整路由通告周期至 `ra_mininterval='30'`、`ra_maxinterval='90'`，关闭严格源路由过滤（`sourcefilter='0'`），在避免高频组播唤醒无线终端的同时解决运营商换前缀后无网转圈问题。
5. **Passwall2 分流与防高负载卡死调优**：
   - 预设 `default_node='_direct'`、`ProxyGame='_direct'`、`write_ipset_direct='1'`、`enable_geoview_ip='1'` 与 `udp_redir_ports='53'`，直连流量直接走 QCA NSS 千兆硬件卸载，避免 QUIC/BT-uTP 洪泛 Xray；同时向 `/etc/init.d/passwall2` 注入 `GOMEMLIMIT=110MiB`、`GOGC=40`、`GOMAXPROCS=3`，向 `/etc/init.d/passwall2_server` 注入 `GOMEMLIMIT=40MiB`、`GOGC=30`、`GOMAXPROCS=2`，预留 CPU 与内存余量保障内核控制面稳定。
6. **彻底去除 CoreMark 跑分与定时任务**：
   - 配置与构建全链路阻断 `coremark`，清除其开机与凌晨 4 点定时触发的 CPU 满载跑分任务。
7. **内存防崩溃与防交换颠簸保护 (ZRAM)**：
   - 启用 128MB `zram-swap` 内存压缩交换并弃用慢速 eMMC `/overlay/swapfile`，避免高并发下载时 Go GC 触发 eMMC 交换颠簸导致整机假死。
8. **内核网络、NSS 连接表与硬件看门狗兜底**：
   - 通过 `/etc/sysctl.d/zz-99-network-stability.conf` 预留 `vm.min_free_kbytes=16384`、限制单 Socket 缓冲至 1MB、收紧 conntrack 超时并将 `dev.nss.ipv4cfg.ipv4_conn` / `ipv6_conn` 扩容至 `8192`。
   - 预置 `/etc/init.d/hw-watchdog` 服务：开机 120 秒后平滑接管 `procd` 的高通硬件看门狗 `/dev/watchdog`，每 10 秒校验调度/`ubus`/`netifd`/`br-lan` 健康；彻底卡死 30 秒内或核心面连续异常 3 分钟时自动触发硬件硬复位，服务停止或升级时自动安全交还 `procd`。
9. **插件源定制**：
   - 移除原仓库自带的 `helloworld` 源。
   - 自动集成官方 `passwall_packages` 与 `passwall2` 软件源。
4. **默认设备配置**：
   - 内置 `jdcloud_re-ss-01` 配置文件，包含 Passwall2、Sing-box、MosDNS、Haproxy、Argon 主题、F2FS 与 SFE 网络加速等核心组件。
5. **零源码污染机制**：
   - IP 与 WiFi 设置通过 OpenWrt 原生 `files/etc/uci-defaults/` 机制在首次开机时自动应用并自毁。
   - 不修改上游源码的 tracked 文件，确保未来源码更新无任何 Git 冲突。
6. **K2P 纯 AP (Dumb AP) 与防挂死稳定性加固**：
   - 默认即**纯无线 AP 模式**：静态管理 IP `10.0.0.2`、网关/DNS 指向主路由 `10.0.0.1`，物理 WAN 口（`eth1`）并入 `br-lan` 实现全 5 口桥接，默认禁用 `wan`/`wan6`、`dnsmasq`、`odhcpd`、`firewall` 与全部纯 AP 冗余服务（`miniupnpd`/`ttyd`/`arpbind`/`wol`/`autoreboot`/`ubi-utils`）。
   - **驱动与内存防挂死**：彻底剔除与开源 `mt7615e` 冲突的 `kmod-mtk-hnat`、`kmod-nft-offload`、`kmod-nft-fullcone`；关闭 16MB NOR Flash 日志落盘改为 256KB 纯内存环形缓冲；启用 32MB `zram-swap` 与小内存 `sysctl`（`vm.min_free_kbytes=8192`、`nf_conntrack_max=4096`）。
   - **MT7621 硬件看门狗兜底**：预置 `/etc/init.d/hw-watchdog` 接管 `/dev/watchdog`，除监控调度/`ubus`/`br-lan`/`hostapd`（连续 3 分钟异常触发硬复位）外，有线链路 UP 时持续探测上级网关连通性（连续 5 分钟失联触发硬件硬复位），杜绝驱动静默挂死后需人工拔电。
   - 5 GHz 与主路由完全统一漫游配置（802.11k/v 开启、802.11r 关闭、`disassoc_low_ack=1`、`max_inactivity=300`），2.4 GHz 保持基础 WPA2-PSK 与 `disassoc_low_ack=0`、`max_inactivity=600`，全频段 `skip_inactivity_poll=0`。

---

## 使用方法

### 方式一：通过 GitHub Actions 编译（推荐）

1. 将本项目推送至你的 GitHub 仓库。
2. 进入仓库页面的 **Actions** 标签。
3. 在左侧选择 **Build OpenWrt (LEDE) Firmware** 工作流。
4. 点击 **Run workflow**：
   - **target_seed**: 目标设备配置文件名（默认 `jdcloud_re-ss-01`）
   - **custom_ip**: 后台管理 IP（默认 `10.0.0.1`）
   - **custom_ssid**: 默认 WiFi 名称（默认 `LEDE-WIFI`）
5. 编译完成后，在流水线页面的 **Artifacts** 区域直接下载固件镜像。

### 方式二：本地或自建环境使用

在已克隆好的 LEDE 源码根目录下，直接调用 `custom.sh` 即可完成全部配置注入：

```bash
# 1. 克隆 LEDE 源码
git clone https://github.com/coolsnowwolf/lede.git lede

# 2. 执行自定义脚本 (直接调用平台专属脚本，或通过 custom.sh 自动路由)
# 针对京东云 AX1800 Pro:
./custom/jdcloud_re-ss-01.sh lede
# 或针对斐讯 K2P:
# ./custom/phicomm_k2p.sh lede
# 或通用分发:
# ./custom.sh lede jdcloud_re-ss-01

# 3. 安装 feeds 依赖
cd lede
./scripts/feeds update -a
./scripts/feeds install -a

# 4. 加载目标设备配置并展开依赖
cp ../config/jdcloud_re-ss-01.seed.config .config
FORCE=1 make defconfig

# 5. 下载依赖包并开始编译
make download -j8
make -j$(nproc) || make -j1 V=s
```

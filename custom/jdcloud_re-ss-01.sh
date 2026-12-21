#!/usr/bin/env bash
# ==============================================================================
# 脚本：custom/jdcloud_re-ss-01.sh
# 作用：京东云 AX1800 Pro (IPQ60xx / RE-SS-01) 专用定制与环境配置
# ==============================================================================
set -euo pipefail

TARGET_DIR="${1:-lede}"
CUSTOM_LAN_IP="${CUSTOM_LAN_IP:-10.0.0.1}"
CUSTOM_NETMASK="${CUSTOM_NETMASK:-255.255.255.0}"
CUSTOM_WIFI_SSID="${CUSTOM_WIFI_SSID:-LEDE-WIFI}"
CUSTOM_WIFI_KEY="${CUSTOM_WIFI_KEY:-1234567890}"         # 默认密码 1234567890，留空为无密码
CUSTOM_WIFI_ENCRYPTION="${CUSTOM_WIFI_ENCRYPTION:-psk2}" # 默认 psk2 (WPA2-PSK) 加密
CUSTOM_WIFI_ENABLE="${CUSTOM_WIFI_ENABLE:-0}"           # 0=开启无线, 1=禁用
CUSTOM_HOSTNAME="${CUSTOM_HOSTNAME:-LEDE-Router}"
CUSTOM_TIMEZONE="${CUSTOM_TIMEZONE:-CST-8}"
CUSTOM_ZONENAME="${CUSTOM_ZONENAME:-Asia/Shanghai}"

# WAN 拨号相关变量
WAN_PROTO="${WAN_PROTO:-dhcp}"
PPPOE_USER="${PPPOE_USER:-}"
PPPOE_PASS="${PPPOE_PASS:-}"

if [ ! -d "${TARGET_DIR}" ]; then
    echo "[-] 错误: 目标源码目录 '${TARGET_DIR}' 不存在！" >&2
    exit 1
fi

echo "=========================================================="
echo "  [JDCloud RE-SS-01] 执行定制脚本与环境配置注入"
echo "=========================================================="
echo "源码目录:    ${TARGET_DIR}"
echo "默认管理 IP: ${CUSTOM_LAN_IP} (${CUSTOM_NETMASK})"
echo "默认 WiFi:   ${CUSTOM_WIFI_SSID} (5G 锁定 40 信道，与 K2P 161 信道错开)"
echo "WAN 口协议:  ${WAN_PROTO}"
echo "系统主机名:  ${CUSTOM_HOSTNAME}"
echo "=========================================================="

# ------------------------------------------------------------------------------
# 1. 配置 feeds.conf.default（置顶优先注入 passwall 官方源，剔除 helloworld）
# ------------------------------------------------------------------------------
FEEDS_CONF="${TARGET_DIR}/feeds.conf.default"
if [ -f "${FEEDS_CONF}" ]; then
    echo "[*] [1/4] 正在优化配置 ${FEEDS_CONF} ..."
    rm -f "${TARGET_DIR}/feeds.conf"
    sed -i '/helloworld/d' "${FEEDS_CONF}"
    sed -i -E '/^[[:space:]]*src-[a-z]+[[:space:]]+(passwall_packages|passwall2)([[:space:]]|$)/d' "${FEEDS_CONF}"
    sed -i '1i src-git passwall2 https://github.com/Openwrt-Passwall/openwrt-passwall2.git' "${FEEDS_CONF}"
    sed -i '1i src-git passwall_packages https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git;main' "${FEEDS_CONF}"
fi

# ------------------------------------------------------------------------------
# 2. 京东云 AX1800 Pro (IPQ60xx) 专用构建层补丁：
#    切换 FitImageLzma 强力压缩，确保内核体积严格对齐 0:HLOS 6MB 物理红线
# ------------------------------------------------------------------------------
IPQ60XX_MK="${TARGET_DIR}/target/linux/qualcommax/image/ipq60xx.mk"
if [ -f "${IPQ60XX_MK}" ]; then
    echo "[*] [2/4] 配置 FitImageLzma 压缩，锁定 KERNEL_SIZE 为 6144k (0:HLOS 物理上限)..."
    sed -i '/define Device\/jdcloud_re-ss-01/,/endef/ s/\$(call Device\/FitImage)/\$(call Device\/FitImageLzma)/' "${IPQ60XX_MK}"
    sed -i '/define Device\/jdcloud_re-ss-01/,/endef/ s/KERNEL_SIZE := 12288k/KERNEL_SIZE := 6144k/' "${IPQ60XX_MK}"
fi

# ------------------------------------------------------------------------------
# 2a. 修复 ath11k / mac80211 AP 侧 802.11r FT 的 PTK 下装竞态：
#     hostapd (5ace39b0) 会在 STA 关联前尝试下装 pairwise PTK，mac80211 返回 ENOENT，
#     形成 "nl80211: key addition failed"。延迟至关联后重试，与 K2P 保持一致。
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FT_PTK_PATCH="${SCRIPT_DIR}/../patches/896-ft-defer-ptk-installation.patch"
HOSTAPD_PATCH_DIR="${TARGET_DIR}/package/network/services/hostapd/patches"
if [ -f "${FT_PTK_PATCH}" ] && [ -d "${HOSTAPD_PATCH_DIR}" ]; then
    echo "[*] [2a/4] 注入 ath11k 802.11r FT PTK 延迟下装修复..."
    install -m 0644 "${FT_PTK_PATCH}" "${HOSTAPD_PATCH_DIR}/896-ft-defer-PTK-installation-for-unassociated-AP-clients.patch"
else
    echo "[-] 缺少 FT PTK 修复补丁或 hostapd patches 目录，拒绝生成未修复的 JDCloud 固件" >&2
    exit 1
fi

# 确保 hostapd-basic 编译时启用 CONFIG_WNM=y (802.11v BSS Transition 漫游支持)
HOSTAPD_BASIC_CONF="${TARGET_DIR}/package/network/services/hostapd/files/hostapd-basic.config"
if [ -f "${HOSTAPD_BASIC_CONF}" ]; then
    sed -i 's/#CONFIG_WNM=y/CONFIG_WNM=y/' "${HOSTAPD_BASIC_CONF}"
fi

# ------------------------------------------------------------------------------
# 2b. 启用 qca-nss-ecm 桥接漫游 FDB 迁移回调 (ECM_BAND_STEERING_ENABLE=y)：
#     对齐上游 qosmio/nss-packages (commit 8fb422e4)，让 ecm.ko 注册
#     br_fdb_update_register_notify / br_fdb_register_notify；终端在主路由 wlan0 与
#     外部 AP (如 K2P 所在的 lan2) 间漫游时，内核态立即失效该 MAC 的旧端口 NSS 加速流，
#     避免回包继续发往旧端口导致 10 秒+ 断流卡顿，同时保留千兆 NSS 硬件卸载。
# ------------------------------------------------------------------------------
ECM_MAKEFILE="${TARGET_DIR}/package/qca/qca-nss-ecm/Makefile"
if [ -f "${ECM_MAKEFILE}" ]; then
    echo "[*] [2b/4] 启用 qca-nss-ecm ECM_BAND_STEERING_ENABLE=y (桥接 FDB 漫游清流)..."
    sed -i 's/ECM_BAND_STEERING_ENABLE=n/ECM_BAND_STEERING_ENABLE=y/' "${ECM_MAKEFILE}"
    if ! grep -q 'ECM_BAND_STEERING_ENABLE=y' "${ECM_MAKEFILE}"; then
        echo "[-] 未能在 ${ECM_MAKEFILE} 中启用 ECM_BAND_STEERING_ENABLE=y，拒绝生成未修复的 JDCloud 固件" >&2
        exit 1
    fi
else
    echo "[-] 找不到 ${ECM_MAKEFILE}，拒绝生成未修复的 JDCloud 固件" >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# 3. 清理 CoreMark 定时跑分构建脚本
# ------------------------------------------------------------------------------
echo "[*] [3/4] 正在清理 CoreMark 定时跑分构建脚本..."
if [ -d "${TARGET_DIR}/feeds/packages/utils/coremark" ]; then
    find "${TARGET_DIR}/feeds/packages/utils/coremark" -type f -exec sed -i '/crontab/d' {} + 2>/dev/null || true
    find "${TARGET_DIR}/feeds/packages/utils/coremark" -type f -exec sed -i '/coremark\.sh/d' {} + 2>/dev/null || true
fi

# ------------------------------------------------------------------------------
# 4. 注入开机自配置脚本 (files/etc/uci-defaults/zzzz-custom-settings)
#    使用 zzzz- 前缀确保在 luci-app-passwall2 / zzz-default-settings 之后最后执行
# ------------------------------------------------------------------------------
echo "[*] [4/4] 正在注入京东云 AX1800 Pro 开机自启动优化配置..."
OVERLAY_DIR="${TARGET_DIR}/files/etc/uci-defaults"
mkdir -p "${OVERLAY_DIR}" "${TARGET_DIR}/files/etc/rc.d"
rm -f "${OVERLAY_DIR}/99-custom-settings"

# qca-nss-ecm.init 头部刻意用双空格 shebang 规避 OpenWrt 构建期自动 enable，
# 导致仅在 S10boot(uci-defaults) 中执行 enable 时首次刷机开机不会拉起。
# 预先内置 S19qca-nss-ecm 软链接，确保刷机首启即可按 START=19 自动加载 NSS ECM。
ln -sf "../init.d/qca-nss-ecm" "${TARGET_DIR}/files/etc/rc.d/S19qca-nss-ecm"

SETTING_SCRIPT="${OVERLAY_DIR}/zzzz-custom-settings"

cat << 'EOF' > "${SETTING_SCRIPT}"
#!/bin/sh
# OpenWrt First Boot Custom Initialization for JDCloud RE-SS-01
# Automatically executed on first system boot (after package defaults)

EOF

cat << EOF >> "${SETTING_SCRIPT}"
# 1. 设置 LAN 口 IP 与子网掩码
uci -q batch <<-UCI_LAN
	set network.lan.ipaddr='${CUSTOM_LAN_IP}'
	set network.lan.netmask='${CUSTOM_NETMASK}'
UCI_LAN
uci commit network

# 2. 配置 WAN 口协议 (DHCP 或 PPPoE) 与 LCP 心跳保活 (解决外网定时整网掉线)
if [ "${WAN_PROTO}" = "pppoe" ] && [ -n "${PPPOE_USER}" ]; then
	uci -q batch <<-UCI_WAN
		set network.wan.proto='pppoe'
		set network.wan.username='${PPPOE_USER}'
		set network.wan.password='${PPPOE_PASS}'
		set network.wan.ipv6='auto'
		set network.wan.keepalive='5 5'
	UCI_WAN
	uci commit network
fi

# 3. 防火墙与 QCA NSS 硬件卸载协同：
#    关闭与 NSS ECM / Passwall2 冲突的 nftables flow_offloading 与树外 fullcone，
#    由 QCA NSS ECM 作为唯一千兆硬件卸载引擎（依赖 CONFIG_KERNEL_DEBUG_FS=y）
uci -q batch <<-UCI_FW
	set firewall.@defaults[0].flow_offloading='0'
	set firewall.@defaults[0].flow_offloading_hw='0'
	set firewall.@defaults[0].fullcone='0'
UCI_FW
uci commit firewall

if [ -x /etc/init.d/qca-nss-ecm ]; then
	/etc/init.d/qca-nss-ecm enable 2>/dev/null || true
fi

# 4. IPv6 协议栈调优：适度缩短前缀通告周期与放宽源路由过滤
uci -q batch <<-UCI_IPV6
	set network.wan.sourcefilter='0'
	set network.wan6.sourcefilter='0'
	set dhcp.lan.ra_mininterval='30'
	set dhcp.lan.ra_maxinterval='90'
UCI_IPV6
uci commit network
uci commit dhcp

# 5. 设置系统主机名与时区
uci -q batch <<-UCI_SYS
	set system.@system[0].hostname='${CUSTOM_HOSTNAME}'
	set system.@system[0].timezone='${CUSTOM_TIMEZONE}'
	set system.@system[0].zonename='${CUSTOM_ZONENAME}'
UCI_SYS
uci commit system

# 6. 默认开启并配置 WiFi（高通 Wi-Fi 6 架构，5G 锁定 40 非 DFS 信道与 K2P 161 错开，仅 5G 启用 802.11k/v 无缝漫游）
if [ ! -f /etc/config/wireless ]; then
	/sbin/wifi config 2>/dev/null || true
fi

if [ -f /etc/config/wireless ]; then
	for dev in \$(uci show wireless | grep '=wifi-device' | cut -d'.' -f2 | cut -d'=' -f1); do
		uci set wireless.\${dev}.disabled='${CUSTOM_WIFI_ENABLE}'
		uci set wireless.\${dev}.country='CN'

		band=\$(uci -q get wireless.\${dev}.band || echo "")
		htmode=\$(uci -q get wireless.\${dev}.htmode || echo "")
		channel=\$(uci -q get wireless.\${dev}.channel || echo "0")

		is_5g=0
		if [ "\$band" = "5g" ] || [ "\$band" = "6g" ] || [ "\${channel:-0}" -gt 14 ] 2>/dev/null || echo "\$htmode" | grep -q -E 'VHT|HE80|HE160'; then
			is_5g=1
		fi

		if [ "\$is_5g" -eq 1 ]; then
			uci set wireless.\${dev}.channel='40'
			if echo "\$htmode" | grep -q -E 'HE'; then
				uci set wireless.\${dev}.htmode='HE80'
			else
				uci set wireless.\${dev}.htmode='VHT80'
			fi
		else
			if [ "\${channel:-0}" -gt 14 ] 2>/dev/null || [ "\${channel:-0}" -le 0 ] 2>/dev/null; then
				uci set wireless.\${dev}.channel='1'
			fi
			if echo "\$htmode" | grep -q -E 'HE'; then
				uci set wireless.\${dev}.htmode='HE20'
			elif echo "\$htmode" | grep -q -E 'VHT|HT40'; then
				uci set wireless.\${dev}.htmode='HT20'
			fi
		fi
	done

	for iface in \$(uci show wireless | grep '=wifi-iface' | cut -d'.' -f2 | cut -d'=' -f1); do
		dev=\$(uci -q get wireless.\${iface}.device || echo "")
		band=\$(uci -q get wireless.\${dev}.band || echo "")
		htmode=\$(uci -q get wireless.\${dev}.htmode || echo "")
		channel=\$(uci -q get wireless.\${dev}.channel || echo "0")

		uci set wireless.\${iface}.disabled='0'
		uci set wireless.\${iface}.isolate='0'
		uci set wireless.\${iface}.disassoc_low_ack='0'
		uci set wireless.\${iface}.skip_inactivity_poll='0'
		uci set wireless.\${iface}.max_inactivity='600'

		is_5g=0
		if [ "\$band" = "5g" ] || [ "\$band" = "6g" ] || [ "\${channel:-0}" -gt 14 ] 2>/dev/null || echo "\$htmode" | grep -q -E 'VHT|HE80|HE160'; then
			is_5g=1
		fi

		if [ "\$is_5g" -eq 1 ]; then
			uci set wireless.\${iface}.ssid='${CUSTOM_WIFI_SSID}_5G'
		else
			uci set wireless.\${iface}.ssid='${CUSTOM_WIFI_SSID}'
		fi

		if [ -n "${CUSTOM_WIFI_KEY}" ]; then
			uci set wireless.\${iface}.encryption='${CUSTOM_WIFI_ENCRYPTION:-psk2}'
			uci set wireless.\${iface}.key='${CUSTOM_WIFI_KEY}'
		else
			uci set wireless.\${iface}.encryption='none'
			uci -q delete wireless.\${iface}.key
		fi

		if [ "\$is_5g" -eq 1 ]; then
			# 5 GHz 统一无缝漫游配置（与 K2P 完全对齐）：
			# 开启 802.11k/v + disassoc_low_ack=1（快速释放静默漫游离开的僵尸 STA），
			# 关闭 wnm_sleep_mode 与 802.11r（避免异构跨内核 FT 兼容断流）
			uci set wireless.\${iface}.disassoc_low_ack='1'
			uci set wireless.\${iface}.max_inactivity='300'
			uci set wireless.\${iface}.ieee80211k='1'
			uci set wireless.\${iface}.rrm_neighbor_report='1'
			uci set wireless.\${iface}.rrm_beacon_report='1'
			uci set wireless.\${iface}.bss_transition='1'
			uci set wireless.\${iface}.wnm_sleep_mode='0'
			uci set wireless.\${iface}.ieee80211r='0'
			uci -q delete wireless.\${iface}.ft_over_ds
			uci -q delete wireless.\${iface}.ft_psk_generate_local
			uci -q delete wireless.\${iface}.mobility_domain
		else
			# 2.4 GHz 统一留在纯 WPA2-PSK（与 K2P 完全对齐），避免 IoT 设备因 k/v/r 扩展 IE 断开
			uci set wireless.\${iface}.disassoc_low_ack='0'
			uci set wireless.\${iface}.max_inactivity='600'
			uci set wireless.\${iface}.ieee80211k='0'
			uci set wireless.\${iface}.rrm_neighbor_report='0'
			uci set wireless.\${iface}.rrm_beacon_report='0'
			uci set wireless.\${iface}.bss_transition='0'
			uci set wireless.\${iface}.wnm_sleep_mode='0'
			uci set wireless.\${iface}.ieee80211r='0'
			uci -q delete wireless.\${iface}.ft_over_ds
			uci -q delete wireless.\${iface}.ft_psk_generate_local
			uci -q delete wireless.\${iface}.mobility_domain
		fi
	done
	uci commit wireless
	/sbin/wifi reload 2>/dev/null || true
fi

# 7. Passwall2 分流策略与防高负载卡死调优：
#    - 未分类与游戏流量直连、关闭本机代理、开启直连 IP 写入 nftset 以走 QCA NSS 硬件卸载
#    - UDP 仅转发 53 端口，避免 QUIC/BT-uTP 高并发打爆用户态 Xray 与 CPU
#    - 限制 Xray Go 堆上限与核心数，预留 1 核给内核转发/PPPoE/Wi-Fi 管理面，杜绝高负载卡死
if [ -f /etc/config/passwall2 ]; then
	uci -q batch <<-UCI_PW
		set passwall2.rulenode.default_node='_direct'
		set passwall2.rulenode.ProxyGame='_direct'
		set passwall2.rulenode.write_ipset_direct='1'
		set passwall2.rulenode.enable_geoview_ip='1'
		set passwall2.@global[0].localhost_proxy='0'
		set passwall2.@global_forwarding[0].udp_redir_ports='53'
		delete passwall2.@global_forwarding[0].tcp_no_redir_ports
	UCI_PW
	uci commit passwall2
fi

if [ -f /etc/init.d/passwall2 ] && ! grep -q "GOMEMLIMIT=" /etc/init.d/passwall2; then
	awk '/^STOP=/{print; print "export GOMEMLIMIT=110MiB"; print "export GOGC=40"; print "export GOMAXPROCS=3"; next} {print}' /etc/init.d/passwall2 > /tmp/passwall2.init && mv /tmp/passwall2.init /etc/init.d/passwall2 && chmod +x /etc/init.d/passwall2
fi

if [ -f /etc/init.d/passwall2_server ] && ! grep -q "GOMEMLIMIT=" /etc/init.d/passwall2_server; then
	awk '/^START=/{print; print "export GOMEMLIMIT=40MiB"; print "export GOGC=30"; print "export GOMAXPROCS=2"; next} {print}' /etc/init.d/passwall2_server > /tmp/passwall2_server.init && mv /tmp/passwall2_server.init /etc/init.d/passwall2_server && chmod +x /etc/init.d/passwall2_server
fi

# 8. 对齐 SSH Banner 版本信息
if [ -f /etc/banner ]; then
	sed -i -E 's/OpenWrt[[:space:]]+[0-9.]+/LEDE R26.05.20/g' /etc/banner
fi

# 9. 系统日志保留 1MB 内存环形缓冲，避免持续写入 eMMC 造成磨损与 F2FS I/O 抖动
uci -q batch <<-UCI_LOG
	delete system.@system[0].log_file
	set system.@system[0].log_size='1024'
UCI_LOG
uci commit system

# 10. 缩减 nlbwmon 内存 Netlink 缓冲区至 2MB
if [ -f /etc/config/nlbwmon ]; then
	uci -q set nlbwmon.@nlbwmon[0].netlink_buffer_size='2097152'
	uci commit nlbwmon
fi

# 11. 系统网络与内存防卡死内核参数调优（zz- 前缀确保晚于 qca-nss-drv.conf 生效）
rm -f /etc/sysctl.d/99-network-stability.conf
cat << 'SYSCTL_EOF' > /etc/sysctl.d/zz-99-network-stability.conf
net.ipv4.tcp_max_syn_backlog=2048
net.core.netdev_max_backlog=2048
# 预留 16MB 原子内存，保护 ath11k / nss-dp DMA 分配不卡死
vm.min_free_kbytes=16384
# 配合 ZRAM 压缩内存交换，避免高负载下过早回收或颠簸
vm.swappiness=20
# 适度回收 inode 与 dentry 缓存，防止 PageCache 占死内存
vm.vfs_cache_pressure=150
# 限制单条 Socket 缓冲上限，防止多线程代理下载吃光不可换出内核内存
net.core.rmem_max=1048576
net.core.wmem_max=1048576
net.ipv4.tcp_rmem=4096 65536 1048576
net.ipv4.tcp_wmem=4096 65536 1048576
# 控制 conntrack 上限与超时，防止高并发下载/BT 死 Peer 半开连接撑爆连接表
net.netfilter.nf_conntrack_max=32768
net.netfilter.nf_conntrack_tcp_timeout_established=1800
net.netfilter.nf_conntrack_tcp_timeout_syn_sent=30
net.netfilter.nf_conntrack_tcp_timeout_fin_wait=60
net.netfilter.nf_conntrack_tcp_timeout_time_wait=60
net.netfilter.nf_conntrack_udp_timeout=30
net.netfilter.nf_conntrack_udp_timeout_stream=60
# 扩容 NSS 硬件连接表（覆盖默认 4096）
dev.nss.ipv4cfg.ipv4_conn=8192
dev.nss.ipv6cfg.ipv6_conn=8192
SYSCTL_EOF
sysctl -e -p /etc/sysctl.d/zz-99-network-stability.conf 2>/dev/null || true

# 12. 启用 ZRAM 内存压缩交换（128MB）并清理旧版慢速 eMMC Swapfile（防止 Go GC 触发 eMMC 交换颠簸死锁）
if [ -f /overlay/swapfile ]; then
	swapoff /overlay/swapfile 2>/dev/null || true
	rm -f /overlay/swapfile 2>/dev/null || true
fi
if [ -f /etc/rc.local ]; then
	sed -i '/\/overlay\/swapfile/d' /etc/rc.local 2>/dev/null || true
fi
uci -q set system.@system[0].zram_size_mb='128'
uci commit system
if [ -x /etc/init.d/zram ]; then
	/etc/init.d/zram enable 2>/dev/null || true
fi

# 13. 启用高通硬件看门狗业务接管服务（卡死或核心面长期无响应时自动硬复位）
if [ -x /etc/init.d/hw-watchdog ]; then
	/etc/init.d/hw-watchdog enable 2>/dev/null || true
fi

# 14. 彻底清理与阻断 CoreMark 定时跑分任务
sed -i '/coremark/d' /etc/crontabs/root 2>/dev/null || true
rm -f /etc/coremark.sh /etc/uci-defaults/xxx-coremark 2>/dev/null || true

exit 0
EOF

chmod +x "${SETTING_SCRIPT}"

# ------------------------------------------------------------------------------
# 5. 注入高通硬件看门狗健康接管服务 (/usr/sbin/hw-watchdog.sh + /etc/init.d/hw-watchdog)
#    开机 120 秒后从 procd 接管 /dev/watchdog：
#    - 彻底卡死/调度饿死/I/O 僵死时，30 秒未喂狗由 QCOM_WDT 直接硬复位
#    - ubus/netifd/br-lan 连续 3 分钟无响应时，sync 后主动停止喂狗触发硬复位
#    - 服务正常停止或 sysupgrade 时，自动 magicclose 并安全交还 procd
# ------------------------------------------------------------------------------
WDT_BIN_DIR="${TARGET_DIR}/files/usr/sbin"
WDT_INIT_DIR="${TARGET_DIR}/files/etc/init.d"
mkdir -p "${WDT_BIN_DIR}" "${WDT_INIT_DIR}"

cat << 'WDT_SH_EOF' > "${WDT_BIN_DIR}/hw-watchdog.sh"
#!/bin/sh
# Hardware Watchdog Health Feeder for JDCloud RE-SS-01 (QCOM_WDT)

WDT_DEV="/dev/watchdog"
BOOT_GRACE_SEC=120
CHECK_INTERVAL=10
MAX_FAILS=18
WDT_OWNED=0

log_msg() {
	logger -t hw-watchdog "$1" 2>/dev/null || true
}

handback_procd() {
	if [ "$WDT_OWNED" -eq 1 ]; then
		printf 'V' >&3 2>/dev/null || true
		exec 3>&- 2>/dev/null || true
		WDT_OWNED=0
	fi
	ubus call system watchdog '{"magicclose":false,"stop":false}' >/dev/null 2>&1 || true
}

cleanup() {
	log_msg "Stopping hw-watchdog, handing /dev/watchdog back to procd"
	handback_procd
	exit 0
}

trap cleanup TERM INT

[ -c "$WDT_DEV" ] || {
	log_msg "Watchdog device $WDT_DEV not found, exiting"
	exit 0
}

# 开机保护期：前 120 秒由 procd 正常喂狗，避免启动阶段误触发重启
while :; do
	up_sec=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)
	[ "$up_sec" -ge "$BOOT_GRACE_SEC" ] && break
	sleep 5
done

# 从 procd 平滑接管 /dev/watchdog
ubus call system watchdog '{"magicclose":true,"stop":true}' >/dev/null 2>&1 || {
	log_msg "Failed to request watchdog release from procd, exiting"
	exit 1
}

if ! exec 3>"$WDT_DEV"; then
	log_msg "Failed to open $WDT_DEV, restoring procd watchdog"
	handback_procd
	exit 1
fi
WDT_OWNED=1
printf 'X' >&3 2>/dev/null || true
log_msg "Took over $WDT_DEV from procd (interval=${CHECK_INTERVAL}s, max_fails=${MAX_FAILS})"

run_timed() {
	if command -v timeout >/dev/null 2>&1; then
		timeout 5 "$@"
	else
		"$@"
	fi
}

check_health() {
	# 1. /tmp 可写（验证调度与内存基本可用）
	printf '%s\n' "$(date +%s)" > /tmp/.hw-watchdog.hb 2>/dev/null || return 1
	# 2. ubus + netifd 响应正常
	run_timed ubus -t 4 call network.interface.lan status >/dev/null 2>&1 || return 1
	# 3. br-lan 处于 UP 状态（仅检查网桥自身，不因拔掉网线或外网断网误判）
	ip link show br-lan 2>/dev/null | grep -q 'UP' || return 1
	return 0
}

fail_count=0
while :; do
	if check_health; then
		if [ "$fail_count" -gt 0 ]; then
			log_msg "System health recovered after ${fail_count} failed checks"
		fi
		fail_count=0
		printf 'X' >&3 2>/dev/null || true
	else
		fail_count=$((fail_count + 1))
		log_msg "Health check failed (${fail_count}/${MAX_FAILS})"
		if [ "$fail_count" -ge "$MAX_FAILS" ]; then
			log_msg "Persistent failure reached threshold; syncing and halting watchdog feed for hardware reset"
			echo "<3>hw-watchdog: persistent health failure, triggering QCOM_WDT hardware reset" > /dev/kmsg 2>/dev/null || true
			run_timed sync 2>/dev/null || true
			# 保持 fd 3 打开且不写 'V'，约 30 秒后由 QCOM_WDT 硬件直接复位
			sleep 60
		else
			printf 'X' >&3 2>/dev/null || true
		fi
	fi
	sleep "$CHECK_INTERVAL"
done
WDT_SH_EOF
chmod +x "${WDT_BIN_DIR}/hw-watchdog.sh"

cat << 'WDT_INIT_EOF' > "${WDT_INIT_DIR}/hw-watchdog"
#!/bin/sh /etc/rc.common

START=99
STOP=10
USE_PROCD=1

start_service() {
	[ -c /dev/watchdog ] || return 0
	procd_open_instance
	procd_set_param command /usr/sbin/hw-watchdog.sh
	procd_set_param respawn 3600 5 5
	procd_close_instance
}
WDT_INIT_EOF
chmod +x "${WDT_INIT_DIR}/hw-watchdog"

echo "[✓] 京东云 AX1800 Pro 自定义启动配置与硬件看门狗注入成功: ${SETTING_SCRIPT}"
echo "=========================================================="

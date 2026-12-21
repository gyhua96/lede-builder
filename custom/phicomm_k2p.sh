#!/usr/bin/env bash
# ==============================================================================
# 脚本：custom/phicomm_k2p.sh
# 作用：斐讯 K2P (MT7621 / ramips) 纯无线 AP (Dumb AP) 专用定制与稳定性加固
# ==============================================================================
set -euo pipefail

TARGET_DIR="${1:-lede}"
CUSTOM_LAN_IP="${CUSTOM_LAN_IP:-10.0.0.2}"
CUSTOM_NETMASK="${CUSTOM_NETMASK:-255.255.255.0}"
CUSTOM_GATEWAY="${CUSTOM_GATEWAY:-10.0.0.1}"
CUSTOM_DNS="${CUSTOM_DNS:-${CUSTOM_GATEWAY}}"
CUSTOM_WIFI_SSID="${CUSTOM_WIFI_SSID:-LEDE-WIFI}"
CUSTOM_WIFI_KEY="${CUSTOM_WIFI_KEY:-1234567890}"         # 默认密码 1234567890，留空为无密码
CUSTOM_WIFI_ENCRYPTION="${CUSTOM_WIFI_ENCRYPTION:-psk2}" # 默认 psk2 (WPA2-PSK) 加密
CUSTOM_WIFI_ENABLE="${CUSTOM_WIFI_ENABLE:-0}"           # 0=开启无线, 1=禁用
CUSTOM_WIFI_11R="${CUSTOM_WIFI_11R:-0}"                 # 5 GHz 802.11r FT 快速漫游（异构跨内核组网默认关闭，与主路由保持一致）
CUSTOM_HOSTNAME="${CUSTOM_HOSTNAME:-K2P-AP}"
CUSTOM_TIMEZONE="${CUSTOM_TIMEZONE:-CST-8}"
CUSTOM_ZONENAME="${CUSTOM_ZONENAME:-Asia/Shanghai}"

if [ ! -d "${TARGET_DIR}" ]; then
    echo "[-] 错误: 目标源码目录 '${TARGET_DIR}' 不存在！" >&2
    exit 1
fi

echo "=========================================================="
echo "  [Phicomm K2P] 执行纯 AP (Dumb AP) 定制与稳定性加固"
echo "=========================================================="
echo "源码目录:    ${TARGET_DIR}"
echo "运行模式:    纯无线 AP (Dumb AP，全 5 口桥接 br-lan)"
echo "默认管理 IP: ${CUSTOM_LAN_IP} (${CUSTOM_NETMASK})"
echo "上级网关/DNS: ${CUSTOM_GATEWAY} / ${CUSTOM_DNS}"
echo "默认 WiFi:   ${CUSTOM_WIFI_SSID} (5G 锁定 149 信道)"
echo "系统主机名:  ${CUSTOM_HOSTNAME}"
echo "=========================================================="

# ------------------------------------------------------------------------------
# 1. 配置 feeds.conf.default（剔除无关 helloworld 源）
# ------------------------------------------------------------------------------
FEEDS_CONF="${TARGET_DIR}/feeds.conf.default"
if [ -f "${FEEDS_CONF}" ]; then
    echo "[*] [1/5] 正在精简配置 ${FEEDS_CONF} ..."
    rm -f "${TARGET_DIR}/feeds.conf"
    sed -i '/helloworld/d' "${FEEDS_CONF}"
fi

# ------------------------------------------------------------------------------
# 2. 斐讯 K2P (MT7621) 专用构建层：
#    使用上游开源 mt7615e + firmware；显式剔除与开源驱动冲突的 kmod-mtk-hnat。
# ------------------------------------------------------------------------------
MT7621_MK="${TARGET_DIR}/target/linux/ramips/image/mt7621.mk"
if [ -f "${MT7621_MK}" ]; then
    echo "[*] [2/5] 配置 K2P 开源 mt7615e 驱动、wpad-basic-openssl 并排除 kmod-mtk-hnat..."
    sed -i -E 's/DEVICE_PACKAGES := .*kmod-mt7615d_dbdc.*/DEVICE_PACKAGES := kmod-mt7615e kmod-mt7615-firmware -wpad-openssl -wpad-mesh-openssl wpad-basic-openssl -uboot-envtools -kmod-mtk-hnat/' "${MT7621_MK}"
fi

# ------------------------------------------------------------------------------
# 2a. 修复 mt76/MT7615E AP 侧 802.11r FT 的 PTK 下装竞态：
#     hostapd 会在 STA 关联前尝试下装 pairwise PTK，mac80211 返回 ENOENT，
#     形成 "nl80211: key addition failed"。延迟至关联后重试。
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FT_PTK_PATCH="${SCRIPT_DIR}/../patches/896-ft-defer-ptk-installation.patch"
HOSTAPD_PATCH_DIR="${TARGET_DIR}/package/network/services/hostapd/patches"
if [ -f "${FT_PTK_PATCH}" ] && [ -d "${HOSTAPD_PATCH_DIR}" ]; then
    echo "[*] [2a/5] 注入 MT7615E 802.11r FT PTK 延迟下装修复..."
    install -m 0644 "${FT_PTK_PATCH}" "${HOSTAPD_PATCH_DIR}/896-ft-defer-PTK-installation-for-unassociated-AP-clients.patch"
else
    echo "[-] 缺少 FT PTK 修复补丁或 hostapd patches 目录，拒绝生成未修复的 K2P 固件" >&2
    exit 1
fi

# 确保 hostapd-basic 编译时启用 CONFIG_WNM=y (802.11v BSS Transition 漫游支持)
HOSTAPD_BASIC_CONF="${TARGET_DIR}/package/network/services/hostapd/files/hostapd-basic.config"
if [ -f "${HOSTAPD_BASIC_CONF}" ]; then
    sed -i 's/#CONFIG_WNM=y/CONFIG_WNM=y/' "${HOSTAPD_BASIC_CONF}"
fi

# ------------------------------------------------------------------------------
# 3. 清理 CoreMark 定时跑分构建脚本
# ------------------------------------------------------------------------------
echo "[*] [3/5] 正在清理 CoreMark 定时跑分构建脚本..."
if [ -d "${TARGET_DIR}/feeds/packages/utils/coremark" ]; then
    find "${TARGET_DIR}/feeds/packages/utils/coremark" -type f -exec sed -i '/crontab/d' {} + 2>/dev/null || true
    find "${TARGET_DIR}/feeds/packages/utils/coremark" -type f -exec sed -i '/coremark\.sh/d' {} + 2>/dev/null || true
fi

# ------------------------------------------------------------------------------
# 4. 注入开机自配置脚本 (files/etc/uci-defaults/zzzz-custom-settings)
#    使用 zzzz- 前缀确保晚于 zzz-default-settings 执行，避免默认值被覆盖
# ------------------------------------------------------------------------------
echo "[*] [4/5] 正在注入斐讯 K2P 纯 AP (Dumb AP) 开机自启动优化配置..."
OVERLAY_DIR="${TARGET_DIR}/files/etc/uci-defaults"
mkdir -p "${OVERLAY_DIR}"
rm -f "${OVERLAY_DIR}/99-custom-settings"

SETTING_SCRIPT="${OVERLAY_DIR}/zzzz-custom-settings"

cat << 'EOF' > "${SETTING_SCRIPT}"
#!/bin/sh
# OpenWrt First Boot Custom Initialization for Phicomm K2P (Dumb AP Mode)
# Automatically executed on first system boot (after package defaults)

EOF

cat << EOF >> "${SETTING_SCRIPT}"
# 1. 纯无线 AP (Dumb AP) 网络配置：
#    - LAN 静态 IP (${CUSTOM_LAN_IP})，网关与 DNS 指向主路由 (${CUSTOM_GATEWAY})
#    - 禁用 WAN/WAN6 拨号接口，将物理 WAN 口 (eth1) 并入 br-lan 实现全 5 口交换桥接
uci -q batch <<-UCI_NET
	set network.globals.packet_steering='1'
	set network.lan.proto='static'
	set network.lan.ipaddr='${CUSTOM_LAN_IP}'
	set network.lan.netmask='${CUSTOM_NETMASK}'
	set network.lan.gateway='${CUSTOM_GATEWAY}'
	set network.lan.dns='${CUSTOM_DNS}'
	set network.lan.delegate='0'
	set network.wan.auto='0'
	set network.wan6.auto='0'
UCI_NET

# 将 eth1 并入 br-lan 桥接（同时保留原有 eth0，使全部 5 个网口均可作上联/下联交换口）
for sec in \$(uci show network | grep "=device" | cut -d'.' -f2 | cut -d'=' -f1); do
	if [ "\$(uci -q get network.\${sec}.name)" = "br-lan" ]; then
		uci -q del_list network.\${sec}.ports='eth1'
		uci add_list network.\${sec}.ports='eth1'
	fi
done
uci commit network

# 2. 关闭本机 DHCPv4 / DHCPv6 / IPv6 RA 服务（全部交由主路由统一分配）
uci -q batch <<-UCI_DHCP
	set dhcp.lan.ignore='1'
	set dhcp.lan.dhcpv4='disabled'
	set dhcp.lan.dhcpv6='disabled'
	set dhcp.lan.ra='disabled'
	set dhcp.wan.ignore='1'
UCI_DHCP
uci commit dhcp

# 3. 防火墙卸载清零 & 兜底阻止 mtkhnat / nft-offload / nft-fullcone 自动加载
if [ -f /etc/config/firewall ]; then
	uci -q batch <<-UCI_FW
		set firewall.@defaults[0].flow_offloading='0'
		set firewall.@defaults[0].flow_offloading_hw='0'
		set firewall.@defaults[0].fullcone='0'
	UCI_FW
	uci commit firewall
fi

mkdir -p /root/modules.disabled
for mod in 55-mtk-hnat nft-offload nft-fullcone; do
	if [ -f "/etc/modules.d/\${mod}" ]; then
		mv "/etc/modules.d/\${mod}" "/root/modules.disabled/\${mod}" 2>/dev/null || true
	fi
done

# 4. 禁用纯 AP 模式下完全不需要的服务，释放宝贵的 128MB 内存并防止与主路由冲突
for svc in firewall dnsmasq odhcpd miniupnpd ttyd arpbind luci-client-history ubihealthd etherwake autoreboot; do
	if [ -x "/etc/init.d/\${svc}" ]; then
		"/etc/init.d/\${svc}" stop 2>/dev/null || true
		"/etc/init.d/\${svc}" disable 2>/dev/null || true
	fi
done

# 5. 设置系统主机名、时区、纯内存日志（禁止写入 16MB NOR Flash）与 32MB ZRAM
rm -rf /etc/log 2>/dev/null || true
uci -q batch <<-UCI_SYS
	set system.@system[0].hostname='${CUSTOM_HOSTNAME}'
	set system.@system[0].timezone='${CUSTOM_TIMEZONE}'
	set system.@system[0].zonename='${CUSTOM_ZONENAME}'
	delete system.@system[0].log_file
	set system.@system[0].log_size='256'
	set system.@system[0].zram_size_mb='32'
UCI_SYS
uci commit system

if [ -x /etc/init.d/zram ]; then
	/etc/init.d/zram enable 2>/dev/null || true
fi

# 6. 默认开启并配置 WiFi（开源 mt7615e 驱动，5G 锁定 149 高频纯净信道，仅 5G 启用 802.11k/v/r 漫游）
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
			uci set wireless.\${dev}.channel='149'
			uci set wireless.\${dev}.htmode='VHT80'
		else
			if [ "\${channel:-0}" -gt 14 ] 2>/dev/null || [ "\${channel:-0}" -le 0 ] 2>/dev/null; then
				uci set wireless.\${dev}.channel='6'
			fi
			if echo "\$htmode" | grep -q -E 'VHT|HE80|HE160|HT40'; then
				uci set wireless.\${dev}.htmode='HT20'
			fi
		fi
	done

	for iface in \$(uci show wireless | grep '=wifi-iface' | cut -d'.' -f2 | cut -d'=' -f1); do
		dev=\$(uci -q get wireless.\${iface}.device || echo "")
		band=\$(uci -q get wireless.\${dev}.band || echo "")
		htmode=\$(uci -q get wireless.\${dev}.htmode || echo "")
		channel=\$(uci -q get wireless.\${dev}.channel || echo "0")
		if_name=\$(uci -q get wireless.\${iface}.ifname || echo "")

		# 过滤遗留的虚拟接口
		if echo "\$if_name" | grep -q -E 'wds|apcli'; then
			uci -q delete wireless.\${iface}.ssid
			continue
		fi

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
			# 仅 5 GHz 开启 802.11k/v 与 disassoc_low_ack=1（快速释放静默漫游离开的僵尸 STA）
			uci set wireless.\${iface}.disassoc_low_ack='1'
			uci set wireless.\${iface}.max_inactivity='300'
			uci set wireless.\${iface}.ieee80211k='1'
			uci set wireless.\${iface}.rrm_neighbor_report='1'
			uci set wireless.\${iface}.rrm_beacon_report='1'
			uci set wireless.\${iface}.bss_transition='1'
			uci set wireless.\${iface}.wnm_sleep_mode='0'

			# 802.11r 快速漫游：使用 over-the-air FT (ft_over_ds=0)，与主路由共享 mobility_domain
			uci set wireless.\${iface}.ieee80211r='${CUSTOM_WIFI_11R}'
			if [ '${CUSTOM_WIFI_11R}' = '1' ]; then
				uci set wireless.\${iface}.ft_over_ds='0'
				uci set wireless.\${iface}.ft_psk_generate_local='1'
				uci set wireless.\${iface}.mobility_domain='e4a1'
			else
				uci -q delete wireless.\${iface}.ft_over_ds
				uci -q delete wireless.\${iface}.ft_psk_generate_local
				uci -q delete wireless.\${iface}.mobility_domain
			fi
		else
			# 2.4 GHz 留在纯 WPA2-PSK，避免 IoT 因 k/v/r 扩展 IE 断开。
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

# 7. 对齐 SSH Banner 版本信息
if [ -f /etc/banner ]; then
	sed -i -E 's/OpenWrt[[:space:]]+[0-9.]+/LEDE R26.05.20/g' /etc/banner
fi

# 8. 128MB 小内存与纯 AP 内核参数调优（zz- 前缀确保覆盖 11-nf-conntrack.conf 等默认大表）
rm -f /etc/sysctl.d/99-network-stability.conf
cat << 'SYSCTL_EOF' > /etc/sysctl.d/zz-99-network-stability.conf
# Phicomm K2P (116MB RAM / MT7621A Dumb AP) stability tuning
# 预留 8MB 原子内存池，保护 mt7615e / mtk_soc_eth DMA 分配不卡死
vm.min_free_kbytes=8192
vm.swappiness=20
vm.vfs_cache_pressure=150
net.ipv4.tcp_max_syn_backlog=512
net.core.netdev_max_backlog=512
net.core.rmem_max=524288
net.core.wmem_max=524288
net.netfilter.nf_conntrack_max=4096
net.netfilter.nf_conntrack_tcp_timeout_established=600
net.netfilter.nf_conntrack_tcp_timeout_syn_sent=30
net.netfilter.nf_conntrack_udp_timeout=30
net.netfilter.nf_conntrack_udp_timeout_stream=60
SYSCTL_EOF
sysctl -e -p /etc/sysctl.d/zz-99-network-stability.conf 2>/dev/null || true

# 9. 启用 MT7621 硬件看门狗业务接管服务（驱动/网口静默挂死时自动硬复位恢复）
if [ -x /etc/init.d/hw-watchdog ]; then
	/etc/init.d/hw-watchdog enable 2>/dev/null || true
fi

# 10. 彻底清理与阻断 CoreMark 定时跑分任务
sed -i '/coremark/d' /etc/crontabs/root 2>/dev/null || true
rm -f /etc/coremark.sh /etc/uci-defaults/xxx-coremark 2>/dev/null || true

exit 0
EOF

chmod +x "${SETTING_SCRIPT}"

# ------------------------------------------------------------------------------
# 5. 注入 MT7621 硬件看门狗健康接管服务 (/usr/sbin/hw-watchdog.sh + /etc/init.d/hw-watchdog)
#    开机 120 秒后从 procd 接管 /dev/watchdog：
#    - 彻底卡死/调度饿死时，30 秒未喂狗由 MT7621_WDT 直接硬件复位
#    - /tmp / ubus / netifd / br-lan / hostapd 连续 3 分钟异常，或 eth0 有线连接 UP 但
#      上级网关连续 5 分钟不可达时，sync 后主动停止喂狗触发硬件硬复位
#    - 服务正常停止或 sysupgrade 时，自动 magicclose 并安全交还 procd
# ------------------------------------------------------------------------------
echo "[*] [5/5] 正在注入 K2P 硬件看门狗健康接管服务..."
WDT_BIN_DIR="${TARGET_DIR}/files/usr/sbin"
WDT_INIT_DIR="${TARGET_DIR}/files/etc/init.d"
mkdir -p "${WDT_BIN_DIR}" "${WDT_INIT_DIR}"

cat << 'WDT_SH_EOF' > "${WDT_BIN_DIR}/hw-watchdog.sh"
#!/bin/sh
# Hardware Watchdog Health Feeder for Phicomm K2P (MT7621_WDT)

WDT_DEV="/dev/watchdog"
BOOT_GRACE_SEC=120
CHECK_INTERVAL=10
MAX_CORE_FAILS=18
MAX_GW_FAILS=30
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
log_msg "Took over $WDT_DEV from procd (interval=${CHECK_INTERVAL}s, core_fails=${MAX_CORE_FAILS}, gw_fails=${MAX_GW_FAILS})"

check_core_health() {
	# 1. /tmp 可写（验证调度与内存可用）
	printf '%s\n' "$(date +%s)" > /tmp/.hw-watchdog.hb 2>/dev/null || return 1
	# 2. ubus + netifd 响应正常
	ubus -t 4 call network.interface.lan status >/dev/null 2>&1 || return 1
	# 3. br-lan 处于 UP 状态
	ip link show br-lan 2>/dev/null | grep -q 'UP' || return 1
	# 4. hostapd 无线服务存活
	pidof hostapd >/dev/null 2>&1 || return 1
	return 0
}

check_gw_health() {
	# 仅当 eth0 或 eth1 物理链路 UP 且配置了上级网关时探测，拔掉网线不会误重启
	c0=$(cat /sys/class/net/eth0/carrier 2>/dev/null || echo 0)
	c1=$(cat /sys/class/net/eth1/carrier 2>/dev/null || echo 0)
	[ "$c0" = "1" ] || [ "$c1" = "1" ] || return 0
	gw=$(uci -q get network.lan.gateway || echo "")
	[ -n "$gw" ] || return 0
	ping -c 1 -W 3 "$gw" >/dev/null 2>&1
}

trigger_hw_reset() {
	reason="$1"
	log_msg "Persistent failure ($reason); syncing and halting watchdog feed for MT7621 hardware reset"
	echo "<3>hw-watchdog: $reason, triggering MT7621 hardware reset" > /dev/kmsg 2>/dev/null || true
	sync 2>/dev/null || true
	# 保持 fd 3 打开且不写 'V'，约 30 秒后由 MT7621_WDT 硬件直接复位
	sleep 60
}

core_fails=0
gw_fails=0
while :; do
	if check_core_health; then
		[ "$core_fails" -gt 0 ] && log_msg "Core health recovered after ${core_fails} failed checks"
		core_fails=0
	else
		core_fails=$((core_fails + 1))
		log_msg "Core health check failed (${core_fails}/${MAX_CORE_FAILS})"
	fi

	if check_gw_health; then
		[ "$gw_fails" -gt 0 ] && log_msg "Gateway reachability recovered after ${gw_fails} failed checks"
		gw_fails=0
	else
		gw_fails=$((gw_fails + 1))
		[ $((gw_fails % 6)) -eq 1 ] && log_msg "Gateway ping failed (${gw_fails}/${MAX_GW_FAILS})"
	fi

	if [ "$core_fails" -ge "$MAX_CORE_FAILS" ]; then
		trigger_hw_reset "core health failure (${core_fails}/${MAX_CORE_FAILS})"
	elif [ "$gw_fails" -ge "$MAX_GW_FAILS" ]; then
		trigger_hw_reset "eth/gateway unreachable (${gw_fails}/${MAX_GW_FAILS})"
	else
		printf 'X' >&3 2>/dev/null || true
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

echo "[✓] 斐讯 K2P 纯 AP 启动配置与硬件看门狗注入成功: ${SETTING_SCRIPT}"
echo "=========================================================="

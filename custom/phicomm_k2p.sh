#!/usr/bin/env bash
# ==============================================================================
# 脚本：custom/phicomm_k2p.sh
# 作用：斐讯 K2P (MT7621 / ramips) 专用定制与环境配置
# ==============================================================================
set -euo pipefail

TARGET_DIR="${1:-lede}"
CUSTOM_LAN_IP="${CUSTOM_LAN_IP:-10.0.0.1}"
CUSTOM_NETMASK="${CUSTOM_NETMASK:-255.255.255.0}"
CUSTOM_WIFI_SSID="${CUSTOM_WIFI_SSID:-LEDE-WIFI}"
CUSTOM_WIFI_KEY="${CUSTOM_WIFI_KEY:-1234567890}"         # 默认密码 1234567890，留空为无密码
CUSTOM_WIFI_ENCRYPTION="${CUSTOM_WIFI_ENCRYPTION:-psk2}" # 默认 psk2 (WPA2-PSK) 加密
CUSTOM_WIFI_ENABLE="${CUSTOM_WIFI_ENABLE:-0}"           # 0=开启无线, 1=禁用
# 当前 LEDE master 使用 Linux 6.18 与新版 mt76/firmware；5 GHz 默认启用 802.11r FT。
CUSTOM_WIFI_11R="${CUSTOM_WIFI_11R:-1}"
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
echo "  [Phicomm K2P] 执行定制脚本与环境配置注入"
echo "=========================================================="
echo "源码目录:    ${TARGET_DIR}"
echo "默认管理 IP: ${CUSTOM_LAN_IP} (${CUSTOM_NETMASK})"
echo "默认 WiFi:   ${CUSTOM_WIFI_SSID} (5G 锁定 149 信道)"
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
# 2. 斐讯 K2P (MT7621) 专用构建层：
#    使用上游开源 mt7615e + firmware；wpad-basic-openssl 提供 WPA2 与 802.11k/v。
#    当前 LEDE master 的 K2P profile 已是 mt7615e；保留兼容旧上游 profile 的替换逻辑。
# ------------------------------------------------------------------------------
MT7621_MK="${TARGET_DIR}/target/linux/ramips/image/mt7621.mk"
if [ -f "${MT7621_MK}" ]; then
    echo "[*] [2/4] 配置 K2P 开源 mt7615e 驱动及 wpad-basic-openssl..."
    sed -i -E 's/DEVICE_PACKAGES := .*kmod-mt7615d_dbdc.*/DEVICE_PACKAGES := kmod-mt7615e kmod-mt7615-firmware -wpad-openssl -wpad-mesh-openssl wpad-basic-openssl -uboot-envtools/' "${MT7621_MK}"
fi

# ------------------------------------------------------------------------------
# 2a. 修复 mt76/MT7615E AP 侧 802.11r FT 的 PTK 下装竞态：
#     hostapd 会在 STA 关联前尝试下装 pairwise PTK，mac80211 返回 ENOENT，
#     形成 "nl80211: key addition failed"。使用已对当前 hostapd 源版本
#     (5ace39b0) 做过 git apply --check 的上游补丁，延迟至关联后重试。
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FT_PTK_PATCH="${SCRIPT_DIR}/../patches/896-ft-defer-ptk-installation.patch"
HOSTAPD_PATCH_DIR="${TARGET_DIR}/package/network/services/hostapd/patches"
if [ -f "${FT_PTK_PATCH}" ] && [ -d "${HOSTAPD_PATCH_DIR}" ]; then
    echo "[*] [2a/4] 注入 MT7615E 802.11r FT PTK 延迟下装修复..."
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
echo "[*] [3/4] 正在清理 CoreMark 定时跑分构建脚本..."
if [ -d "${TARGET_DIR}/feeds/packages/utils/coremark" ]; then
    find "${TARGET_DIR}/feeds/packages/utils/coremark" -type f -exec sed -i '/crontab/d' {} + 2>/dev/null || true
    find "${TARGET_DIR}/feeds/packages/utils/coremark" -type f -exec sed -i '/coremark\\.sh/d' {} + 2>/dev/null || true
fi

# ------------------------------------------------------------------------------
# 4. 注入开机自配置脚本 (files/etc/uci-defaults/99-custom-settings)
# ------------------------------------------------------------------------------
echo "[*] [4/4] 正在注入斐讯 K2P 开机自启动优化配置..."
OVERLAY_DIR="${TARGET_DIR}/files/etc/uci-defaults"
mkdir -p "${OVERLAY_DIR}"

SETTING_SCRIPT="${OVERLAY_DIR}/99-custom-settings"

cat << 'EOF' > "${SETTING_SCRIPT}"
#!/bin/sh
# OpenWrt First Boot Custom Initialization for Phicomm K2P
# Automatically executed on first system boot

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
else
	uci -q set network.wan.keepalive='5 5'
	uci commit network
fi

# 3. IPv6 协议栈调优：缩短前缀通告周期与放宽源路由过滤
uci -q batch <<-UCI_IPV6
	set network.wan.sourcefilter='0'
	set network.wan6.sourcefilter='0'
	set dhcp.lan.ra_mininterval='10'
	set dhcp.lan.ra_maxinterval='30'
UCI_IPV6
uci commit network
uci commit dhcp

# 4. 设置系统主机名与时区
uci -q batch <<-UCI_SYS
	set system.@system[0].hostname='${CUSTOM_HOSTNAME}'
	set system.@system[0].timezone='${CUSTOM_TIMEZONE}'
	set system.@system[0].zonename='${CUSTOM_ZONENAME}'
UCI_SYS
uci commit system

# 5. 默认开启并配置 WiFi（开源 mt7615e 驱动，5G 锁定 149 高频纯净信道，支持 802.11k/v/r 漫游）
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
			if [ "\${channel:-0}" -gt 14 ] 2>/dev/null; then
				uci set wireless.\${dev}.channel='1'
			fi
			if echo "\$htmode" | grep -q -E 'VHT|HE80|HE160'; then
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
			# 仅 5 GHz 开启 802.11k/v；兼容移动终端的邻居报告和 BSS Transition。
			uci set wireless.\${iface}.max_inactivity='300'
			uci set wireless.\${iface}.ieee80211k='1'
			uci set wireless.\${iface}.rrm_neighbor_report='1'
			uci set wireless.\${iface}.rrm_beacon_report='1'
			uci set wireless.\${iface}.bss_transition='1'
			uci set wireless.\${iface}.wnm_sleep_mode='0'

			# 新版 mt76/firmware 上的 802.11r；使用 over-the-air FT，避免 FT over DS 依赖。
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

# 6. Passwall2 分流策略调优：未分类与游戏流量全面国内直连，严格关闭本机代理
if [ -f /etc/config/passwall2 ]; then
	uci -q batch <<-UCI_PW
		set passwall2.rulenode.default_node='_direct'
		set passwall2.rulenode.ProxyGame='_direct'
		set passwall2.@global[0].localhost_proxy='0'
		delete passwall2.@global[0].tcp_no_redir_ports 2>/dev/null || true
	UCI_PW
	uci commit passwall2
fi

# 7. 对齐 SSH Banner 版本信息
if [ -f /etc/banner ]; then
	sed -i -E 's/OpenWrt[[:space:]]+[0-9.]+/LEDE R26.05.20/g' /etc/banner
fi

# 8. 系统日志持久化落盘
mkdir -p /etc/log
uci -q batch <<-UCI_LOG
	set system.@system[0].log_file='/etc/log/system.log'
	set system.@system[0].log_size='1024'
UCI_LOG
uci commit system

# 9. 系统网络内核参数调优 (扩容半连接队列与网络队列，激进回收 inode/dentry 缓存)
cat << 'SYSCTL_EOF' > /etc/sysctl.d/99-network-stability.conf
net.ipv4.tcp_max_syn_backlog=2048
net.core.netdev_max_backlog=2048
# 仅在内存极度吃紧时才使用 Swap
vm.swappiness=1
# 激进回收无用的 inode 与 dentry 文件系统缓存，防止 PageCache 占死内存
vm.vfs_cache_pressure=150
SYSCTL_EOF
sysctl -p /etc/sysctl.d/99-network-stability.conf 2>/dev/null || true

# 10. 彻底清理与阻断 CoreMark 定时跑分任务
sed -i '/coremark/d' /etc/crontabs/root 2>/dev/null || true
rm -f /etc/coremark.sh /etc/uci-defaults/xxx-coremark 2>/dev/null || true

exit 0
EOF

chmod +x "${SETTING_SCRIPT}"
echo "[✓] 斐讯 K2P 自定义启动配置注入成功: ${SETTING_SCRIPT}"
echo "=========================================================="

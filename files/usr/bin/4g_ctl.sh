#!/bin/sh
# 4G 控制脚本 —— 供 LuCI 调用，统一输出 JSON
#
#   status                     快速状态（轮询用）
#   info                       全量信息
#   detect                     重新识别运营商并配 APN
#   redial                     重拨 4G
#   reset                      复位模块（AT+CFUN=1,1）后重拨
#   set-apn <apn>              设置 APN 并重拨
#   set-metric <4g> <wan>      设置出口优先级（数值小的优先）
#   set-imei <15位>            写 IMEI（多指令尝试，回显模块原始响应）
#   led <on|off|auto>          LED 控制
#   selfheal <on|off>          开机自愈开关

TAG="4g_ctl"
AT=""
DEV="/dev/cdc-wdm0"
IFACE="4G"
SMSPORT=$(uci -q get sms_tool_js.@sms_tool_js[0].readport)
[ -n "$SMSPORT" ] || SMSPORT="/dev/ttyUSB2"
SMSSTORE=$(uci -q get sms_tool_js.@sms_tool_js[0].storage)
[ -n "$SMSSTORE" ] || SMSSTORE="SM"

log() { logger -t "$TAG" "$*"; }

# ---------- 流量持久化（分层存储，保护 flash）----------
# 【关键】status 是 5 秒轮询，绝不能每次都写 flash：
#   /tmp/c2000_traffic.state  —— tmpfs，内存态，每次轮询写，零 flash 磨损
#   /etc/c2000_traffic.log    —— flash，只在【跨天】时 append 一行，一天一次
#   月数据由天数据实时聚合，不额外落盘
# 数据文件每行: "YYYY-MM-DD rx_bytes tx_bytes"（当天增量）
# state 行格式: date base_rx base_tx last_rx last_tx accum_rx accum_tx
#   accum = 当天因重拨导致的计数器回绕已累计部分，只在 /tmp 里滚动
TRAFFIC_LOG="/etc/c2000_traffic.log"
TRAFFIC_STATE="/tmp/c2000_traffic.state"
TRAFFIC_KEEP=180

traffic_trim() {
	lines=$(wc -l < "$TRAFFIC_LOG" 2>/dev/null)
	[ -n "$lines" ] || return 0
	if [ "$lines" -gt "$TRAFFIC_KEEP" ]; then
		sed -i "1,$((lines - TRAFFIC_KEEP))d" "$TRAFFIC_LOG"
	fi
}

traffic_tick() {
	rx=$(cat /sys/class/net/wwan0/statistics/rx_bytes 2>/dev/null)
	tx=$(cat /sys/class/net/wwan0/statistics/tx_bytes 2>/dev/null)
	[ -n "$rx" ] && [ -n "$tx" ] || return 0
	today=$(date +%Y-%m-%d)

	if [ -f "$TRAFFIC_STATE" ]; then
		sdate=$(awk '{print $1}' "$TRAFFIC_STATE")
		brx=$(awk '{print $2}' "$TRAFFIC_STATE"); btx=$(awk '{print $3}' "$TRAFFIC_STATE")
		lrx=$(awk '{print $4}' "$TRAFFIC_STATE"); ltx=$(awk '{print $5}' "$TRAFFIC_STATE")
		arx=$(awk '{print $6}' "$TRAFFIC_STATE"); atx=$(awk '{print $7}' "$TRAFFIC_STATE")
		[ -n "$arx" ] || arx=0; [ -n "$atx" ] || atx=0
	else
		sdate=""
	fi

	if [ "$sdate" = "$today" ] && [ -n "$brx" ]; then
		if [ "$rx" -lt "$lrx" ] 2>/dev/null; then
			# 计数器回绕（重拨/模块复位）：把已累计部分并进 accum，仅写 /tmp
			arx=$((arx + lrx - brx)); atx=$((atx + ltx - btx))
			brx=$rx; btx=$tx
		fi
		# 同日只更新内存态，不碰 flash
		printf '%s %s %s %s %s %s %s\n' "$today" "$brx" "$btx" "$rx" "$tx" "$arx" "$atx" > "$TRAFFIC_STATE"
		return 0
	fi

	# 跨天或首次：把昨天（state 里那天）的总量 append 到 flash，一天一次
	if [ -n "$sdate" ] && [ -n "$brx" ] && [ -n "$lrx" ]; then
		d_rx=$((arx + lrx - brx)); d_tx=$((atx + ltx - btx))
		[ "$d_rx" -lt 0 ] 2>/dev/null && d_rx=0
		[ "$d_tx" -lt 0 ] 2>/dev/null && d_tx=0
		# 【用户要求】没 SIM 卡 / 没流量时不落盘：昨天总量为 0 就跳过写 flash，
		# 只滚动 /tmp 基线。没卡必然没流量，用流量判断即可，无需额外查 SIM 状态。
		if [ "$d_rx" -gt 0 ] || [ "$d_tx" -gt 0 ]; then
			# 防重复：cron 与前端可能同时跨天触发，同一天只 append 一次
			last=$(tail -n 1 "$TRAFFIC_LOG" 2>/dev/null | awk '{print $1}')
			if [ "$last" != "$sdate" ]; then
				printf '%s %s %s\n' "$sdate" "$d_rx" "$d_tx" >> "$TRAFFIC_LOG"
				traffic_trim
			fi
		fi
	fi
	# 今天从当前计数器重新起基线
	printf '%s %s %s %s %s 0 0\n' "$today" "$rx" "$tx" "$rx" "$tx" > "$TRAFFIC_STATE"
}

# 输出 JSON: {"days":[[date,rx,tx],...],"months":[[YYYYMM,rx,tx],...],"today_rx":n,"today_tx":n}
do_traffic() {
	traffic_tick
	# 【用户要求】没流量时 /etc 日志文件根本不该存在，查询也绝不 touch 它。
	# 文件不存在就直接给空数组，一次 flash 写入都不产生；存在时才聚合。
	if [ -f "$TRAFFIC_LOG" ]; then
		d_json=$(awk 'BEGIN{printf "["} {if(NR>1)printf ",";printf "[\"%s\",%s,%s]",$1,$2,$3} END{printf "]"}' "$TRAFFIC_LOG" 2>/dev/null)
		m_json=$(awk 'BEGIN{printf "["} {m=substr($1,1,7);a[m,1]+=$2;a[m,2]+=$3;if(!(m in seen)){seen[m]=1;order[++n]=m}} END{for(i=1;i<=n;i++){if(i>1)printf ",";printf "[\"%s\",%s,%s]",order[i],a[order[i],1],a[order[i],2]}printf "]"}' "$TRAFFIC_LOG" 2>/dev/null)
	else
		d_json=''; m_json=''
	fi
	[ -n "$d_json" ] || d_json='[]'
	[ -n "$m_json" ] || m_json='[]'
	t_rx=0; t_tx=0
	if [ -f "$TRAFFIC_STATE" ]; then
		brx=$(awk '{print $2}' "$TRAFFIC_STATE"); btx=$(awk '{print $3}' "$TRAFFIC_STATE")
		lrx=$(awk '{print $4}' "$TRAFFIC_STATE"); ltx=$(awk '{print $5}' "$TRAFFIC_STATE")
		arx=$(awk '{print $6}' "$TRAFFIC_STATE"); atx=$(awk '{print $7}' "$TRAFFIC_STATE")
		[ -n "$arx" ] || arx=0; [ -n "$atx" ] || atx=0
		[ -n "$lrx" ] && [ -n "$brx" ] && { t_rx=$((arx + lrx - brx)); t_tx=$((atx + ltx - btx)); }
		[ "$t_rx" -lt 0 ] 2>/dev/null && t_rx=0
		[ "$t_tx" -lt 0 ] 2>/dev/null && t_tx=0
	fi
	printf '{"days":%s,"months":%s,"today_rx":%s,"today_tx":%s}\n' "$d_json" "$m_json" "$t_rx" "$t_tx"
}

# ---------- JSON ----------
jstr() { printf '"%s"' "$(printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g')"; }
jnum() { if [ -n "$1" ]; then printf '%s' "$1"; else printf 'null'; fi; }

OUT=""
add() {
	if [ -z "$OUT" ]; then OUT="\"$1\":$2"; else OUT="$OUT,\"$1\":$2"; fi
}
emit() { printf '{%s}\n' "$OUT"; OUT=""; }

q() { uqmi -t 4000 -d "$DEV" "$@" 2>/dev/null; }

# ---------- AT ----------
find_at() {
	for p in 1 2 0 3; do
		d="/dev/ttyUSB$p"
		[ -c "$d" ] || continue
		if chat -t 4 "" "AT" "OK" "" < "$d" > "$d" 2>/dev/null; then
			AT="$d"; return 0
		fi
	done
	return 1
}

at_query() {
	[ -n "$AT" ] || find_at || return 1
	tmp="/tmp/atq.$$"
	exec 3<>"$AT"
	( dd bs=1 count=4000 <&3 >/dev/null 2>&1 ) & P=$!
	sleep 1; kill $P 2>/dev/null
	printf '%s\r' "$1" >&3
	sleep 1
	( dd bs=1 count=600 <&3 > "$tmp" 2>/dev/null ) & P2=$!
	sleep 2; kill $P2 2>/dev/null
	exec 3<&-
	tr -d '\r' < "$tmp" 2>/dev/null | tr '\n' ' ' | sed 's/  */ /g'
	rm -f "$tmp"
}

# ---------- 采集 ----------
grab_common() {
	sig=$(q --get-signal-info | tr -d '\n\t ')
	C_RSSI=$(printf '%s' "$sig" | sed -n 's/.*"rssi":\(-\{0,1\}[0-9]\+\).*/\1/p')
	C_RSRP=$(printf '%s' "$sig" | sed -n 's/.*"rsrp":\(-\{0,1\}[0-9]\+\).*/\1/p')
	C_RSRQ=$(printf '%s' "$sig" | sed -n 's/.*"rsrq":\(-\{0,1\}[0-9.]\+\).*/\1/p')
	C_SNR=$(printf '%s' "$sig" | sed -n 's/.*"snr":\(-\{0,1\}[0-9.]\+\).*/\1/p')
	# uqmi 有时返回 17.400000000000002 这类浮点尾数，统一保留 1 位小数
	[ -n "$C_SNR" ] && C_SNR=$(awk -v v="$C_SNR" 'BEGIN { printf "%.1f", v }')
	C_NET=$(printf '%s' "$sig" | sed -n 's/.*"type":"\([^"]*\)".*/\1/p')

	C_DATA=$(q --get-data-status | tr -d '"')
	C_IP=$(ip -4 addr show wwan0 2>/dev/null | sed -n 's/.*inet \([0-9.]*\/[0-9]*\).*/\1/p')
	# IPv6：wwan0 上的全球单播地址（/128，运营商分配），排除 link-local
	C_IP6=$(ip -6 addr show wwan0 scope global 2>/dev/null | sed -n 's/.*inet6 \([0-9a-fA-F:]*\/[0-9]*\).*/\1/p' | grep -v '^fe80' | head -1)
	C_GW6=$(ip -6 route 2>/dev/null | sed -n 's/^default .* via \([0-9a-fA-F:]*\) dev wwan0.*/\1/p' | head -1)
	C_DNS6=$(awk '/^nameserver/{if($2 ~ /:/){print $2; exit}}' /etc/resolv.conf 2>/dev/null)
	C_LAN6=$(ip -6 addr show br-lan scope global 2>/dev/null | sed -n 's/.*inet6 \(2[0-9a-fA-F:]*\/[0-9]*\).*/\1/p' | head -1)
	C_UP=$(ifstatus "$IFACE" 2>/dev/null | grep -c '"up": true')
	C_APN=$(uci -q get network.4G.apn)
	C_PDP=$(uci -q get network.4G.pdptype)
	[ -n "$C_PDP" ] || C_PDP="ipv4v6"
	C_M4G=$(uci -q get network.4G.metric); [ -n "$C_M4G" ] || C_M4G=0
	C_MWAN=$(uci -q get network.wan.metric); [ -n "$C_MWAN" ] || C_MWAN=0
	C_WANIP=$(ip -4 addr show eth0.1 2>/dev/null | sed -n 's/.*inet \([0-9.]*\/[0-9]*\).*/\1/p')
	C_WANUP=$(ifstatus wan 2>/dev/null | grep -c '"up": true')
	C_DEF=$(ip route 2>/dev/null | sed -n 's/^default .*dev \([A-Za-z0-9._]*\).*/\1/p' | head -1)
	C_CARRIER=$(cat /tmp/4g_carrier 2>/dev/null)
	C_IMSI=$(cat /tmp/4g_imsi 2>/dev/null)
	C_UPMS=$(ifstatus "$IFACE" 2>/dev/null | sed -n 's/.*"uptime": \([0-9]*\).*/\1/p' | head -1)
	C_RX=$(cat /sys/class/net/wwan0/statistics/rx_bytes 2>/dev/null)
	C_TX=$(cat /sys/class/net/wwan0/statistics/tx_bytes 2>/dev/null)
	if /etc/init.d/4g_selfheal enabled 2>/dev/null; then C_SH=1; else C_SH=0; fi
	C_LED=$(cat /sys/class/leds/blue:usb/brightness 2>/dev/null)
}

put_common() {
	add carrier "$(jstr "$C_CARRIER")"
	add imsi "$(jstr "$C_IMSI")"
	add nettype "$(jstr "$C_NET")"
	add rssi "$(jnum "$C_RSSI")"
	add rsrp "$(jnum "$C_RSRP")"
	add rsrq "$(jnum "$C_RSRQ")"
	add snr "$(jnum "$C_SNR")"
	add data "$(jstr "$C_DATA")"
	add ip "$(jstr "$C_IP")"
	add ip6 "$(jstr "$C_IP6")"
	add gw6 "$(jstr "$C_GW6")"
	add dns6 "$(jstr "$C_DNS6")"
	add lan6 "$(jstr "$C_LAN6")"
	add apn "$(jstr "$C_APN")"
	add pdptype "$(jstr "$C_PDP")"
	add up "$C_UP"
	add uptime "$(jnum "$C_UPMS")"
	add metric4g "$(jnum "$C_M4G")"
	add metricwan "$(jnum "$C_MWAN")"
	add wanip "$(jstr "$C_WANIP")"
	add wanup "$C_WANUP"
	add defdev "$(jstr "$C_DEF")"
	add rx "$(jnum "$C_RX")"
	add tx "$(jnum "$C_TX")"
	add selfheal "$C_SH"
	add led "$(jnum "$C_LED")"
}

# ---------- 动作 ----------
do_status() {
	grab_common
	put_common
	emit
}

do_info() {
	grab_common
	put_common

	add imei "$(jstr "$(q --get-imei | tr -d '"')")"
	add msisdn "$(jstr "$(q --get-msisdn | tr -d '"')")"
	add model "$(jstr "$(at_query 'AT+CGMM' | sed -n 's/.*+CGMM: *\([^ ]*\).*/\1/p')")"
	add firmware "$(jstr "$(at_query 'AT+CGMR' | sed -n 's/.*+CGMR: *\([^ ]*\).*/\1/p')")"
	add atport "$(jstr "$AT")"

	sim=$(q --uim-get-sim-state | tr -d '\n\t ')
	add simstate "$(jstr "$(printf '%s' "$sim" | sed -n 's/.*"card_application_state":"\([^"]*\)".*/\1/p')")"
	add pinstatus "$(jstr "$(printf '%s' "$sim" | sed -n 's/.*"pin1_status":"\([^"]*\)".*/\1/p')")"

	srv=$(q --get-serving-system | tr -d '\n\t ')
	add registration "$(jstr "$(printf '%s' "$srv" | sed -n 's/.*"registration":"\([^"]*\)".*/\1/p')")"
	add roaming "$(jstr "$(printf '%s' "$srv" | sed -n 's/.*"roaming":\([a-z]*\).*/\1/p')")"
	add plmn "$(jstr "$(printf '%s' "$srv" | sed -n 's/.*"plmn_description":"\([^"]*\)".*/\1/p')")"
	add mcc "$(jnum "$(printf '%s' "$srv" | sed -n 's/.*"plmn_mcc":\([0-9]*\).*/\1/p')")"
	add mnc "$(jnum "$(printf '%s' "$srv" | sed -n 's/.*"plmn_mnc":\([0-9]*\).*/\1/p')")"

	cl=$(q --get-cell-location-info | tr -d '\n\t ')
	add band "$(jnum "$(printf '%s' "$cl" | sed -n 's/.*"band":\([0-9]*\).*/\1/p')")"
	add freq "$(jnum "$(printf '%s' "$cl" | sed -n 's/.*"frequency":\([0-9]*\).*/\1/p')")"
	add channel "$(jnum "$(printf '%s' "$cl" | sed -n 's/.*"channel":\([0-9]*\).*/\1/p')")"
	add duplex "$(jstr "$(printf '%s' "$cl" | sed -n 's/.*"duplex":"\([^"]*\)".*/\1/p')")"
	add tac "$(jnum "$(printf '%s' "$cl" | sed -n 's/.*"tracking_area_code":\([0-9]*\).*/\1/p')")"
	add cellid "$(jnum "$(printf '%s' "$cl" | sed -n 's/.*"cell_id":\([0-9]*\).*/\1/p')")"
	add enodeb "$(jnum "$(printf '%s' "$cl" | sed -n 's/.*"enodeb_id":\([0-9]*\).*/\1/p')")"
	add pci "$(jnum "$(printf '%s' "$cl" | sed -n 's/.*"physical_cell_id":\([0-9]*\).*/\1/p')")"

	cs=$(q --get-current-settings | tr -d '\n\t ')
	add gw "$(jstr "$(printf '%s' "$cs" | sed -n 's/.*"gateway":"\([^"]*\)".*/\1/p')")"
	add dns1 "$(jstr "$(printf '%s' "$cs" | sed -n 's/.*"dns1":"\([^"]*\)".*/\1/p')")"
	add dns2 "$(jstr "$(printf '%s' "$cs" | sed -n 's/.*"dns2":"\([^"]*\)".*/\1/p')")"
	add netmask "$(jstr "$(printf '%s' "$cs" | sed -n 's/.*"subnet":"\([^"]*\)".*/\1/p')")"
	add mtu "$(jnum "$(printf '%s' "$cs" | sed -n 's/.*"mtu":\([0-9]*\).*/\1/p')")"

	emit
}

do_redial() {
	ifdown "$IFACE" 2>/dev/null; sleep 2; ifup "$IFACE" 2>/dev/null; sleep 6
	log "redial done"; do_status
}

do_reset() {
	find_at || { printf '{"error":"找不到 AT 口"}\n'; return 1; }
	log "AT+CFUN=1,1 via $AT"
	at_query "AT+CFUN=1,1" >/dev/null 2>&1
	sleep 30
	ifstatus "$IFACE" 2>/dev/null | grep -q '"up": true' || ifup "$IFACE" 2>/dev/null
	sleep 6
	log "module reset done"; do_status
}

do_set_apn() {
	new="$1"
	[ -n "$new" ] || { printf '{"error":"APN 不能为空"}\n'; return 1; }
	cur=$(uci -q get network.4G.apn)
	uci set network.4G.apn="$new"; uci set network.4G.auth='none'; uci commit network
	log "apn $cur -> $new"
	if [ "$cur" != "$new" ]; then
		ifdown "$IFACE" 2>/dev/null; sleep 2; ifup "$IFACE" 2>/dev/null; sleep 6
	fi
	do_status
}

do_set_metric() {
	case "$1" in ''|*[!0-9]*) printf '{"error":"4G metric 必须是数字"}\n'; return 1;; esac
	case "$2" in ''|*[!0-9]*) printf '{"error":"WAN metric 必须是数字"}\n'; return 1;; esac
	uci set network.4G.metric="$1"; uci set network.wan.metric="$2"; uci commit network
	log "metric 4G=$1 WAN=$2"
	ifup wan 2>/dev/null; sleep 5
	do_status
}

do_set_imei() {
	new="$1"
	case "$new" in
		[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) ;;
		*) printf '{"error":"IMEI 必须是 15 位数字"}\n'; return 1 ;;
	esac
	find_at || { printf '{"error":"找不到 AT 口"}\n'; return 1; }

	old=$(q --get-imei | tr -d '"')
	log "set-imei $old -> $new"

	resp=""
	ok=0
	# 美格模块用 AT+LCTSN（option 0=读 1=写，type 5=SN 7=IMEI 9=MEID）
	# 其余写法作为兜底，第一个返回 OK 的即采用
	for cmd in "AT+LCTSN=1,7,\"$new\"" "AT+EGMR=1,7,\"$new\"" "AT+IMEICFG=1,7,\"$new\""; do
		r=$(at_query "$cmd")
		resp="$resp[$cmd] $r | "
		case "$r" in
			*OK*) ok=1; break ;;
		esac
	done

	if [ "$ok" = "1" ]; then
		log "imei write accepted, rebooting module"
		at_query "AT+CFUN=1,1" >/dev/null 2>&1
		sleep 30
		ifstatus "$IFACE" 2>/dev/null | grep -q '"up": true' || ifup "$IFACE" 2>/dev/null
		sleep 5
		now=$(q --get-imei | tr -d '"')
		printf '{"ok":1,"old":%s,"now":%s,"resp":%s}\n' "$(jstr "$old")" "$(jstr "$now")" "$(jstr "$resp")"
	else
		printf '{"ok":0,"old":%s,"now":%s,"resp":%s,"error":"模块固件拒绝写入指令"}\n' "$(jstr "$old")" "$(jstr "$old")" "$(jstr "$resp")"
	fi
}

do_led() {
	case "$1" in
		on)   echo none > /sys/class/leds/blue:usb/trigger 2>/dev/null; echo 1 > /sys/class/leds/blue:usb/brightness 2>/dev/null ;;
		off)  echo none > /sys/class/leds/blue:usb/trigger 2>/dev/null; echo 0 > /sys/class/leds/blue:usb/brightness 2>/dev/null ;;
		auto) /etc/init.d/led reload >/dev/null 2>&1 ;;
		*)    printf '{"error":"led 参数必须是 on|off|auto"}\n'; return 1 ;;
	esac
	sleep 1; do_status
}

do_selfheal() {
	case "$1" in
		on)  /etc/init.d/4g_selfheal enable >/dev/null 2>&1 ;;
		off) /etc/init.d/4g_selfheal disable >/dev/null 2>&1 ;;
		*)   printf '{"error":"selfheal 参数必须是 on|off"}\n'; return 1 ;;
	esac
	log "selfheal $1"; do_status
}

# ---------- 运营商预设 ----------
do_carrier_set() {
	case "$1" in
		auto)
			/usr/bin/4g_apn_auto.sh >/dev/null 2>&1
			log "carrier auto-detect"
			do_status; return 0 ;;
		cmcc)    apn=cmnet; nm="中国移动" ;;
		unicom)  apn=3gnet; nm="中国联通" ;;
		telecom) apn=ctnet; nm="中国电信" ;;
		cbn)     apn=cbnet; nm="中国广电" ;;
		*) printf '{"error":"未知运营商"}\n'; return 1 ;;
	esac
	echo "$nm" > /tmp/4g_carrier
	uci set network.4G.apn="$apn"
	uci set network.4G.auth='none'
	# PDP 类型保持默认（ipv4v6 双栈）：配合 dhcp=0，实测 ipv4v6 拨号稳定，
	# 切换运营商不再强制回退 ipv4。若用户手动改成 ipv4 则尊重其设置，不覆盖。
	uci commit network
	log "carrier preset $nm apn=$apn"
	ifdown "$IFACE" 2>/dev/null; sleep 2; ifup "$IFACE" 2>/dev/null; sleep 6
	do_status
}

# ---------- 锁频点 / 锁小区 ----------
do_celllock() {
	find_at || { printf '{"error":"找不到 AT 口"}\n'; return 1; }
	a="$1"; b="$2"

	if [ "$a" = "0" ] || [ -z "$a" ]; then
		log "unlock cell/earfcn"
		at_query "AT+CFUN=0" >/dev/null 2>&1
		sleep 3
		at_query "AT+EARFCNLOCK=0" >/dev/null 2>&1
		at_query "AT+PCILOCK=0" >/dev/null 2>&1
		at_query "AT+CFUN=1,1" >/dev/null 2>&1
		sleep 32
		ifstatus "$IFACE" 2>/dev/null | grep -q '"up": true' || ifup "$IFACE" 2>/dev/null
		sleep 5
		log "unlock done"
		do_status; return 0
	fi

	case "$a" in ''|*[!0-9]*) printf '{"error":"频点必须是数字"}\n'; return 1;; esac
	log "lock earfcn=$a pci=${b:-none}"
	at_query "AT+CFUN=0" >/dev/null 2>&1
	sleep 3
	if [ -n "$b" ] && [ "$b" != "0" ]; then
		case "$b" in *[!0-9]*) printf '{"error":"PCI 必须是数字"}\n'; return 1;; esac
		at_query "AT+PCILOCK=$a,$b" >/dev/null 2>&1
	else
		at_query "AT+EARFCNLOCK=$a,$a" >/dev/null 2>&1
	fi
	at_query "AT+CFUN=1,1" >/dev/null 2>&1
	sleep 32
	ifstatus "$IFACE" 2>/dev/null | grep -q '"up": true' || ifup "$IFACE" 2>/dev/null
	sleep 5
	log "lock applied"
	do_status
}

# ---------- 短信 ----------
sms_status() {
	st=$(sms_tool -d "$SMSPORT" -s "$SMSSTORE" status 2>/dev/null)
	S_USED=$(printf '%s' "$st" | sed -n 's/.*used: *\([0-9]*\).*/\1/p')
	S_TOTAL=$(printf '%s' "$st" | sed -n 's/.*total: *\([0-9]*\).*/\1/p')
}

do_sms_list() {
	raw=$(sms_tool -d "$SMSPORT" -s "$SMSSTORE" -j recv 2>/dev/null)
	[ -n "$raw" ] || raw='{"msg":[]}'
	arr=$(printf '%s' "$raw" | sed -n 's/^{"msg":\(.*\)}$/\1/p')
	[ -n "$arr" ] || arr='[]'
	sms_status
	add used "$(jnum "$S_USED")"
	add total "$(jnum "$S_TOTAL")"
	add port "$(jstr "$SMSPORT")"
	add storage "$(jstr "$SMSSTORE")"
	add msg "$arr"
	emit
}

# 用原始 AT+CMGS 发短信。
# 注意：本机实测 sms_tool send 会把 SLM750 状态机打死（发一次之后所有 AT 口失联），
# 因此发送走串口直写；接收仍用 sms_tool recv（未发现有此问题）。
sms_send_raw() {
	num="$1"; txt="$2"
	find_at || return 1
	exec 3<>"$AT" || return 1
	tmp="/tmp/at_send.$$"
	# 排空积压的 URC（+SIGNALIND / ^DATADISCONN 等）
	( dd bs=1 count=4000 <&3 >/dev/null 2>&1 ) & P=$!
	sleep 1; kill $P 2>/dev/null

	printf 'AT+CMGF=1\r' >&3
	sleep 1
	( dd bs=1 count=300 <&3 >"$tmp" 2>/dev/null ) & P=$!
	sleep 1; kill $P 2>/dev/null

	printf 'AT+CSCS="IRA"\r' >&3
	sleep 1
	( dd bs=1 count=300 <&3 >"$tmp" 2>/dev/null ) & P=$!
	sleep 1; kill $P 2>/dev/null

	printf 'AT+CMGS="%s"\r' "$num" >&3
	sleep 2
	( dd bs=1 count=300 <&3 >"$tmp" 2>/dev/null ) & P=$!
	sleep 2; kill $P 2>/dev/null
	prompt=$(tr -d '\r\n ' <"$tmp" 2>/dev/null)
	case "$prompt" in *">"*) ;; *) exec 3<&-; rm -f "$tmp"; return 1 ;; esac

	# \032 = Ctrl-Z，表示短信内容结束并发送
	printf '%s\032' "$txt" >&3
	sleep 8
	: >"$tmp"
	( dd bs=1 count=600 <&3 >"$tmp" 2>/dev/null ) & P=$!
	sleep 3; kill $P 2>/dev/null
	resp=$(tr -d '\r' <"$tmp" 2>/dev/null)
	exec 3<&-
	rm -f "$tmp"
	case "$resp" in *OK*) return 0 ;; *) return 1 ;; esac
}

do_sms_send() {
	num="$1"; txt="$2"
	[ -n "$num" ] || { printf '{"error":"号码不能为空"}\n'; return 1; }
	[ -n "$txt" ] || { printf '{"error":"内容不能为空"}\n'; return 1; }
	if printf '%s' "$txt" | grep -q '[^ -~]'; then
		printf '{"error":"原始 AT 发送暂仅支持 ASCII 内容"}\n'; return 1
	fi
	if sms_send_raw "$num" "$txt"; then
		log "sms send raw OK to $num"
		printf '{"ok":1,"out":"AT+CMGS 发送成功"}\n'
	else
		log "sms send raw FAIL to $num"
		printf '{"ok":0,"error":"模块无响应或发送失败（原始 AT）"}\n'
	fi
}

do_sms_del() {
	idx="$1"
	[ -n "$idx" ] || { printf '{"error":"缺少索引"}\n'; return 1; }
	sms_tool -d "$SMSPORT" delete "$idx" >/dev/null 2>&1
	log "sms delete $idx"
	do_sms_list
}

# ---------- 短信转发 ----------
SMSFWD=/usr/bin/sms_fwd.sh
FWCFG=sms_fwd

do_fw_status() {
	if [ -x "$SMSFWD" ]; then
		out=$("$SMSFWD" status 2>/dev/null)
	else
		out=""
	fi
	[ -n "$out" ] || out='{"enabled":0,"channels":[],"chan_count":0,"seen":0,"daemon":0,"autostart":0,"log":""}'
	printf '%s\n' "$out"
}

do_fw_toggle() {
	case "$1" in
		on|1)
			uci -q set "$FWCFG.main.enabled=1"
			uci -q commit "$FWCFG"
			/etc/init.d/sms_fwd enable 2>/dev/null
			/etc/init.d/sms_fwd restart 2>/dev/null
			log "sms forward enabled"
			;;
		off|0)
			uci -q set "$FWCFG.main.enabled=0"
			uci -q commit "$FWCFG"
			/etc/init.d/sms_fwd stop 2>/dev/null
			log "sms forward disabled"
			;;
		*)
			printf '{"error":"参数需为 on/off"}\n'; return 1
			;;
	esac
	do_fw_status
}

do_fw_set() {	# <opt> <val>
	case "$1" in
		interval|keyword|senders|forward_existing|title_prefix) ;;
		*) printf '{"error":"不支持的配置项"}\n'; return 1 ;;
	esac
	uci -q set "$FWCFG.main.$1=$2"
	uci -q commit "$FWCFG"
	/etc/init.d/sms_fwd restart 2>/dev/null
	do_fw_status
}

do_fw_chan_add() {	# <type>
	case "$1" in
		bark|wecom|dingtalk|feishu|pushplus|telegram|serverchan|geturl|webhook) ;;
		*) printf '{"error":"不支持的通道类型"}\n'; return 1 ;;
	esac
	uci -q add "$FWCFG" channel >/dev/null 2>&1
	n=$(uci -q get "$FWCFG.@channel[-1].type" 2>/dev/null)
	uci -q set "$FWCFG.@channel[-1].type=$1"
	uci -q set "$FWCFG.@channel[-1].enabled=0"
	uci -q set "$FWCFG.@channel[-1].name=$1"
	uci -q commit "$FWCFG"
	log "sms fwd channel add type=$1"
	do_fw_status
}

do_fw_chan_set() {	# <idx> <opt> <val>
	idx="$1"; opt="$2"; val="$3"
	[ -n "$idx" ] || { printf '{"error":"缺少通道序号"}\n'; return 1; }
	case "$opt" in
		type|enabled|name|url|token|chat_id|device_key|group|sound) ;;
		*) printf '{"error":"不支持的通道字段"}\n'; return 1 ;;
	esac
	uci -q get "$FWCFG.@channel[$idx].type" >/dev/null 2>&1 || {
		printf '{"error":"通道不存在"}\n'; return 1
	}
	uci -q set "$FWCFG.@channel[$idx].$opt=$val"
	uci -q commit "$FWCFG"
	/etc/init.d/sms_fwd restart 2>/dev/null
	do_fw_status
}

do_fw_chan_del() {	# <idx>
	idx="$1"
	[ -n "$idx" ] || { printf '{"error":"缺少通道序号"}\n'; return 1; }
	uci -q delete "$FWCFG.@channel[$idx]" 2>/dev/null
	uci -q commit "$FWCFG"
	/etc/init.d/sms_fwd restart 2>/dev/null
	log "sms fwd channel del idx=$idx"
	do_fw_status
}

do_fw_test() {	# <idx|all>
	if [ -x "$SMSFWD" ]; then
		"$SMSFWD" test "${1:-all}" 2>/dev/null
	else
		printf '{"error":"转发脚本未安装"}\n'
	fi
}

do_fw_log() {
	n="${1:-30}"
	case "$n" in *[!0-9]*) n=30 ;; esac
	tail -n "$n" /var/log/sms_fwd.log 2>/dev/null
}

do_fw_once() {
	[ -x "$SMSFWD" ] && "$SMSFWD" once 2>/dev/null
	do_fw_status
}

case "$1" in
	status)     do_status ;;
	info)       do_info ;;
	detect)     /usr/bin/4g_apn_auto.sh >/dev/null 2>&1; do_info ;;
	redial)     do_redial ;;
	reset)      do_reset ;;
	set-apn)    do_set_apn "$2" ;;
	set-metric) do_set_metric "$2" "$3" ;;
	set-imei)   do_set_imei "$2" ;;
	led)        do_led "$2" ;;
	selfheal)   do_selfheal "$2" ;;
	traffic)    do_traffic ;;
	traffic-tick) traffic_tick ;;   # cron 静默调用，只滚动内存态/跨天落盘，不输出 JSON
	carrier-set) do_carrier_set "$2" ;;
	celllock)   do_celllock "$2" "$3" ;;
	sms-list)   do_sms_list ;;
	sms-send)   do_sms_send "$2" "$3" ;;
	sms-del)    do_sms_del "$2" ;;
	fw-status)  do_fw_status ;;
	fw-toggle)  do_fw_toggle "$2" ;;
	fw-set)     do_fw_set "$2" "$3" ;;
	fw-chan-add) do_fw_chan_add "$2" ;;
	fw-chan-set) do_fw_chan_set "$2" "$3" "$4" ;;
	fw-chan-del) do_fw_chan_del "$2" ;;
	fw-test)    do_fw_test "$2" ;;
	fw-log)     do_fw_log "$2" ;;
	fw-once)    do_fw_once ;;
	*)          printf '{"error":"unknown command"}\n'; exit 1 ;;
esac

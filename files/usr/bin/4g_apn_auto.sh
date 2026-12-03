#!/bin/sh
# 4G 运营商自适应 APN —— 识别插入的 SIM 卡类型，自动配置对应 APN
#
# 支持：中国移动 / 中国联通 / 中国电信 / 中国广电
# 判据：优先读 IMSI（AT+CIMI）的 MCC+MNC，读不到再回退到已注册网络名（AT+COPS?）
#
# IMSI 前 5 位 = MCC(460) + MNC：
#   移动 46000/46002/46004/46007/46008/46020  -> cmnet
#   联通 46001/46006/46009                    -> 3gnet
#   电信 46003/46005/46011/46012              -> ctnet
#   广电 46015                                -> cbnet

AT=""
TAG="4g_apn_auto"
TMP="/tmp/at_resp.$$"

log() { logger -t "$TAG" "$*"; }

cleanup() { rm -f "$TMP"; }
trap cleanup EXIT INT TERM

# 找出能应答 AT 的串口（本机实测为 ttyUSB1）
find_at() {
	i=0
	while [ $i -lt 20 ]; do
		for p in 1 2 0 3; do
			d="/dev/ttyUSB$p"
			[ -c "$d" ] || continue
			if chat -t 4 "" "AT" "OK" "" < "$d" > "$d" 2>/dev/null; then
				AT="$d"
				return 0
			fi
		done
		sleep 2
		i=$((i + 1))
	done
	return 1
}

# 向模块发一条 AT 命令，把原始响应打到 stdout
at_query() {
	[ -n "$AT" ] || return 1
	: > "$TMP"
	exec 3<>"$AT"
	# 先排空积压的 URC（^DATACONNECT / +SIGNALIND 之类），否则会冲掉响应
	( dd bs=1 count=4000 <&3 >/dev/null 2>&1 ) & P=$!
	sleep 1
	kill $P 2>/dev/null
	printf '%s\r' "$1" >&3
	sleep 1
	( dd bs=1 count=400 <&3 > "$TMP" 2>/dev/null ) & P2=$!
	sleep 2
	kill $P2 2>/dev/null
	exec 3<&-
	tr -d '\r' < "$TMP" 2>/dev/null
}

get_imsi() {
	at_query "AT+CIMI" | grep -oE '^[0-9]{15}$' | head -1
}

get_cops() {
	at_query "AT+COPS?" | grep -oE '\+COPS: [0-9]+,[0-9]+,"[^"]*"' | head -1
}

apply_apn() {
	apn="$1"
	carrier="$2"
	cur=$(uci -q get network.4G.apn)

	# 记录识别结果，便于排查
	echo "$carrier" > /tmp/4g_carrier

	if [ "$cur" = "$apn" ]; then
		log "carrier=$carrier apn=$apn (already set, no change)"
		return 0
	fi

	log "carrier=$carrier switch apn: $cur -> $apn"
	uci set network.4G.apn="$apn"
	uci set network.4G.auth='none'
	uci commit network

	[ "$APN_NO_IFUP" = "1" ] && { log "APN_NO_IFUP=1, skip restart"; return 0; }
	ifdown 4G 2>/dev/null
	sleep 2
	ifup 4G 2>/dev/null
	log "4G interface restarted with apn=$apn"
}

main() {
	find_at || { log "no AT port found"; return 1; }
	log "AT port = $AT"

	imsi=$(get_imsi)
	if [ -n "$imsi" ]; then
		mnc=$(echo "$imsi" | cut -c4-5)
		log "IMSI=$imsi MNC=$mnc"
		echo "$imsi" > /tmp/4g_imsi
		case "$mnc" in
			00|02|04|07|08|20) apply_apn cmnet "中国移动"; return $? ;;
			01|06|09)          apply_apn 3gnet "中国联通"; return $? ;;
			03|05|11|12)       apply_apn ctnet "中国电信"; return $? ;;
			15)                apply_apn cbnet "中国广电"; return $? ;;
			*) log "unknown MNC=$mnc (IMSI=$imsi), fallback to COPS" ;;
		esac
	else
		log "AT+CIMI returned nothing, fallback to COPS"
	fi

	# 回退：用已注册网络名判断
	cops=$(get_cops)
	log "COPS=$cops"
	case "$cops" in
		*UNICOM*)            apply_apn 3gnet "中国联通" ;;
		*CMCC*|*MOBILE*)     apply_apn cmnet "中国移动" ;;
		*TELECOM*|*"CHN-CT"*) apply_apn ctnet "中国电信" ;;
		*) log "cannot detect carrier, keep current apn=$(uci -q get network.4G.apn)"; return 3 ;;
	esac
}

main

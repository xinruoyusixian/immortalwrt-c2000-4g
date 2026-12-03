#!/bin/sh
# 4G 开机快速拉起 —— 并行于系统启动，主动复位模块让 QMI 通道干净初始化
#
# 背景（实测两次冷启动）：
#   本模块冷启动后 QMI 通道处于假死态，uqmi 任何调用都会阻塞（即使带 -t 超时），
#   "等 QMI 自己好" 无效；必须 AT+CFUN=1,1 复位模块才能激活 QMI。
#   旧流程：netifd 开机自动拨号 -> 卡死 -> 自愈等 150s -> CFUN reset -> 重枚举 -> 拨号，
#   共约 5 分钟。新流程：开机就主动 reset -> 拨号，约 80 秒。
#
# 关键：
#   - 串口互斥：全程持 /var/lock/4g_at.lock，避免与自愈/APN 脚本并发。
#   - 没 SIM 卡：AT+CPIN? 检测到未插卡就直接退出，不碰 4G、不复位。
#   - 与 netifd 配合：network.4G.auto=0 关闭开机自动拨号，由本脚本统一 ifup。
#   - 与自愈配合：完成后写 /tmp/4g_fastboot_done，自愈看到就跳过。

TAG="4g_fastboot"
LOCK=/var/lock/4g_at.lock
LOCKFD=9
DONE=/tmp/4g_fastboot_done
AT=""

log() { logger -t "$TAG" "$*"; }

take_lock() {
	mkdir -p /var/lock
	eval "exec $LOCKFD>$LOCK"
	i=0
	while ! flock -n $LOCKFD 2>/dev/null; do
		i=$((i + 1))
		[ $i -ge 60 ] && { log "lock busy >60s, give up"; return 1; }
		sleep 1
	done
	return 0
}

release_lock() { eval "exec $LOCKFD>&-" 2>/dev/null; }

# 找能应答的 AT 口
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

# SIM 是否 READY。返回 0=有卡且就绪，1=无卡/未就绪。
# 带 6 次重试：冷启动瞬间 SIM 可能还在初始化，单次探测会误判"无卡"而跳过 4G。
sim_ready() {
	[ -n "$AT" ] || return 1
	s=0
	while [ $s -lt 6 ]; do
		chat -t 5 "" "AT+CPIN?" "READY" "" < "$AT" > "$AT" 2>/dev/null && return 0
		s=$((s + 1)); sleep 3
	done
	return 1
}

main() {
	rm -f "$DONE"
	# 等 AT 口和 cdc-wdm0 都出现（内核 USB 枚举完成，约 43 秒）
	i=0
	while [ $i -lt 60 ]; do
		[ -c /dev/ttyUSB1 ] && [ -c /dev/cdc-wdm0 ] && break
		sleep 2; i=$((i + 2))
	done
	if [ ! -c /dev/ttyUSB1 ] || [ ! -c /dev/cdc-wdm0 ]; then
		log "USB not ready after ${i}s, skip fastboot"
		touch "$DONE"; return 0
	fi
	log "USB ready after ${i}s"

	take_lock || { log "cannot take lock, skip fastboot"; return 1; }

	# 停掉 netifd 拨号与残留 uqmi，独占模块
	ifdown 4G 2>/dev/null
	killall -9 uqmi 2>/dev/null
	sleep 2

	if ! find_at; then
		log "no AT port, skip fastboot"
		release_lock; touch "$DONE"; return 0
	fi

	# 【关键】没 SIM 卡就跳过整个 4G 启动流程，不复位、不拨号
	if ! sim_ready; then
		log "no SIM (AT+CPIN? not READY), skip 4G boot"
		release_lock; touch "$DONE"; return 0
	fi
	log "SIM READY on $AT"

	# QMI 通道健康检查（带超时保护，uqmi 假死时不会卡住本脚本）。
	qmi_ok() {
		[ -c /dev/cdc-wdm0 ] || return 1
		local out=/tmp/4g_fb_qmi.$$
		rm -f "$out"
		uqmi -s -d /dev/cdc-wdm0 -t 3000 --get-serving-system > "$out" 2>/dev/null &
		local upid=$!
		sleep 4
		kill "$upid" 2>/dev/null; wait "$upid" 2>/dev/null
		local ok=1
		grep -q '"registration"' "$out" 2>/dev/null && ok=0
		rm -f "$out"
		return $ok
	}

	# 【核心策略：先检测、后复位】
	# 血泪教训（2026-12-03 多次冷启动实测）：
	#   - 开机 USB 枚举完成后立刻 CFUN=1,1，反而把刚启动、尚未稳定的模块打进
	#     异常态（carrier/imsi 读不到、QMI 一直 dead），最终靠 selfheal 几分钟后
	#     再 CFUN 才恢复 —— 越急越慢。
	#   - 设备 up 7 分钟后手动 CFUN 则一次成功（QMI 4s 就绪）。
	# 结论：先给模块稳定时间并检测 QMI；QMI 已好就绝不复位，直接拨号；
	# 只有确实 dead 才 CFUN，且 CFUN 后充分等待再验证。
	log "waiting 15s for module to stabilize before QMI check"
	sleep 15
	if qmi_ok; then
		log "QMI already healthy on cold boot, skip CFUN entirely"
	else
		log "QMI dead on cold boot, CFUN reset needed"
		attempt=0
		while [ $attempt -lt 3 ]; do
			attempt=$((attempt + 1))
			log "CFUN attempt $attempt/3: issuing AT+CFUN=1,1"
			chat -t 8 -s "" "AT+CFUN=1,1" "OK" "" < "$AT" > "$AT" 2>/dev/null

			# 等模块重枚举：ttyUSB2/3 与 cdc-wdm0 重新出现
			i=0
			while [ $i -lt 60 ]; do
				sleep 2; i=$((i + 2))
				[ -c /dev/ttyUSB2 ] && [ -c /dev/ttyUSB3 ] && [ -c /dev/cdc-wdm0 ] && break
			done
			# 【关键】CFUN 后模块需要充分稳定（实测至少 10s 才恢复 QMI 服务）
			sleep 12
			log "module re-enumerated after ${i}s, stabilized (attempt $attempt)"

			if qmi_ok; then
				log "QMI channel verified ready after $attempt CFUN attempt(s)"
				break
			fi
			log "QMI still dead after CFUN attempt $attempt"
			# 重开 AT 口：CFUN 后串口号可能变化，且要十几秒才稳定应答
			AT=""
			aat=0
			while [ $aat -lt 15 ]; do
				find_at && break
				aat=$((aat + 1)); sleep 2
			done
			if [ -z "$AT" ]; then
				log "no AT port after ${aat}x2s, abort CFUN retries"
				release_lock; touch "$DONE"; return 0
			fi
			log "AT port back on $AT after ${aat}x2s"
		done
		if [ $attempt -ge 3 ] && ! qmi_ok; then
			log "WARNING: QMI still dead after 3 CFUN attempts, handing to netifd anyway"
		fi
	fi

	# APN 自适应（内部不 ifup，避免抢锁）
	if [ -x /usr/bin/4g_apn_auto.sh ]; then
		APN_NO_IFUP=1 /usr/bin/4g_apn_auto.sh
		log "apn auto-detect done: $(cat /tmp/4g_carrier 2>/dev/null)"
	fi

	release_lock
	touch "$DONE"

	# 【关键修复】等 netifd 真正就绪再 ifup。
	# 本脚本 START=19 并行跑，network 服务 START=20 且被 openssl/zram/dnsmasq
	# 串行拖住，实测 fastboot 完成于开机 ~34s，而 netifd 到 ~90s 才起来。
	# 过早 ifup 4G 会被丢弃（netifd 尚未注册 4G 接口），且 4G auto=0 不会自动补拨，
	# 导致 4G 一直不上线。netifd 就绪判据：ubus 能列出 network.interface。
	n=0
	while [ $n -lt 180 ]; do
		if ubus call network.interface dump >/dev/null 2>&1; then
			log "netifd ready after ${n}s, issuing ifup 4G"
			break
		fi
		n=$((n + 2))
		sleep 2
	done
	if [ $n -ge 180 ]; then
		log "netifd not ready after 180s, still try ifup 4G"
	fi

	# 交还 netifd 拉起接口（此时 QMI 已健康，秒拨）
	ifdown 4G 2>/dev/null
	sleep 1
	ifup 4G 2>/dev/null
	log "ifup 4G issued, fastboot done"
}

main

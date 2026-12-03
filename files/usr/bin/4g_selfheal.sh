#!/bin/sh
# 4G 模块自愈脚本 —— MeigLink SLM750 (05c6:f601)
#
# 背景：该模块偶发卡在异常状态，表现为
#   - AT+CPIN? -> +CME ERROR: SIM failure （误报，卡本身正常）
#   - AT+CSQ / AT+COPS? -> ERROR
#   - uqmi -> "Failed to connect to service"
#   - netifd 日志 -> "Waiting for SIM initialization" 后失败
# 此时只需 AT+CFUN=1,1 复位模块即可恢复，恢复后
#   - AT+CGATT? -> +CGATT: 1
#   - uqmi --uim-get-sim-state -> "ready"
#   - uqmi --get-data-status -> "connected"
#
# 本脚本在开机后检查一次，必要时复位模块并拉起 4G 接口。
#
# ===== 重要：串口互斥 =====
# 本模块只有一套 AT 解析器，任何两个进程同时读写串口都会把模块打进
# "只回显不应答" 的假死态。因此本脚本全程持有一把文件锁
# /var/lock/4g_at.lock，并在操作前先停掉 netifd 对 4G 的拨号，
# 操作完成后再交还给 netifd。

AT=""
TAG="4g_selfheal"
LOCK=/var/lock/4g_at.lock
LOCKFD=9

log() { logger -t "$TAG" "$*"; }

# 取锁：拿不到就等待，最多 60 秒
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

release_lock() {
	eval "exec $LOCKFD>&-" 2>/dev/null
}

# 找出能应答 AT 的串口（本机实测 ttyUSB1 与 ttyUSB2 都是完整 AT 口）
find_at() {
	i=0
	while [ $i -lt 20 ]; do
		for p in 1 2 0 3; do
			d="/dev/ttyUSB$p"
			[ -c "$d" ] || continue
			if chat -t 4 "" "AT" "OK" "" < "$d" > "$d" 2>/dev/null; then
				AT="$d"
				log "AT port = $AT"
				return 0
			fi
		done
		sleep 3
		i=$((i + 1))
	done
	return 1
}

# 是否已附着到分组域（AT 侧）
attached() {
	[ -n "$AT" ] || return 1
	chat -t 8 "" "AT+CGATT?" "+CGATT: 1" "" < "$AT" > "$AT" 2>/dev/null
}

# QMI 通道是否真的可用（关键！）
# 该模块有一条隐藏故障态：AT 口正常（CGATT=1、CPIN READY），
# 但 QMI/CDC-WDM 通道卡死（uqmi 报 "Failed to connect to service"）。
# 只查 AT 会误判"模块正常"而不复位，导致 4G 永远拨不上。
# 必须两个通道都健康才算模块 OK。
qmi_ok() {
	[ -e /dev/cdc-wdm0 ] || return 1
	# uqmi 卡死时不会自己退出，用后台进程 + 超时保护
	rm -f /tmp/4g_qmi_check.$$
	uqmi -s -d /dev/cdc-wdm0 -t 3000 --get-serving-system > /tmp/4g_qmi_check.$$ 2>/dev/null &
	qp=$!
	i=0
	while [ $i -lt 8 ]; do
		kill -0 $qp 2>/dev/null || break
		sleep 1
		i=$((i + 1))
	done
	kill -9 $qp 2>/dev/null
	wait $qp 2>/dev/null
	# 返回内容必须含 registration，才是真正可用
	grep -q '"registration"' /tmp/4g_qmi_check.$$ 2>/dev/null
	rc=$?
	rm -f /tmp/4g_qmi_check.$$
	return $rc
}

# 模块健康 = AT 附着 + QMI 通道可用
module_healthy() {
	attached && qmi_ok
}

reset_module() {
	log "module unhealthy (AT or QMI dead), issuing AT+CFUN=1,1"
	chat -t 8 -s -v "" "AT+CFUN=1,1" "OK" "" < "$AT" > "$AT" 2>/dev/null
	# CFUN 复位后模块需要重新枚举，等 USB 重新出现
	i=0
	while [ $i -lt 60 ]; do
		sleep 2
		[ -c /dev/ttyUSB2 ] && break
		i=$((i + 1))
	done
	sleep 20
}

# 等待 netifd 自己完成拨号（开机宽限期）
# 【关键】之前的做法：开机 sleep 15 就查 QMI，此时模块冷启动 QMI 通道还没就绪，
# 必然误判 "QMI dead" -> CFUN reset -> 又浪费 40+ 秒，导致 IPv4 迟迟不出来
# （用户反馈"V6 早出来了，V4 要等很久"）。正常开机应让 netifd 自己拨号，
# 只有宽限期后仍未连上才介入复位。
wait_for_dial() {
	i=0
	# 宽限等待：qmi.sh 冷启动时会等 QMI 通道（最多 90s）并写 /tmp/4g_dialing 标记。
	# 看到标记说明 netifd 正在努力拨号，延长等待到 150s，绝不中途 CFUN reset。
	while [ $i -lt 150 ]; do
		if ifstatus 4G 2>/dev/null | grep -q '"up": true'; then
			log "4G came up on its own within ${i}s, selfheal not needed"
			return 0
		fi
		# 有拨号中标记：确认它是新鲜的（<180s）才算数。
		# qmi.sh 异常退出会残留标记（qmi.sh 已改为写时间戳），陈旧标记不应误导等待。
		if [ -f /tmp/4g_dialing ]; then
			local dts
			dts=$(cat /tmp/4g_dialing 2>/dev/null)
			case "$dts" in
				''|*[!0-9]*) dts=0 ;;
			esac
			if [ "$dts" -gt 0 ]; then
				local age=$(( $(date +%s) - dts ))
				if [ "$age" -gt 180 ]; then
					rm -f /tmp/4g_dialing
					log "stale 4g_dialing marker (age ${age}s) removed"
				elif [ $i -eq 90 ]; then
					log "4G still dialing (QMI cold-start, marker age ${age}s), extending wait"
				fi
			fi
		fi
		sleep 2
		i=$((i + 2))
	done
	return 1
}

main() {
	# 【新】开机快速拉起已接管时，自愈不再重复复位。
	# 4g_fastboot.sh 完成（或判定无 SIM 跳过）后会写 /tmp/4g_fastboot_done。
	# 等 fastboot 跑完（最多 120s），若它已处理就直接退出。
	if [ -x /usr/bin/4g_fastboot.sh ]; then
		fb=0
		while [ $fb -lt 120 ]; do
			[ -f /tmp/4g_fastboot_done ] && break
			sleep 2; fb=$((fb + 2))
		done
		if [ -f /tmp/4g_fastboot_done ]; then
			# 【关键修复】fastboot 写了 done 不代表 4G 真的连上：
			# 它可能过早 ifup（netifd 尚未就绪）导致 ifup 被丢弃，而 4G auto=0
			# 不会再自动补拨。必须实测 4G 是否 up，up 才待机，否则本脚本兜底。
			# 先给 fastboot 的 ifup 一点兑现时间（它可能正在等 netifd）。
			chk=0
			while [ $chk -lt 200 ]; do
				if ifstatus 4G 2>/dev/null | grep -q '"up": true'; then
					log "4g_fastboot done and 4G is up, selfheal standby"
					return 0
				fi
				chk=$((chk + 2)); sleep 2
			done
			log "fastboot done but 4G still down after ${chk}s, selfheal taking over"
		fi
		log "fastboot path did not bring 4G up, selfheal taking over"
	fi

	# 先等 netifd 自己拨号，最多 60 秒；成功就直接退出，不碰模块
	if wait_for_dial; then
		return 0
	fi
	log "4G did not come up within 150s, starting hands-on selfheal"

	take_lock || { log "cannot take AT lock, skip selfheal"; return 1; }

	# 【无 SIM 保护】自愈要动 CFUN 复位前，先确认确实插了卡。
	# 没卡就不该复位模块，更不该反复 ifdown/ifup（用户要求：检测到 SIM 才启动 4G）。
	# AT+CPIN? 带重试：冷启动瞬间 SIM 可能还在初始化，避免误判无卡。
	if find_at; then
		sim_ok=0
		sc=0
		while [ $sc -lt 6 ]; do
			if chat -t 5 "" "AT+CPIN?" "READY" "" < "$AT" > "$AT" 2>/dev/null; then
				sim_ok=1; break
			fi
			sc=$((sc + 1)); sleep 3
		done
		if [ "$sim_ok" -eq 0 ]; then
			log "no SIM (AT+CPIN? not READY after ${sc} tries), skip selfheal"
			release_lock; return 0
		fi
		log "SIM READY before selfheal ($AT)"
	else
		log "no AT port for SIM check, skip selfheal"
		release_lock; return 0
	fi

	# 拿锁后停掉 netifd 的 4G 拨号，独占模块
	ifdown 4G 2>/dev/null
	killall -9 uqmi 2>/dev/null
	sleep 3

	if find_at; then
		sleep 8
		if module_healthy; then
			log "module healthy on boot (AT attached + QMI alive), no reset needed"
		else
			# 复位前先记录是哪一路不通，便于诊断
			if attached; then
				log "AT OK but QMI dead -> CFUN reset"
			else
				log "AT not attached -> CFUN reset"
			fi
			reset_module
			find_at >/dev/null 2>&1
			sleep 5
			if module_healthy; then
				log "module recovered after AT+CFUN=1,1"
			else
				log "module still unhealthy after reset"
			fi
		fi

		# 按插入的 SIM 卡自动识别运营商并配置 APN（内部不再 ifup）
		if [ -x /usr/bin/4g_apn_auto.sh ]; then
			APN_NO_IFUP=1 /usr/bin/4g_apn_auto.sh
			log "apn auto-detect done: $(cat /tmp/4g_carrier 2>/dev/null)"
		fi
	else
		log "no AT port found, skip AT operations"
	fi

	release_lock

	# 交还给 netifd 拉起接口
	if ifstatus 4G 2>/dev/null | grep -q '"up": true'; then
		log "4G already up, skip ifup"
	else
		ifup 4G 2>/dev/null
		log "ifup 4G issued"
	fi
	log "done"
}

main

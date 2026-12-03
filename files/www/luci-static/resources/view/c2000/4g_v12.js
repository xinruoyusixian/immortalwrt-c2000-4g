'use strict';
'require view';
'require fs';
'require poll';
'require ui';

/*
 * C2000 4G 控制台
 * 布局参考烽燧 FengSui 的「总览」信息架构：
 *   运营商与 SIM（含流量）/ 设备信息 / 网络地址 / 主备出口
 *   信号环形仪表（整行）
 *   运行状态 / 锁频锁小区 / 运营商 APN / 改串号 IMEI（大屏同一行）
 *   实时速率曲线 / 信号历史曲线（底部整行）
 * 当前小区卡片已移除（信号卡片内仍保留 PCI / Cell ID / eNodeB 等字段）。
 * 全部使用原生 DOM + SVG 绘制，不引入任何前端库（设备 flash 紧张）。
 */

var CTL = '/usr/bin/4g_ctl.sh';

function run(cmd, args) {
	return fs.exec(CTL, [ cmd ].concat(args || [])).then(function(res) {
		var out = ((res && res.stdout) || '').trim();
		try { return JSON.parse(out); }
		catch (e) {
			return { error: out || ((res && res.stderr) || '').trim() || '无返回' };
		}
	});
}

function safeRun(cmd, args) {
	return run(cmd, args).catch(function(e) { return { error: String(e) }; });
}

function fmtBytes(n) {
	if (n === null || n === undefined || isNaN(n)) return '—';
	n = Number(n);
	if (n < 1024) return n.toFixed(0) + ' B';
	if (n < 1048576) return (n / 1024).toFixed(1) + ' KB';
	if (n < 1073741824) return (n / 1048576).toFixed(2) + ' MB';
	return (n / 1073741824).toFixed(2) + ' GB';
}

function fmtRate(bps) {
	if (bps === null || bps === undefined || isNaN(bps) || bps < 0) return '—';
	if (bps < 1024) return bps.toFixed(0) + ' B/s';
	if (bps < 1048576) return (bps / 1024).toFixed(1) + ' KB/s';
	return (bps / 1048576).toFixed(2) + ' MB/s';
}

function fmtDur(s) {
	if (!s) return '—';
	s = Number(s);
	var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600),
	    m = Math.floor(s % 3600 / 60);
	if (d) return d + ' 天 ' + h + ' 小时';
	if (h) return h + ' 小时 ' + m + ' 分';
	return m + ' 分 ' + Math.floor(s % 60) + ' 秒';
}

function luhnOk(s) {
	if (!/^[0-9]{15}$/.test(s)) return false;
	var sum = 0;
	for (var i = 0; i < 14; i++) {
		var d = parseInt(s.charAt(i), 10);
		if (i % 2 === 1) { d *= 2; if (d > 9) d -= 9; }
		sum += d;
	}
	return ((10 - (sum % 10)) % 10) === parseInt(s.charAt(14), 10);
}

function clamp(v, a, b) { return Math.max(a, Math.min(b, v)); }
function num(v) { var n = parseFloat(v); return isNaN(n) ? null : n; }

/* 信号质量评价，跟烽燧的提示口径一致 */
function quality(kind, v) {
	v = num(v);
	if (v === null) return { text: '—', color: '#9aa0a6', pct: 0 };
	if (kind === 'rsrp')
		return v >= -80 ? { text: '很好', color: '#1e8e5a', pct: 1 }
		     : v >= -90 ? { text: '良好', color: '#1a73e8', pct: .78 }
		     : v >= -100 ? { text: '一般', color: '#e8912a', pct: .55 }
		     : { text: '较弱', color: '#d93025', pct: .22 };
	if (kind === 'rsrq')
		return v >= -10 ? { text: '很好', color: '#1e8e5a', pct: 1 }
		     : v >= -15 ? { text: '良好', color: '#1a73e8', pct: .74 }
		     : v >= -20 ? { text: '一般', color: '#e8912a', pct: .48 }
		     : { text: '较差', color: '#d93025', pct: .2 };
	/* snr */
	return v >= 20 ? { text: '很好', color: '#1e8e5a', pct: 1 }
	     : v >= 10 ? { text: '良好', color: '#1a73e8', pct: .72 }
	     : v >= 3 ? { text: '一般', color: '#e8912a', pct: .45 }
	     : { text: '较差', color: '#d93025', pct: .18 };
}

/* 原生 SVG 元素，避免 innerHTML / 命名空间问题 */
function svg(tag, attrs, kids) {
	var el = document.createElementNS('http://www.w3.org/2000/svg', tag);
	for (var k in attrs) el.setAttribute(k, attrs[k]);
	(kids || []).forEach(function(c) { if (c) el.appendChild(c); });
	return el;
}

function svgText(x, y, txt, size, weight, fill) {
	var t = svg('text', { x: x, y: y, 'text-anchor': 'middle',
		'font-size': size, 'font-weight': weight || 400, fill: fill });
	t.appendChild(document.createTextNode(txt));
	return t;
}

return view.extend({
	// 不再等后端数据：立刻返回空数据让 render 先画出完整骨架，
	// 真实数据由 render 末尾的 refreshAll() 异步填入，避免打开页面先空白。
	load: function() {
		return Promise.resolve({ info: {} });
	},

	render: function(data) {
		var F = {}, G = {};
		var st0 = data.info || {};

		/* ---------- 样式（内联，不占额外文件） ---------- */
		var style = document.createElement('style');
		style.textContent =
			'.c2000-root{--c2-line:rgba(128,128,128,.18);--c2-sub:rgba(128,128,128,.68);}' +
			'.c2000-grid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px;align-items:stretch;}' +
			'.c2000-card{background:#fff;color:#202124;border:1px solid var(--c2-line);border-radius:10px;padding:15px 17px;' +
			'box-shadow:0 1px 2px rgba(0,0,0,.04);display:flex;flex-direction:column;height:100%;}' +
			'.c2000-card h3{margin:0 0 12px;font-size:14px;font-weight:600;display:flex;align-items:center;gap:7px;}' +
			'.c2000-dot{width:7px;height:7px;border-radius:50%;display:inline-block;}' +
			'.c2000-kv{display:flex;gap:8px;padding:5px 0;border-bottom:1px dashed var(--c2-line);font-size:13px;}' +
			'.c2000-kv:last-child{border-bottom:0;}' +
			'.c2000-kv .k{flex:0 0 88px;color:var(--c2-sub);}' +
			'.c2000-kv .v{flex:1;font-weight:600;word-break:break-all;}' +
			'.c2000-gauges{display:flex;justify-content:space-around;gap:4px;flex-wrap:wrap;}' +
			'.c2000-g{text-align:center;min-width:88px;}' +
			'.c2000-g .lab{font-size:12px;color:var(--c2-sub);margin-top:2px;}' +
			'.c2000-g .q{font-size:11px;font-weight:600;}' +
			'.c2000-bar{height:7px;border-radius:4px;background:#e8eaed;overflow:hidden;margin:5px 0 9px;}' +
			'.c2000-bar i{display:block;height:100%;border-radius:4px;background:#1a73e8;}' +
			'.c2000-hero{background:#fff;color:#202124;border:1px solid var(--c2-line);border-radius:10px;padding:16px 18px;' +
			'margin-bottom:14px;display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:10px;' +
			'box-shadow:0 1px 2px rgba(0,0,0,.04);}' +
			'.c2000-badge{display:inline-block;padding:2px 9px;border-radius:11px;font-size:11px;font-weight:600;' +
			'background:#e6f4ea;color:#1e8e5a;}' +
			'.c2000-loading{color:var(--c2-sub);animation:c2pulse 1.2s ease-in-out infinite;}' +
			'@keyframes c2pulse{0%,100%{opacity:1}50%{opacity:.45}}' +
			'.c2000-t{font-size:12px;color:var(--c2-sub);}' +
			'.c2000-big{font-size:22px;font-weight:700;line-height:1.15;}' +
			'.c2000-chart{width:100%;height:118px;}' +
			'.c2000-hint{font-size:11px;color:var(--c2-sub);margin-top:8px;line-height:1.5;}' +
			'.c2000-tbl{width:100%;border-collapse:collapse;font-size:12px;}' +
			'.c2000-tbl th,.c2000-tbl td{padding:7px 5px;border-bottom:1px solid var(--c2-line);text-align:left;}' +
			'.c2000-tbl th{color:var(--c2-sub);font-weight:500;}' +
			'.c2000-controls{display:flex;align-items:flex-end;gap:8px;flex-wrap:wrap;margin-top:10px;}' +
			'.c2000-field{display:flex;flex-direction:column;gap:4px;min-width:0;}' +
			'.c2000-field .lb{font-size:11px;color:var(--c2-sub);white-space:nowrap;}' +
			'.c2000-field input,.c2000-field select{min-width:0;}' +
			'.c2000-actions{display:flex;align-items:center;gap:8px;flex-wrap:wrap;margin-top:10px;}' +
			'.c2000-card .cbi-button{margin:0;}' +
			'.c2000-vtabs{display:inline-flex;border:1px solid var(--c2-line);border-radius:5px;overflow:hidden;vertical-align:middle;}' +
			'.c2000-vtabs button{border:0;background:#fff;color:var(--c2-sub);padding:1px 8px;font-size:11px;cursor:pointer;line-height:1.6;}' +
			'.c2000-vtabs button.on{background:#1a73e8;color:#fff;}' +
			'@media(max-width:1000px){.c2000-grid{grid-template-columns:repeat(2,minmax(0,1fr));}}' +
			'@media(max-width:680px){.c2000-grid{grid-template-columns:1fr;}}';

		function card(title, color, children, wide) {
			return E('div', {
				'class': 'c2000-card',
				style: wide ? 'grid-column:1/-1' : ''
			}, [ E('h3', {}, [
				E('span', { 'class': 'c2000-dot', style: 'background:' + (color || '#1a73e8') }),
				title
			]) ].concat(children));
		}

		function kv(label, initial, color) {
			var v = E('span', { 'class': 'v', style: color || '' }, initial || '—');
			F[label] = v;
			return E('div', { 'class': 'c2000-kv' }, [
				E('span', { 'class': 'k' }, label), v
			]);
		}

		function setIf(k, v) {
			if (F[k] && v !== undefined && v !== null) F[k].textContent = v;
		}

		function btn(label, cls, handler) {
			return E('button', {
				'class': 'btn cbi-button ' + (cls || 'cbi-button-action'),
				click: handler
			}, label);
		}

		/* 统一字段：标签在上、控件在下，宽度一致 */
		function field(label, control, width) {
			return E('div', { 'class': 'c2000-field', style: width ? 'width:' + width : '' }, [
				E('span', { 'class': 'lb' }, label), control
			]);
		}

		function notify(msg, type) { ui.addNotification(null, E('p', {}, msg), type || 'info'); }

		function act(cmd, args, okMsg) {
			return function(ev) {
				var b = ev.currentTarget, old = b.textContent;
				b.disabled = true; b.textContent = '处理中…';
				return run(cmd, args).then(function(s) {
					b.disabled = false; b.textContent = old;
					if (s.error) { notify('失败：' + s.error, 'error'); return; }
					fill(s);
					notify(okMsg || '操作完成');
					if (cmd !== 'status' && cmd !== 'info') refreshAll();
				}).catch(function(e) {
					b.disabled = false; b.textContent = old;
					notify('调用失败：' + e, 'error');
				});
			};
		}

		/* ---------- 环形仪表 ---------- */
		function gauge(kind, label, unit) {
			var R = 37, C = 2 * Math.PI * R;
			var arc = svg('circle', {
				cx: 50, cy: 50, r: R, fill: 'none', 'stroke-width': 8,
				'stroke-linecap': 'round', stroke: '#1a73e8',
				'stroke-dasharray': '0 ' + C, transform: 'rotate(-90 50 50)'
			});
			var val = svgText(50, 49, '—', 15, 700, '#202124');
			var un = svgText(50, 63, unit, 9, 400, '#9aa0a6');
			var q = E('div', { 'class': 'q' }, '—');
			G[kind] = { arc: arc, val: val, q: q, C: C };
			return E('div', { 'class': 'c2000-g' }, [
				svg('svg', { viewBox: '0 0 100 100', style: 'width:86px;height:86px' }, [
					svg('circle', { cx: 50, cy: 50, r: R, fill: 'none', stroke: '#e8eaed', 'stroke-width': 8 }),
					arc, val, un
				]),
				E('div', { 'class': 'lab' }, label), q
			]);
		}

		function setGauge(kind, v) {
			var g = G[kind], q = quality(kind, v);
			if (!g) return;
			g.arc.setAttribute('stroke', q.color);
			g.arc.setAttribute('stroke-dasharray', (q.pct * g.C).toFixed(1) + ' ' + g.C.toFixed(1));
			g.val.textContent = (num(v) === null ? '—' : (kind === 'snr' ? Number(v).toFixed(1) : v));
			g.q.textContent = q.text;
			g.q.style.color = q.color;
		}

		/* ---------- 折线图（纯 SVG，多线共用一张图） ---------- */
		function chartNode(colors) {
			var lines = colors.map(function(color) {
				return svg('polyline', {
					fill: 'none', stroke: color, 'stroke-width': 2,
					'stroke-linejoin': 'round', 'stroke-linecap': 'round',
					'vector-effect': 'non-scaling-stroke', points: ''
				});
			});
			return { lines: lines, svg: svg('svg', {
				viewBox: '0 0 600 118', preserveAspectRatio: 'none', 'class': 'c2000-chart'
			}, lines) };
		}

		function drawChart(c, series) {
			if (!c) return;
			var all = [];
			series.forEach(function(a) { all = all.concat(a); });
			if (all.length < 2) {
				c.lines.forEach(function(l) { l.setAttribute('points', ''); });
				return;
			}
			var max = Math.max.apply(null, all), min = Math.min.apply(null, all);
			if (max - min < 1) { max = min + 1; }
			var pad = (max - min) * .1;
			max += pad; min -= pad;
			series.forEach(function(arr, si) {
				if (arr.length < 2) return;
				var pts = [];
				for (var i = 0; i < arr.length; i++) {
					var x = (i / (arr.length - 1)) * 600;
					var y = 118 - clamp((arr[i] - min) / (max - min), 0, 1) * 112 - 3;
					pts.push(x.toFixed(1) + ',' + y.toFixed(1));
				}
				c.lines[si].setAttribute('points', pts.join(' '));
			});
		}

		var histRx = [], histTx = [], histRsrp = [], histRsrq = [], histSnr = [];
		var lastRx = null, lastTx = null;
		var MAXP = 60;
		function push(arr, v) {
			arr.push(v);
			if (arr.length > MAXP) arr.shift();
		}
		var chRate = chartNode([ '#1a73e8', '#e8912a' ]);
		var chSig = chartNode([ '#1e8e5a', '#e8912a', '#1a73e8' ]);

		/* ---------- 顶部：一张横向大卡片 ----------
		 * 运营商 + 接入方式/SIM/数据连接 + 设备信息 + 网络地址 + 信号 + 小区
		 * 全部合并到这一张全宽卡片里，横向分栏展示。
		 */
		var badge = E('span', { 'class': 'c2000-badge c2000-loading' }, '读取中…');
		var heroCarrier = E('span', { style: 'font-size:18px;font-weight:700' }, '—');
		var heroIp = E('span', { style: 'font-family:monospace;font-size:13px' }, '—');
		var heroBars = E('span', { style: 'display:inline-flex;align-items:flex-end;gap:3px;height:22px' });

		function infoColumn(title, children) {
			return E('div', {}, [
				E('div', { style: 'font-size:12px;font-weight:600;color:var(--c2-sub);margin-bottom:4px;display:flex;align-items:center;gap:7px' }, title)
			].concat(children));
		}

		/* 网络地址栏：V4 / V6 切换。V6 无地址时自动隐藏按钮。 */
		var netMode = 'v4';
		var btnV4 = E('button', { 'class': 'on' }, 'V4');
		var btnV6 = E('button', {}, 'V6');
		var netTabs = E('span', { 'class': 'c2000-vtabs', style: 'display:none' }, [ btnV4, btnV6 ]);
		var pdpVal = E('span', { 'class': 'v' }, 'V4/V6');
		var pdpRow = E('div', { 'class': 'c2000-kv' }, [
			E('span', { 'class': 'k' }, 'PDP 类型'), pdpVal
		]);
		var netBoxV4 = E('div', {}, [
			kv('IPv4 地址'), kv('网关'), kv('子网掩码'), kv('DNS1'), kv('DNS2')
		]);
		var netBoxV6 = E('div', { style: 'display:none' }, [
			kv('IPv6 地址'), kv('IPv6 网关'), kv('LAN IPv6 前缀'), kv('IPv6 DNS')
		]);
		function setNetMode(mode) {
			netMode = mode;
			btnV4.className = (mode === 'v4') ? 'on' : '';
			btnV6.className = (mode === 'v6') ? 'on' : '';
			netBoxV4.style.display = (mode === 'v4') ? '' : 'none';
			netBoxV6.style.display = (mode === 'v6') ? '' : 'none';
		}
		btnV4.addEventListener('click', function() { setNetMode('v4'); });
		btnV6.addEventListener('click', function() { setNetMode('v6'); });

		var heroCard = card(heroCarrier, '#1a73e8', [
			E('div', { style: 'display:flex;align-items:center;justify-content:space-between;flex-wrap:wrap;gap:8px;margin-bottom:12px' }, [
				E('div', { style: 'display:flex;align-items:center;gap:8px;flex-wrap:wrap' }, [
					heroBars, badge,
					E('span', { 'class': 'c2000-t' }, '4G 数据 '),
					E('span', { id: 'c2-data' }, '—'),
					E('span', { 'class': 'c2000-t' }, '　IP '), heroIp
				]),
				btn('刷新', 'cbi-button-neutral', function() { refreshAll(); })
			]),
			E('div', { style: 'display:grid;grid-template-columns:repeat(auto-fit,minmax(185px,1fr));gap:10px 18px' }, [
				infoColumn('连接', [
					kv('运营商'), kv('接入方式'), kv('SIM 状态'), kv('数据连接'), kv('注册 / 漫游')
				]),
				infoColumn('设备信息', [
					kv('模块型号'), kv('固件版本'), kv('IMEI'), kv('IMSI'), kv('本机号码')
				]),
				infoColumn(E('span', {}, [ '网络地址 ', netTabs ]), [
					pdpRow, netBoxV4, netBoxV6
				]),
				infoColumn('小区', [
					kv('频段 / 频点'), kv('PCI'), kv('频率 / 双工'),
					kv('RSSI'), kv('TAC'), kv('Cell ID'), kv('eNodeB')
				])
			]),
			/* 三个信号仪表：大卡片内部底部，独占一行 */
			E('div', {
				style: 'border-top:1px solid var(--c2-line);margin-top:12px;padding-top:10px'
			}, [
				E('div', {
					style: 'display:flex;align-items:center;justify-content:center;gap:12px;flex-wrap:wrap'
				}, [
					gauge('rsrp', 'RSRP', 'dBm'),
					gauge('rsrq', 'RSRQ', 'dB'),
					gauge('snr', 'SINR', 'dB')
				])
			])
		], true);

		/* ---------- 流量（独立卡片：按天 / 按月）---------- */
		var flowMode = 'day';           // 'day' | 'month'
		var flowData = null;            // 最近一次 traffic 返回
		var rateDown = E('div', { 'class': 'c2000-big', style: 'color:#1a73e8' }, '—');
		var rateUp = E('div', { 'class': 'c2000-big', style: 'color:#e8912a' }, '—');
		var todayDown = E('div', { 'class': 'c2000-big', style: 'color:#1a73e8' }, '—');
		var todayUp = E('div', { 'class': 'c2000-big', style: 'color:#e8912a' }, '—');
		var usedBar = E('i', { style: 'width:0%' });
		var usedTxt = E('div', { 'class': 'c2000-t' }, '—');
		var flowChartBox = E('div', { style: 'min-height:96px' }, '加载中…');
		var flowTableBox = E('div', { style: 'max-height:140px;overflow:auto' });
		var btnDay = btn('按天', 'cbi-button-neutral', function() { flowMode = 'day'; renderFlow(); });
		var btnMonth = btn('按月', 'cbi-button-neutral', function() { flowMode = 'month'; renderFlow(); });
		var flowCard = card('流量', '#1a73e8', [
			E('div', { style: 'display:flex;gap:14px' }, [
				E('div', { style: 'flex:1' }, [ E('div', { 'class': 'c2000-t' }, '↓ 今日下载'), todayDown ]),
				E('div', { style: 'flex:1' }, [ E('div', { 'class': 'c2000-t' }, '↑ 今日上传'), todayUp ])
			]),
			E('div', { style: 'display:flex;gap:14px;margin-top:8px' }, [
				E('div', { style: 'flex:1' }, [ E('div', { 'class': 'c2000-t' }, '↓ 实时速率'), rateDown ]),
				E('div', { style: 'flex:1' }, [ E('div', { 'class': 'c2000-t' }, '↑ 实时速率'), rateUp ])
			]),
			E('div', { 'class': 'c2000-actions', style: 'margin-top:8px' }, [
				btnDay, btnMonth, btn('刷新', 'cbi-button-neutral', function() { return loadTraffic(); })
			]),
			E('div', { style: 'margin-top:6px' }, [ flowChartBox ]),
			E('div', { 'class': 'c2000-t', style: 'text-align:center;font-size:11px;margin-top:2px' }, [
				E('span', { style: 'color:#1a73e8' }, '━ 下载'), '　',
				E('span', { style: 'color:#e8912a' }, '━ 上传')
			]),
			flowTableBox,
			E('div', { style: 'margin-top:6px' }, [
				E('div', { 'class': 'c2000-t' }, '本次连接已用　'), usedTxt,
				E('div', { 'class': 'c2000-bar' }, [ usedBar ])
			]),
			kv('连接时长'),
			E('div', { 'class': 'c2000-hint' }, '按天 / 按月查看，数据落盘保留最近 180 天；当天数据每 5 分钟滚动，跨天自动归档。')
		]);

		var defdev = E('span', { style: 'font-weight:700' }, '—');
		var wanInfo = E('span', {}, '—');
		var sel = E('select', { 'class': 'cbi-input-select', style: 'width:100%' }, [
			E('option', { value: 'wan' }, 'WAN 优先（有线主，4G 备）'),
			E('option', { value: '4g' }, '4G 优先（无线主，WAN 备）')
		]);
		sel.addEventListener('change', function(ev) {
			var v = ev.currentTarget.value;
			run('set-metric', v === 'wan' ? [ '20', '10' ] : [ '10', '20' ]).then(function(s) {
				if (s.error) notify('失败：' + s.error, 'error');
				else { fill(s); notify('主备已切换'); }
			});
		});
		var failCard = card('主备出口', '#1e8e5a', [
			E('div', { 'class': 'c2000-kv' }, [ E('span', { 'class': 'k' }, '当前出口'), E('span', { 'class': 'v' }, defdev) ]),
			E('div', { 'class': 'c2000-kv' }, [ E('span', { 'class': 'k' }, 'WAN'), E('span', { 'class': 'v' }, wanInfo) ]),
			E('div', { 'class': 'c2000-controls' }, [ field('优先链路', sel, '100%') ]),
			E('div', { 'class': 'c2000-hint' }, 'metric 小的优先；主链路断开时备用自动接管。')
		]);

		var shBtn = E('button', { 'class': 'btn cbi-button' }, '—');
		var ledBtn = E('button', { 'class': 'btn cbi-button' }, '—');
		var opCard = card('运行状态', '#95a5a6', [
			E('div', { 'class': 'c2000-kv' }, [ E('span', { 'class': 'k' }, '开机自愈'), E('span', { 'class': 'v' }, shBtn) ]),
			E('div', { 'class': 'c2000-kv' }, [ E('span', { 'class': 'k' }, '4G 指示灯'), E('span', { 'class': 'v' }, ledBtn) ]),
			E('div', { 'class': 'c2000-actions' }, [
				btn('重拨 4G', 'cbi-button-apply', act('redial', [], '已重拨')),
				btn('复位模块', 'cbi-button-reset', function(ev) {
					if (!confirm('复位模块会断开 4G 约 40 秒，确认？')) return;
					return act('reset', [], '模块已复位')(ev);
				})
			]),
			E('div', { 'class': 'c2000-hint' }, '自愈服务会在开机时检查 AT 与 QMI 双通道，异常时自动复位模块。')
		]);

		/* ---------- 第三行：曲线 ---------- */
		var rateChartCard = card('实时速率', '#1a73e8', [
			E('div', { style: 'display:flex;gap:14px;font-size:11px;margin-bottom:5px' }, [
				E('span', { style: 'color:#1a73e8' }, '━ 下载'),
				E('span', { style: 'color:#e8912a' }, '━ 上传'),
				E('span', { 'class': 'c2000-t' }, '最近 ' + MAXP + ' 次采样（5 秒/次）')
			]),
			chRate.svg,
			E('div', { 'class': 'c2000-t', style: 'text-align:center' }, '实时速率曲线')
		], true);

		var sigChartCard = card('信号历史', '#1e8e5a', [
			E('div', { style: 'display:flex;gap:14px;font-size:11px;margin-bottom:5px' }, [
				E('span', { style: 'color:#1e8e5a' }, '━ RSRP'),
				E('span', { style: 'color:#e8912a' }, '━ RSRQ'),
				E('span', { style: 'color:#1a73e8' }, '━ SINR')
			]),
			chSig.svg,
			E('div', { 'class': 'c2000-t', style: 'text-align:center' }, '信号质量历史（页面打开期间）')
		], true);

		/* ---------- 锁频 / 锁小区：能下拉就下拉，同时保留手填 ----------
		 * 下拉数据来自：LTE 各频段常用 DL EARFCN + 当前服务小区 + 本机历史锁定值。
		 * 不用 AT+PCISCAN 做实时扫描：手册要求 LTE only 模式，
		 * 当前自动选网模式下实测返回 +PCISCAN: ERROR。
		 */
		var BANDS = [
			{ b: 1,  name: 'B1  2100M FDD', min: 0,     max: 599,   typical: [ 100, 300, 500 ] },
			{ b: 3,  name: 'B3  1800M FDD', min: 1200,  max: 1949,  typical: [ 1200, 1600, 1850 ] },
			{ b: 5,  name: 'B5   850M FDD', min: 2400,  max: 2649,  typical: [ 2450, 2520, 2600 ] },
			{ b: 8,  name: 'B8   900M FDD', min: 3450,  max: 3799,  typical: [ 3500, 3650, 3750 ] },
			{ b: 28, name: 'B28  700M FDD', min: 9260,  max: 9669,  typical: [ 9300, 9450, 9600 ] },
			{ b: 34, name: 'B34 2010M TDD', min: 38600, max: 38949, typical: [ 38600, 38700, 38900 ] },
			{ b: 38, name: 'B38 2600M TDD', min: 37750, max: 38249, typical: [ 37900, 38100, 38200 ] },
			{ b: 39, name: 'B39 1900M TDD', min: 38250, max: 38649, typical: [ 38350, 38500, 38600 ] },
			{ b: 40, name: 'B40 2300M TDD', min: 38650, max: 39649, typical: [ 38800, 39200, 39500 ] },
			{ b: 41, name: 'B41 2500M TDD', min: 39650, max: 41589, typical: [ 40000, 40500, 41000 ] }
		];
		var HIST_KEY = 'c2000_celllock_hist';
		var curEarfcn = null, curPci = null, curBand = null;

		function histLoad() {
			try { return JSON.parse(localStorage.getItem(HIST_KEY) || '[]'); }
			catch (e) { return []; }
		}
		function histSave(e, p, b) {
			var h = histLoad().filter(function(x) { return !(x.e == e && x.p == p); });
			h.unshift({ e: e, p: p, b: b || '' });
			try { localStorage.setItem(HIST_KEY, JSON.stringify(h.slice(0, 8))); }
			catch (err) {}
		}
		function bandInfo(v) {
			var found = null;
			BANDS.some(function(x) { if (String(x.b) === String(v)) { found = x; return true; } return false; });
			return found;
		}

		var bandSel = E('select', { 'class': 'cbi-input-select', style: 'width:148px' });
		bandSel.appendChild(E('option', { value: '' }, '选择频段…'));
		BANDS.forEach(function(x) { bandSel.appendChild(E('option', { value: x.b }, x.name)); });
		bandSel.appendChild(E('option', { value: 'custom' }, '自定义 / 手填'));

		var earfcnList = E('datalist', { id: 'c2-earfcn-list' });
		var pciList = E('datalist', { id: 'c2-pci-list' });
		var earfcnIn = E('input', {
			'class': 'cbi-input-text', style: 'width:105px',
			placeholder: 'EARFCN', list: 'c2-earfcn-list'
		});
		var pciIn = E('input', {
			'class': 'cbi-input-text', style: 'width:88px',
			placeholder: 'PCI(可选)', list: 'c2-pci-list'
		});

		function refreshSuggest(band) {
			while (earfcnList.firstChild) earfcnList.removeChild(earfcnList.firstChild);
			while (pciList.firstChild) pciList.removeChild(pciList.firstChild);
			var se = {}, sp = {};
			function addE(v) { v = String(v || ''); if (v && !se[v]) { se[v] = 1; earfcnList.appendChild(E('option', { value: v })); } }
			function addP(v) { v = String(v || ''); if (v && v !== '0' && !sp[v]) { sp[v] = 1; pciList.appendChild(E('option', { value: v })); } }
			if (curEarfcn) addE(curEarfcn);
			if (curPci) addP(curPci);
			var info = bandInfo(band);
			if (info) info.typical.forEach(addE);
			histLoad().forEach(function(x) { addE(x.e); addP(x.p); });
		}

		bandSel.addEventListener('change', function(ev) {
			var v = ev.currentTarget.value, info = bandInfo(v);
			if (info) {
				var pick = (curEarfcn && curEarfcn >= info.min && curEarfcn <= info.max)
					? curEarfcn : (info.typical[1] || info.typical[0]);
				earfcnIn.value = String(pick);
			}
			refreshSuggest(v);
		});

		function useCurrent() {
			if (curEarfcn) earfcnIn.value = String(curEarfcn);
			if (curPci && curPci !== '0') pciIn.value = String(curPci);
			if (curBand) bandSel.value = String(curBand);
			refreshSuggest(curBand);
			notify('已填入当前服务小区');
		}

		var lockCard = card('锁频 / 锁小区', '#9b59b6', [
			E('div', { 'class': 'c2000-controls' }, [
				field('频段', bandSel, '135px'),
				field('EARFCN', earfcnIn, '95px'),
				field('PCI（可选）', pciIn, '80px')
			]),
			earfcnList, pciList,
			E('div', { 'class': 'c2000-actions' }, [
				btn('锁定', 'cbi-button-apply', function(ev) {
					var e = (earfcnIn.value || '').trim(), p = (pciIn.value || '').trim();
					if (!e) { notify('请选择频段或填写 EARFCN', 'warning'); return; }
					if (!/^[0-9]+$/.test(e)) { notify('EARFCN 必须是数字', 'warning'); return; }
					if (p && !/^[0-9]+$/.test(p)) { notify('PCI 必须是数字', 'warning'); return; }
					if (!confirm('锁定会断开 4G 约 40 秒，确认？')) return;
					var b = ev.currentTarget, old = b.textContent;
					b.disabled = true; b.textContent = '处理中…';
					return run('celllock', [ e, p || '0' ]).then(function(s) {
						b.disabled = false; b.textContent = old;
						if (s.error) { notify('失败：' + s.error, 'error'); return; }
						histSave(e, p || '0', bandSel.value === 'custom' ? '' : bandSel.value);
						fill(s);
						notify('已下发锁定，模块重启中');
						refreshAll();
					}).catch(function(err2) {
						b.disabled = false; b.textContent = old;
						notify('调用失败：' + err2, 'error');
					});
				}),
				btn('解锁', 'cbi-button-reset', function(ev) {
					if (!confirm('解锁会重启模块，约 40 秒，确认？')) return;
					return act('celllock', [ '0' ], '已解除锁定')(ev);
				}),
				btn('用当前小区', 'cbi-button-neutral', useCurrent)
			]),
			E('div', { 'class': 'c2000-hint' },
				'频段下拉给常用值，EARFCN / PCI 可下拉选也可直接手填；只填 EARFCN 锁频点，填 PCI 锁到具体小区。' +
				'最近 8 次锁定值会保存在本机浏览器。AT+PCISCAN 需 LTE only 模式，当前自动选网下不可用。')
		]);

		var csel = E('select', { 'class': 'cbi-input-select', style: 'width:100%' }, [
			E('option', { value: 'auto' }, '自动识别'),
			E('option', { value: 'cmcc' }, '中国移动 (cmnet)'),
			E('option', { value: 'unicom' }, '中国联通 (3gnet)'),
			E('option', { value: 'telecom' }, '中国电信 (ctnet)'),
			E('option', { value: 'cbn' }, '中国广电 (cbnet)')
		]);
		csel.addEventListener('change', function(ev) {
			run('carrier-set', [ ev.currentTarget.value ]).then(function(s) {
				if (s.error) notify('失败：' + s.error, 'error');
				else { fill(s); notify('运营商配置已切换'); refreshAll(); }
			});
		});
		var apnInput = E('input', { 'class': 'cbi-input-text', style: 'width:100%', placeholder: '3gnet' });
		var apnCard = card('运营商 / APN', '#f39c12', [
			kv('当前 APN'),
			E('div', { 'class': 'c2000-controls' }, [ field('运营商', csel, '100%') ]),
			E('div', { 'class': 'c2000-controls' }, [
				field('自定义 APN', apnInput, '100%')]),
			E('div', { 'class': 'c2000-actions' }, [
				btn('保存并重拨', 'cbi-button-apply', function(ev) {
					var v = (apnInput.value || '').trim();
					if (!v) { notify('APN 不能为空', 'warning'); return; }
					return act('set-apn', [ v ], 'APN 已保存并重拨')(ev);
				}),
				btn('自动识别', 'cbi-button-action', act('detect', [], '已按 SIM 卡自动配置'))
			]),
			E('div', { 'class': 'c2000-hint' }, '移动 cmnet / 联通 3gnet / 电信 ctnet / 广电 cbnet，按 IMSI 自动识别。')
		]);

		var imeiCur = E('span', { style: 'font-weight:700;font-family:monospace' }, '—');
		var imeiIn = E('input', { 'class': 'cbi-input-text', style: 'width:100%', placeholder: '15 位新 IMEI' });
		var imeiHint = E('div', { 'class': 'c2000-hint' }, '');
		var imeiCard = card('改串号 (IMEI)', '#e67e22', [
			E('div', { 'class': 'c2000-kv' }, [ E('span', { 'class': 'k' }, '当前 IMEI'), imeiCur ]),
			E('div', { 'class': 'c2000-controls' }, [ field('新 IMEI', imeiIn, '100%') ]),
			E('div', { 'class': 'c2000-actions' }, [
				btn('写入并重启', 'cbi-button-reset', function(ev) {
					var v = (imeiIn.value || '').trim();
					if (!/^[0-9]{15}$/.test(v)) { notify('IMEI 必须是 15 位数字', 'warning'); return; }
					if (!luhnOk(v)) { notify('IMEI 校验位不正确（Luhn 校验失败）', 'warning'); return; }
					if (!confirm('将写入 IMEI ' + v + ' 并重启模块（约 40 秒），确认？')) return;
					var b = ev.currentTarget, old = b.textContent;
					b.disabled = true; b.textContent = '写入中…';
					return run('set-imei', [ v ]).then(function(s) {
						b.disabled = false; b.textContent = old;
						if (s.ok == 1) {
							notify('写入成功，当前 IMEI：' + s.now);
							imeiCur.textContent = s.now;
							refreshAll();
						} else {
							imeiHint.style.color = '#d93025';
							imeiHint.textContent = '模块返回：' + (s.resp || s.error || '');
							notify('写入被拒绝，详见下方模块原始响应', 'error');
						}
					}).catch(function(e) {
						b.disabled = false; b.textContent = old;
						notify('调用失败：' + e, 'error');
					});
				})
			]),
			imeiHint,
			E('div', { 'class': 'c2000-hint' }, '美格模块用 AT+LCTSN=1,7,"IMEI"。修改 IMEI 请自行确认合规性。')
		]);

		/* ---------- 填充 ---------- */
		function bars(n) {
			while (heroBars.firstChild) heroBars.removeChild(heroBars.firstChild);
			for (var i = 1; i <= 5; i++) {
				heroBars.appendChild(E('span', {
					style: 'display:inline-block;width:5px;height:' + (5 + i * 3) + 'px;border-radius:1px;background:' +
						(i <= n ? (n >= 4 ? '#1e8e5a' : n === 3 ? '#f39c12' : '#d93025') : '#e8eaed')
				}, ''));
			}
		}

		/* ---------- 流量：柱状图 + 明细表 ---------- */
		function drawFlowBars(rows, mode) {
			while (flowChartBox.firstChild) flowChartBox.removeChild(flowChartBox.firstChild);
			if (!rows || !rows.length) {
				flowChartBox.appendChild(E('div', { 'class': 'c2000-t', style: 'text-align:center;padding-top:30px' }, '暂无历史数据（跨天后自动归档）'));
				return;
			}
			var W = 600, H = 108, padB = 20, padT = 6;
			var max = 1;
			rows.forEach(function(r) { max = Math.max(max, Number(r[1]) || 0, Number(r[2]) || 0); });
			var slot = W / rows.length;
			var bw = Math.max(3, Math.min(18, slot * 0.32));
			var kids = [];
			rows.forEach(function(r, i) {
				var cx = slot * i + slot / 2;
				var rx = Number(r[1]) || 0, tx = Number(r[2]) || 0;
				var hrx = (rx / max) * (H - padB - padT);
				var htx = (tx / max) * (H - padB - padT);
				kids.push(svg('rect', { x: cx - bw - 1, y: H - padB - hrx, width: bw, height: Math.max(rx ? 1 : 0, hrx), fill: '#1a73e8', rx: 1.5 }));
				kids.push(svg('rect', { x: cx + 1, y: H - padB - htx, width: bw, height: Math.max(tx ? 1 : 0, htx), fill: '#e8912a', rx: 1.5 }));
				if (rows.length <= 14 || i % Math.ceil(rows.length / 12) === 0) {
					var lab = mode === 'month' ? String(r[0]).slice(4) + '月' : String(r[0]).slice(5);
					kids.push(svgText(cx, H - 6, lab, 9, 400, '#9aa0a6'));
				}
			});
			flowChartBox.appendChild(svg('svg', {
				viewBox: '0 0 ' + W + ' ' + H, preserveAspectRatio: 'none',
				style: 'width:100%;height:96px'
			}, kids));
		}

		function renderFlow() {
			if (!flowData) return;
			var on = flowMode === 'month' ? btnMonth : btnDay;
			var off = flowMode === 'month' ? btnDay : btnMonth;
			on.className = 'btn cbi-button cbi-button-action';
			off.className = 'btn cbi-button cbi-button-neutral';

			if (flowData.today_rx !== undefined) {
				todayDown.textContent = fmtBytes(flowData.today_rx);
				todayUp.textContent = fmtBytes(flowData.today_tx);
			}
			var all = flowMode === 'month' ? (flowData.months || []) : (flowData.days || []);
			/* 最多画最近 30 根柱，明细表显示最近 12 条 */
			var chartRows = all.length > 30 ? all.slice(-30) : all;
			drawFlowBars(chartRows, flowMode);

			while (flowTableBox.firstChild) flowTableBox.removeChild(flowTableBox.firstChild);
			if (!all.length) {
				flowTableBox.appendChild(E('div', { 'class': 'c2000-t', style: 'text-align:center;padding:8px' }, '暂无记录'));
				return;
			}
			var tbl = E('table', { 'class': 'c2000-tbl' });
			tbl.appendChild(E('thead', {}, [ E('tr', {}, [
				E('th', {}, flowMode === 'month' ? '月份' : '日期'),
				E('th', {}, '↓ 下载'),
				E('th', {}, '↑ 上传')
			]) ]));
			var tbody = E('tbody');
			all.slice(-12).reverse().forEach(function(r) {
				tbody.appendChild(E('tr', {}, [
					E('td', {}, String(r[0])),
					E('td', {}, fmtBytes(r[1])),
					E('td', {}, fmtBytes(r[2]))
				]));
			});
			tbl.appendChild(tbody);
			flowTableBox.appendChild(tbl);
		}

		function loadTraffic() {
			return safeRun('traffic').then(function(s) {
				if (!s || s.error) return;
				flowData = s;
				renderFlow();
			});
		}

		function fill(s) {
			if (!s || s.error) return;

			var connected = (s.data === 'connected');
			badge.textContent = connected ? '已连接' : '未连接';
			badge.style.background = connected ? '#e6f4ea' : '#fce8e6';
			badge.style.color = connected ? '#1e8e5a' : '#d93025';
			badge.className = 'c2000-badge';

			if (s.carrier !== undefined) heroCarrier.textContent = s.carrier || '未识别';
			if (s.ip !== undefined) heroIp.textContent = s.ip || '未分配';
			var dEl = document.getElementById('c2-data');
			if (dEl) dEl.textContent = connected ? '已连接' : (s.data || '未连接');

			if (s.rsrp !== undefined) bars(
				s.rsrp >= -80 ? 5 : s.rsrp >= -90 ? 4 : s.rsrp >= -100 ? 3 : s.rsrp >= -110 ? 2 : 1);

			setIf('运营商', s.carrier);
			setIf('接入方式', s.nettype ? s.nettype.toUpperCase() + ' / LTE' : undefined);
			setIf('SIM 状态', s.simstate);
			setIf('数据连接', connected ? '已连接' : (s.data || '未连接'));

			setIf('模块型号', s.model);
			setIf('固件版本', s.firmware);
			setIf('IMEI', s.imei);
			setIf('IMSI', s.imsi);
			setIf('本机号码', s.msisdn);

			/* PDP 类型：ipv4v6 -> V4/V6，默认即双栈 */
			if (s.pdptype !== undefined) {
				var p = String(s.pdptype).toLowerCase();
				pdpVal.textContent = (p === 'ipv4v6' || p === 'v4v6') ? 'V4/V6'
					: (p === 'ipv6' || p === 'v6') ? 'V6'
					: (p === 'ipv4' || p === 'ip' || p === 'v4') ? 'V4'
					: s.pdptype;
			}

			setIf('IPv4 地址', s.ip);
			setIf('网关', s.gw);
			setIf('子网掩码', s.netmask);
			setIf('DNS1', s.dns1);
			setIf('DNS2', s.dns2);

			/* IPv6：有全球地址才显示 V6 切换按钮 */
			setIf('IPv6 地址', s.ip6);
			setIf('IPv6 网关', s.gw6);
			setIf('LAN IPv6 前缀', s.lan6);
			setIf('IPv6 DNS', s.dns6);
			if (s.ip6 !== undefined) {
				var has6 = !!(s.ip6 && String(s.ip6).length);
				netTabs.style.display = has6 ? 'inline-flex' : 'none';
				if (!has6 && netMode === 'v6') setNetMode('v4');
			}

			setIf('当前 APN', s.apn);

			setGauge('rsrp', s.rsrp);
			setGauge('rsrq', s.rsrq);
			setGauge('snr', s.snr);

			setIf('频段 / 频点', (s.band !== undefined && s.channel !== undefined)
				? ('B' + s.band + ' / ' + s.channel) : undefined);
			setIf('频率 / 双工', (s.freq !== undefined && s.duplex !== undefined)
				? (s.freq + ' MHz / ' + s.duplex) : undefined);
			setIf('PCI', s.pci);
			setIf('RSSI', s.rssi !== undefined ? s.rssi + ' dBm' : undefined);
			setIf('TAC', s.tac);
			setIf('Cell ID', s.cellid);
			setIf('eNodeB', s.enodeb);
			setIf('注册 / 漫游', s.registration ? (s.registration + ' / ' + (s.roaming === 'true' ? '漫游' : '非漫游')) : undefined);
			setIf('连接时长', fmtDur(s.uptime));

			/* 当前小区接入锁频建议下拉（小区卡片已移除，仅需同步下拉数据） */
			if (s.channel !== undefined) curEarfcn = s.channel;
			if (s.pci !== undefined) curPci = s.pci;
			if (s.band !== undefined) curBand = s.band;
			refreshSuggest(bandSel.value);

			if (s.rx !== undefined && s.tx !== undefined) {
				var rx = Number(s.rx) || 0, tx = Number(s.tx) || 0;
				var dr = (lastRx === null ? null : (rx - lastRx) / 5);
				var dt = (lastTx === null ? null : (tx - lastTx) / 5);
				lastRx = rx; lastTx = tx;
				if (dr !== null) {
					rateDown.textContent = fmtRate(dr);
					rateUp.textContent = fmtRate(dt);
					push(histRx, Math.max(0, dr));
					push(histTx, Math.max(0, dt));
					drawChart(chRate, [ histRx, histTx ]);
				}
				usedTxt.textContent = '↓ ' + fmtBytes(rx) + '　↑ ' + fmtBytes(tx);
				/* 以 1GB 为刻度展示进度，仅作视觉参考 */
				usedBar.style.width = clamp(rx / 1073741824 * 100, 1, 100).toFixed(1) + '%';
			}

			if (s.rsrp !== undefined) push(histRsrp, num(s.rsrp) || 0);
			if (s.rsrq !== undefined) push(histRsrq, num(s.rsrq) || 0);
			if (s.snr !== undefined) push(histSnr, num(s.snr) || 0);
			drawChart(chSig, [ histRsrp, histRsrq, histSnr ]);

			if (s.defdev !== undefined) {
				defdev.textContent = s.defdev === 'wwan0' ? '4G（无线）'
					: s.defdev === 'eth0.1' ? 'WAN（有线）' : s.defdev;
			}
			if (s.wanup !== undefined)
				wanInfo.textContent = s.wanup == 1 ? ('已连接 ' + (s.wanip || '') + ' · metric ' + s.metricwan)
					: ('未连接 · metric ' + s.metricwan);
			if (s.metric4g !== undefined && s.metricwan !== undefined) {
				var m4 = parseInt(s.metric4g), mw = parseInt(s.metricwan);
				if (!isNaN(m4) && !isNaN(mw)) sel.value = (mw < m4) ? 'wan' : '4g';
			}

			var apnCur = F['当前 APN'];
			if (s.apn && document.activeElement !== apnInput) apnInput.value = s.apn;

			if (s.imei) imeiCur.textContent = s.imei;

			if (s.selfheal !== undefined) {
				var on = (s.selfheal == 1);
				shBtn.textContent = on ? '已启用（点击关闭）' : '已关闭（点击启用）';
				shBtn.className = 'btn cbi-button ' + (on ? 'cbi-button-positive' : 'cbi-button-neutral');
				shBtn.onclick = act('selfheal', [ on ? 'off' : 'on' ], '自愈已' + (on ? '关闭' : '启用'));
			}
			if (s.led !== undefined) {
				var lit = (s.led == 1);
				ledBtn.textContent = lit ? '当前亮（点击关闭）' : '当前灭（点击点亮）';
				ledBtn.className = 'btn cbi-button ' + (lit ? 'cbi-button-positive' : 'cbi-button-neutral');
				ledBtn.onclick = act('led', [ lit ? 'off' : 'on' ], '指示灯已' + (lit ? '关闭' : '点亮'));
			}
		}

		function refreshAll() { return safeRun('info').then(fill); }

		var rows = [
			heroCard,
			flowCard, failCard, opCard,
			lockCard, apnCard, imeiCard,
			rateChartCard, sigChartCard
		];
		var root = E('div', { 'class': 'c2000-root' }, [ style ]);
		var grid = E('div', { 'class': 'c2000-grid' });
		rows.forEach(function(r) { grid.appendChild(r); });
		root.appendChild(grid);

		/* 骨架已经渲染完，这里立刻拉一次真实数据填入；
		 * status 每 5 秒轮询，流量（traffic）每 30 秒拉一次即可，
		 * 避免后端过于频繁地滚动状态文件。 */
		refreshAll();
		loadTraffic();
		poll.add(function() { return safeRun('status').then(fill); }, 5);
		poll.add(function() { return loadTraffic(); }, 30);

		return root;
	},

	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});

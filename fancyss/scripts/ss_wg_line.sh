#!/bin/sh

# fancyss fork doge.14.x — WG 线路（内核 WireGuard）+ Mode 级「IP 层分流」
# 由 ssconfig.sh source；依赖 ss_base.sh（echo_date / run5）、ss_node_common.sh（fss_b64_decode）
# 与 ssconfig.sh 自身的 __split_mode_port_by_id / __split_rule_kind_by_id（调用时已定义）。
#
# 为什么要有 IP 层分流：分流路径下 LAN 的 TCP 全部先经 TPROXY 进 xray，握手由 xray 在本机代答，
# 客户端 tcping 永远只量到路由器。开了「IP 层分流」的 Mode 把整条规则链下沉到 iptables：
#   - 直连          → 不进 xray，握手由目标应答（真实「用户→目标」延迟）
#   - WG 线路       → 打 fwmark 走策略路由进内核 WG 接口（真实「用户→WG→目标」延迟）
#   - 代理/屏蔽     → 仍 TPROXY 交 xray（xray 规则与 IP 层同序，结果一致）
# 域名类规则靠 dnsmasq 在解析时把结果 IP 写进 ipset（ipset=/域名/集合），故只对 DNS 经过路由器的
# 设备生效；设备用 DoH 等绕过路由器 DNS 时，该设备的域名规则在 IP 层不命中、落到后续规则/兜底。
# 未开 IP 层分流的 Mode 行为不变；其中的 WG 动作走 xray out_wg_<id>（freedom + sockopt.mark）。
#
# dbus 契约（详见 doc/implementation/split-routing-implementation.md §6.3 D45）：
#   ss_wg_line_<id>_name          WG 线路显示名（id 1~255）
#   ss_wg_line_<id>_conf          base64(wg-quick 格式配置全文)
#   ss_wg_line_<id>_u2r           "1" = 经 udp2raw 伪装成 TCP 发出（线路对 UDP 限速时用，详见下面 udp2raw 一节）
#   ss_wg_line_<id>_u2r_server    udp2raw 服务端「主机:端口」
#   ss_wg_line_<id>_u2r_key       base64(udp2raw 密码)
#   ss_wg_line_<id>_u2r_mode / _cipher / _auth   伪装模式 / 加密 / 校验（空 = udp2raw 默认 faketcp / aes128cbc / md5）
#   ss_wg_line_<id>_u2r_extra     额外 udp2raw 选项（空格分隔，可空）
#   ss_split_mode_<m>_ip_layer    "1" = 该 Mode 走 IP 层分流
#   Mode 动作编码新增 wg:<id>

FSS_WG_RUN_DIR="/tmp/fss_wg"
FSS_WG_IF_PREFIX="fsswg"
# 线路 id → fwmark (id << 22)，mask 0x3fc00000（第 22~29 位）/ 路由表 320+id / ip rule pref 8100+id。
# 避开 TPROXY / 固件 QoS 的低 3 位（0x07），以及自适应 QoS 的 app/类别/标志位（0xc03fffff）。
FSS_WG_MARK_MASK="0x3fc00000"
FSS_WG_TABLE_BASE=320
FSS_WG_PREF_BASE=8100
# udp2raw：WG 的 UDP 包发往本机 udp2raw 客户端 127.0.0.1:(14000+id)，伪装成 TCP 报文发给服务端
FSS_WG_U2R_PORT_BASE=14000
FSS_WG_U2R_BIN="/koolshare/bin/udp2raw"
# 伪装后每个包多出几十字节（伪 TCP 头 + udp2raw 头 + 加密填充 + 校验），udp2raw 对超过 1375 字节的
# UDP 包逐包告警；WG 包 = MTU + 32，MTU 1320 留出 PPPoE（1492）的余量
FSS_WG_U2R_MTU=1320
FSS_IPL_DNSMASQ_CONF="/tmp/fss_iplayer_dnsmasq.conf"
FSS_IPL_DNSMASQ_LINK="/jffs/configs/dnsmasq.d/fss_iplayer.conf"
FSS_IPL_RULES_DIR="/koolshare/ss/rules_user"
# 域名没能完整交给 dnsmasq 的规则 id（超上限），fss_iplayer_prepare 写、fss_iplayer_ensure_mode 读
#（防火墙重载走 start_nat 不会重跑 prepare，所以落文件而不是放变量）
FSS_IPL_INCOMPLETE_FILE="/tmp/fss_iplayer_incomplete.txt"
# 「域名 集合」对，prepare 末尾聚合成 dnsmasq ipset= 行
FSS_IPL_PAIRS_FILE="/tmp/fss_iplayer_pairs.txt"
# 上次完整启动时准备好的 Mode / 规则（"mode <id>" / "rule <id>"）。防火墙重载只重建 iptables，
# 集合与 dnsmasq 配置仍是上次启动的；Mode 改了没重启时按这份清单判断能不能放心走 IP 层。
FSS_IPL_PREPARED_FILE="/tmp/fss_iplayer_prepared.txt"
# 集合容量：规则文件最多 100 万行（ss_split_rule_save.sh MAX_LINES），默认 65536 会装满后静默丢条目
FSS_IPL_SET_OPTS="hashsize 1024 maxelem 1048576"
# 单条规则交给 dnsmasq 的域名上限：再大的表（如整份 chnlist）在 dnsmasq 里太吃内存，只按 IP 段匹配
FSS_IPL_MAX_DOMAINS=30000

# ---------------------------------------------------------------------------
# WG 线路
# ---------------------------------------------------------------------------

# 已配置的 WG 线路 id（ss_wg_line_<id>_conf 非空，id 1~255）
fss_wg_line_ids() {
	dbus list ss_wg_line_ 2>/dev/null | awk -F'=' '{print $1}' \
		| awk -F'_' '$4 ~ /^[0-9]+$/ && $5 == "conf" && $4 >= 1 && $4 <= 255 {print $4}' | sort -nu
}

fss_wg_line_exists() {
	case "$1" in ''|*[!0-9]*) return 1 ;; esac
	[ "$1" -ge 1 ] && [ "$1" -le 255 ] || return 1
	[ -n "$(dbus get ss_wg_line_$1_conf 2>/dev/null)" ]
}

fss_wg_mark() {
	printf '0x%x' $(($1 * 4194304))
}

# fail-closed 兜底（幂等）：策略路由规则 + 路由表里一条 blackhole。线路没起来、中途掉线、或配置了
# 但还没重启插件时，走这条线路的流量被丢弃，而不是悄悄漏到宽带直连（不暴露真实出口 IP）。
__fss_wg_ensure_failclosed() {
	local id="$1"
	local tbl=$((FSS_WG_TABLE_BASE + id))
	local pref=$((FSS_WG_PREF_BASE + id))
	if ! ip rule show 2>/dev/null | grep -q "^${pref}:.*fwmark $(fss_wg_mark "${id}")/${FSS_WG_MARK_MASK} lookup ${tbl}[[:space:]]*$"; then
		ip rule add fwmark "$(fss_wg_mark "${id}")/${FSS_WG_MARK_MASK}" table "${tbl}" pref "${pref}"
	fi
	ip route replace blackhole default metric 4096 table "${tbl}"
}

# wg-quick 配置 → wg(8) 可读配置（剥掉 Address/DNS/MTU 等 wg-quick 专有键，FwMark 也剥，
# 免得用户配置的 mark 撞上本插件的策略路由）。Endpoint 换成占位符，解析后再回填。
# 用法：__fss_wg_parse_conf <raw> <wg_out> <meta_out>
__fss_wg_parse_conf() {
	awk -v wgout="$2" -v metaout="$3" '
		function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
		{ sub(/\r$/, ""); sub(/[ \t]*#.*$/, "") }
		/^[ \t]*;/ { next }
		/^[ \t]*$/ { next }
		/^[ \t]*\[/ { sec = tolower(trim($0)); print trim($0) > wgout; next }
		{
			eq = index($0, "=")
			if (!eq) next
			k = trim(substr($0, 1, eq - 1)); v = trim(substr($0, eq + 1)); lk = tolower(k)
			if (sec == "[interface]") {
				if (lk == "address") { addr = (addr == "" ? v : addr "," v); next }
				if (lk == "mtu") { mtu = v; next }
				if (lk == "dns" || lk == "table" || lk == "preup" || lk == "postup" || lk == "predown" || lk == "postdown" || lk == "saveconfig" || lk == "fwmark") next
			}
			if (sec == "[peer]" && lk == "endpoint") {
				epn++
				print "Endpoint = __FSS_EP" epn "__" > wgout
				print "EP" epn "=" v > metaout
				next
			}
			print k " = " v > wgout
		}
		END {
			gsub(/[ \t]/, "", addr)
			print "ADDR=" addr > metaout
			print "MTU=" mtu > metaout
			print "EPN=" (epn + 0) > metaout
		}
	' "$1"
}

# ---------------------------------------------------------------------------
# udp2raw 伪装：线路对 UDP 限速 / QoS 时，把 WG 的 UDP 包伪装成 TCP 报文发出。
#   路由器 WG ──UDP──> 127.0.0.1:(14000+id) 本机 udp2raw 客户端 ──伪 TCP──> udp2raw 服务端 ──UDP──> WG 服务端
# 伪 TCP 只是报文长得像 TCP（有握手和序号），没有重传 / 拥塞控制，丢包照常交给里面的 WG 和内层 TCP
# 处理，不会出现「TCP 里套 TCP」的反复重传；也不经过 xray，与当前主节点是什么协议无关。
# 服务端由用户自己部署，伪装模式 / 加密 / 校验 / 密码必须与服务端一致。
# ---------------------------------------------------------------------------

fss_wg_u2r_enabled() {
	[ "$(dbus get ss_wg_line_$1_u2r 2>/dev/null)" = "1" ]
}

fss_wg_u2r_port() {
	echo $((FSS_WG_U2R_PORT_BASE + $1))
}

# 服务端「主机:端口」（只接受 IPv4 / 主机名）
fss_wg_u2r_server() {
	local t=$(dbus get ss_wg_line_$1_u2r_server 2>/dev/null)
	local h="${t%:*}" p="${t##*:}"
	[ -n "${t}" ] && [ "${h}" != "${t}" ] || return 1
	# 整串匹配（grep 按行匹配，夹带换行的值会混过去）
	case "${h}" in ''|*[!A-Za-z0-9.-]*) return 1 ;; esac
	case "${p}" in ''|0*|*[!0-9]*) return 1 ;; esac
	[ "${p}" -ge 1 ] && [ "${p}" -le 65535 ] || return 1
	echo "${h}:${p}"
}

# 伪装模式 / 加密 / 校验。空值用 udp2raw 自己的默认值（服务端只配了 -k 时也能对上）；
# 不认识的值保存时已拒收，这里只会遇到被手改坏的数据，返回失败
__fss_wg_u2r_opt() {
	local v=$(dbus get ss_wg_line_$1_u2r_$2 2>/dev/null)
	case "$2:${v}" in
	mode:) echo "faketcp" ;;
	cipher:) echo "aes128cbc" ;;
	auth:) echo "md5" ;;
	mode:faketcp|mode:easy-faketcp|mode:udp|mode:icmp) echo "${v}" ;;
	cipher:aes128cbc|cipher:aes128cfb|cipher:xor|cipher:none) echo "${v}" ;;
	auth:md5|auth:hmac_sha1|auth:crc32|auth:simple|auth:none) echo "${v}" ;;
	*) return 1 ;;
	esac
}

# 额外参数（空格分隔，如「--fix-gro --seq-mode 4」）→ 配置文件行：每个以 - 开头的词起一行，其后的词是它的值。
# 本插件自己设置的选项不许覆盖。与 ss_wg_line_save.sh / 前端校验口径一致
__fss_wg_u2r_extra_lines() {
	local e=$(dbus get ss_wg_line_$1_u2r_extra 2>/dev/null)
	[ -n "${e}" ] || return 0
	[ -z "$(printf '%s' "${e}" | tr -d 'A-Za-z0-9 ._:/,-')" ] || return 1
	printf '%s\n' "${e}" | awk '
		{
			for (i = 1; i <= NF; i++) {
				if ($i ~ /^-/) {
					if ($i ~ /^(-c|-s|-l|-r|-k|--key|-a|--auto-rule|-g|--gen-rule|--gen-add|--keep-rule|--clear|--conf-file|--raw-mode|--cipher-mode|--auth-mode|--log-level|--fifo|-h|--help)$/) { bad = 1; exit }
					if (cur != "") print cur
					cur = $i
				} else {
					if (cur == "") { bad = 1; exit }
					cur = cur " " $i
				}
			}
		}
		END { if (bad) exit 1; if (cur != "") print cur }'
}

# 写客户端配置文件（密码不出现在进程列表里，也不经过 shell 转义）。
# 返回 1 = 密码为空 / 损坏，2 = 额外参数不合法，3 = 模式 / 加密 / 校验值不认识
__fss_wg_u2r_prepare() {
	local id="$1" remote="$2" conf="${FSS_WG_RUN_DIR}/u2r_$1.conf"
	local kb=$(dbus get ss_wg_line_${id}_u2r_key 2>/dev/null) key="" extra="" mode="" cipher="" auth=""
	# busybox base64 -d 遇到非字母表字符会死循环，解码前先查
	printf '%s' "${kb}" | grep -qE '^[A-Za-z0-9+/]+=*$' || return 1
	key=$(fss_b64_decode "${kb}")
	[ -n "${key}" ] || return 1
	[ "$(printf '%s' "${key}" | tr -cd '\r\n' | wc -c)" -eq 0 ] || return 1
	extra=$(__fss_wg_u2r_extra_lines "${id}") || return 2
	mode=$(__fss_wg_u2r_opt "${id}" mode) || return 3
	cipher=$(__fss_wg_u2r_opt "${id}" cipher) || return 3
	auth=$(__fss_wg_u2r_opt "${id}" auth) || return 3
	rm -f "${conf}"
	(
		umask 077
		{
			echo "-c"
			echo "-l 127.0.0.1:$(fss_wg_u2r_port "${id}")"
			echo "-r ${remote}"
			printf '%s %s\n' "-k" "${key}"
			echo "--raw-mode ${mode}"
			echo "--cipher-mode ${cipher}"
			echo "--auth-mode ${auth}"
			# 不用 udp2raw 自带的 -a / --keep-rule 管 iptables：它的补规则线程在退出时会卡住，规则删不掉、
			# 越积越多（实测）。拦截规则由 __fss_wg_u2r_iptables 维护
			# 开机时网络还没起来也不退出，等网络就绪
			echo "--retry-on-error"
			echo "--log-level 4"
			echo "--disable-color"
			[ -n "${extra}" ] && printf '%s\n' "${extra}"
		} > "${conf}"
	)
	[ -s "${conf}" ]
}

# udp2raw 收到的服务端伪 TCP 报文（udp / icmp 模式同理）在内核看来没有对应的连接，内核会回 RST /
# 端口不可达把连接打断。udp2raw 用原始套接字收包、在 iptables 之前就拿到了，所以在 INPUT 丢掉这些包
# 不影响它。每条线路的匹配条件在 u2r_<id>.match，这里整体重建（幂等）；防火墙重载时 fss_wg_load_iptables 也调
__fss_wg_u2r_iptables() {
	iptables -N FSS_WG_U2R >/dev/null 2>&1
	iptables -F FSS_WG_U2R
	local f="" m=""
	for f in "${FSS_WG_RUN_DIR}"/u2r_*.match; do
		[ -f "${f}" ] || continue
		m=$(cat "${f}")
		# m 只含校验过的 IP / 端口，按词展开
		iptables -A FSS_WG_U2R ${m} -j DROP
	done
	iptables -C INPUT -j FSS_WG_U2R >/dev/null 2>&1 || iptables -I INPUT -j FSS_WG_U2R
}

__fss_wg_u2r_iptables_flush() {
	while iptables -D INPUT -j FSS_WG_U2R >/dev/null 2>&1; do :; done
	iptables -F FSS_WG_U2R >/dev/null 2>&1
	iptables -X FSS_WG_U2R >/dev/null 2>&1
}

# 启动 udp2raw（外套守护循环：每 2 秒查一次，进程退出 2 秒后重启；日志超过 512KB 时只留最后 128KB）
# 用法：__fss_wg_u2r_start <id> <服务端IP:端口> <伪装模式>
__fss_wg_u2r_start() {
	local id="$1" d="${FSS_WG_RUN_DIR}" ip="${2%:*}" port="${2##*:}"
	local sh="${d}/u2r_${id}.sh"
	case "$3" in
	udp) echo "-s ${ip} -p udp --sport ${port}" ;;
	icmp) echo "-s ${ip} -p icmp --icmp-type 0" ;;
	*) echo "-s ${ip} -p tcp --sport ${port}" ;;
	esac > "${d}/u2r_${id}.match"
	__fss_wg_u2r_iptables
	touch "${d}/u2r_${id}.run"
	: > "${d}/u2r_${id}.log"
	cat > "${sh}" <<-EOF
		#!/bin/sh
		R="${d}/u2r_${id}.run"; C="${d}/u2r_${id}.conf"; L="${d}/u2r_${id}.log"
		while [ -f "\$R" ]; do
			${FSS_WG_U2R_BIN} --conf-file "\$C" >>"\$L" 2>&1 &
			c=\$!; n=0
			while kill -0 \$c 2>/dev/null; do
				sleep 2
				if [ ! -f "\$R" ]; then kill \$c 2>/dev/null; exit 0; fi
				n=\$((n + 1))
				if [ \$((n % 15)) -eq 0 ] && [ "\$(wc -c < "\$L" 2>/dev/null)" -gt 524288 ] 2>/dev/null; then
					tail -c 131072 "\$L" > "\$L.t" && cat "\$L.t" > "\$L"
					rm -f "\$L.t"
				fi
			done
			[ -f "\$R" ] || exit 0
			echo "\$(date '+%Y/%m/%d %H:%M:%S') [fancyss] udp2raw 已退出，2 秒后重启" >> "\$L"
			sleep 2
		done
	EOF
	chmod 755 "${sh}"
	run_bg "${sh}"
}

# 等 udp2raw 与服务端握手完成（日志出现 client_ready），最多约 4 秒
__fss_wg_u2r_ready() {
	local log="${FSS_WG_RUN_DIR}/u2r_$1.log" i=0
	while [ "${i}" -lt 8 ]; do
		grep -q "to client_ready" "${log}" 2>/dev/null && return 0
		usleep 500000
		i=$((i + 1))
	done
	return 1
}

# 停掉本插件起的全部 udp2raw：先停守护循环，再 TERM 进程，2 秒还没退的强杀；最后删掉拦截规则
__fss_wg_u2r_stop_all() {
	local pat="${FSS_WG_U2R_BIN} --conf-file ${FSS_WG_RUN_DIR}/u2r_" p="" i=0
	rm -f "${FSS_WG_RUN_DIR}"/u2r_*.run "${FSS_WG_RUN_DIR}"/u2r_*.match 2>/dev/null
	__fss_wg_u2r_iptables_flush
	for p in $(ps w | grep -E "${FSS_WG_RUN_DIR}/u2r_[0-9]+\.sh" | grep -v grep | awk '{print $1}'); do
		kill "${p}" 2>/dev/null
	done
	for p in $(ps w | grep -F "${pat}" | grep -v grep | awk '{print $1}'); do
		kill "${p}" 2>/dev/null
	done
	while [ "${i}" -lt 20 ] && ps w | grep -F "${pat}" | grep -vq grep; do
		usleep 100000
		i=$((i + 1))
	done
	for p in $(ps w | grep -F "${pat}" | grep -v grep | awk '{print $1}'); do
		kill -9 "${p}" 2>/dev/null
	done
}

# Endpoint 主机名 → IPv4。直连国内公共 DNS 解析，不依赖本机 DNS / 代理链路是否就绪；
# 都失败再问本机 dnsmasq。
__fss_wg_resolve_v4() {
	local h="$1" ip="" _dns=""
	if printf '%s' "${h}" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
		echo "${h}"
		return 0
	fi
	for _dns in 223.5.5.5 119.29.29.29 127.0.0.1; do
		ip=$(run5 dnsclient -p 53 -t 2 -i 1 @${_dns} "${h}" 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | head -n1)
		if [ -n "${ip}" ]; then
			echo "${ip}"
			return 0
		fi
	done
	return 1
}

__fss_wg_start_line() {
	local id="$1"
	local ifn="${FSS_WG_IF_PREFIX}${id}"
	local tbl=$((FSS_WG_TABLE_BASE + id))
	local pref=$((FSS_WG_PREF_BASE + id))
	local name=$(dbus get ss_wg_line_${id}_name 2>/dev/null)
	local raw="${FSS_WG_RUN_DIR}/${id}.raw"
	local wgconf="${FSS_WG_RUN_DIR}/${id}.conf"
	local meta="${FSS_WG_RUN_DIR}/${id}.meta"
	local tag="WG 线路 #${id}(${name:-未命名})"

	# 先装 fail-closed 兜底，后面任何一步失败都不会漏到直连
	__fss_wg_ensure_failclosed "${id}"

	local b64=$(dbus get ss_wg_line_${id}_conf 2>/dev/null)
	# busybox base64 -d 遇到非字母表字符会死循环（卡住整个启动），解码前先查
	if ! printf '%s' "${b64}" | grep -qE '^[A-Za-z0-9+/]*=*$'; then
		echo_date "❌ ${tag}: 配置数据损坏（非 base64），未启动（走该线路的流量将被丢弃）"
		return 1
	fi
	fss_b64_decode "${b64}" | tr -d '\r' > "${raw}"
	rm -f "${wgconf}" "${meta}"
	__fss_wg_parse_conf "${raw}" "${wgconf}" "${meta}"
	if ! grep -qi '^PrivateKey' "${wgconf}" 2>/dev/null || ! grep -qi '^PublicKey' "${wgconf}" 2>/dev/null; then
		echo_date "❌ ${tag}: 配置缺少 PrivateKey 或 PublicKey，未启动（走该线路的流量将被丢弃）"
		return 1
	fi
	local addr=$(sed -n 's/^ADDR=//p' "${meta}")
	local mtu=$(sed -n 's/^MTU=//p' "${meta}")
	local epn=$(sed -n 's/^EPN=//p' "${meta}")
	if [ -z "${addr}" ]; then
		echo_date "❌ ${tag}: 配置缺少 [Interface] Address，未启动（走该线路的流量将被丢弃）"
		return 1
	fi

	local u2r="" u2r_srv="" u2r_remote="" vinfo=""
	if fss_wg_u2r_enabled "${id}"; then
		u2r=1
		# 一个 udp2raw 本地端口只对应一个服务端：Endpoint 换成本机 udp2raw，原地址不再解析（下面的循环跳过）
		if [ "${epn:-0}" != "1" ] || [ "$(grep -ci '^\[Peer\]' "${wgconf}")" != "1" ]; then
			echo_date "❌ ${tag}: 启用 udp2raw 时，配置里只能有一个带 Endpoint 的 [Peer]，未启动（走该线路的流量将被丢弃）"
			return 1
		fi
		if [ ! -x "${FSS_WG_U2R_BIN}" ]; then
			echo_date "❌ ${tag}: 没有找到 udp2raw 程序（${FSS_WG_U2R_BIN}），未启动（走该线路的流量将被丢弃）"
			return 1
		fi
		u2r_srv=$(fss_wg_u2r_server "${id}")
		if [ -z "${u2r_srv}" ]; then
			echo_date "❌ ${tag}: udp2raw 服务端地址格式错误（应为 主机:端口），未启动（走该线路的流量将被丢弃）"
			return 1
		fi
		local u2r_ip=$(__fss_wg_resolve_v4 "${u2r_srv%:*}")
		if [ -z "${u2r_ip}" ]; then
			echo_date "❌ ${tag}: udp2raw 服务端 ${u2r_srv%:*} 解析失败，未启动（走该线路的流量将被丢弃）"
			return 1
		fi
		u2r_remote="${u2r_ip}:${u2r_srv##*:}"
		__fss_wg_u2r_prepare "${id}" "${u2r_remote}"
		case "$?" in
		0) : ;;
		2)
			echo_date "❌ ${tag}: udp2raw 额外参数不合法（只能是 udp2raw 选项，且不能覆盖插件自己设置的选项），未启动（走该线路的流量将被丢弃）"
			return 1
			;;
		3)
			echo_date "❌ ${tag}: udp2raw 伪装模式 / 加密 / 校验的值无效，请重新编辑线路，未启动（走该线路的流量将被丢弃）"
			return 1
			;;
		*)
			echo_date "❌ ${tag}: udp2raw 密码为空或数据损坏，未启动（走该线路的流量将被丢弃）"
			return 1
			;;
		esac
		sed -i "s|__FSS_EP1__|127.0.0.1:$(fss_wg_u2r_port "${id}")|" "${wgconf}"
		# udp2raw 本地的 UDP 会话空闲久了会被回收；没配保活就补一个
		if ! grep -qi '^PersistentKeepalive' "${wgconf}"; then
			awk '{ print } tolower($0) == "[peer]" { print "PersistentKeepalive = 25" }' "${wgconf}" > "${wgconf}.tmp" && mv -f "${wgconf}.tmp" "${wgconf}"
		fi
		case "${mtu}" in *[!0-9]*) mtu="" ;; esac
		if [ -z "${mtu}" ] || [ "${mtu}" -gt "${FSS_WG_U2R_MTU}" ]; then
			[ -n "${mtu}" ] && echo_date "ℹ️ ${tag}: 经 udp2raw 后每个包要多占几十字节，MTU ${mtu} 自动降到 ${FSS_WG_U2R_MTU}（配置里写更小的值会照用）"
			mtu="${FSS_WG_U2R_MTU}"
		fi
		vinfo=", 经 udp2raw → ${u2r_srv}"
		[ "${u2r_ip}" != "${u2r_srv%:*}" ] && vinfo="${vinfo}(${u2r_ip})"
		vinfo="${vinfo} $(__fss_wg_u2r_opt "${id}" mode)/$(__fss_wg_u2r_opt "${id}" cipher)/$(__fss_wg_u2r_opt "${id}" auth)"
		epn=0
	fi

	local i=1 ep="" host="" port="" rip=""
	while [ "${i}" -le "${epn:-0}" ]; do
		ep=$(sed -n "s/^EP${i}=//p" "${meta}")
		port="${ep##*:}"
		case "${port}" in
		''|*[!0-9]*) port=0 ;;
		esac
		if [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
			echo_date "❌ ${tag}: Endpoint 格式错误「${ep}」（应为 主机:端口），未启动"
			return 1
		fi
		case "${ep}" in
		\[*)
			# IPv6 字面量 [addr]:port 原样交给 wg
			if ! printf '%s' "${ep}" | grep -Eq '^\[[0-9A-Fa-f:.]+\]:[0-9]+$'; then
				echo_date "❌ ${tag}: Endpoint 格式错误「${ep}」，未启动"
				return 1
			fi
			rip="${ep}"
			;;
		*:*)
			host="${ep%:*}"
			if ! printf '%s' "${host}" | grep -Eq '^[A-Za-z0-9.-]+$'; then
				echo_date "❌ ${tag}: Endpoint 主机名含非法字符「${host}」，未启动"
				return 1
			fi
			rip=$(__fss_wg_resolve_v4 "${host}")
			if [ -z "${rip}" ]; then
				echo_date "❌ ${tag}: Endpoint ${host} 解析失败，未启动（走该线路的流量将被丢弃）"
				return 1
			fi
			rip="${rip}:${port}"
			;;
		*)
			echo_date "❌ ${tag}: Endpoint 格式错误「${ep}」（应为 主机:端口），未启动"
			return 1
			;;
		esac
		sed -i "s|__FSS_EP${i}__|${rip}|" "${wgconf}"
		i=$((i + 1))
	done

	modprobe wireguard >/dev/null 2>&1
	ip link del "${ifn}" >/dev/null 2>&1
	if ! ip link add "${ifn}" type wireguard >/dev/null 2>&1; then
		echo_date "❌ ${tag}: 系统内核不支持 WireGuard（需 388 及以上固件），未启动"
		return 1
	fi
	if ! wg setconf "${ifn}" "${wgconf}" >"${FSS_WG_RUN_DIR}/${id}.err" 2>&1; then
		echo_date "❌ ${tag}: 写入 WireGuard 配置失败：$(head -n1 "${FSS_WG_RUN_DIR}/${id}.err")"
		ip link del "${ifn}" >/dev/null 2>&1
		return 1
	fi
	local a=""
	for a in $(echo "${addr}" | tr ',' ' '); do
		case "${a}" in
		*:*) ip -6 addr add "${a}" dev "${ifn}" >/dev/null 2>&1 ;;
		*) ip addr add "${a}" dev "${ifn}" >/dev/null 2>&1 ;;
		esac
	done
	ip link set "${ifn}" mtu "${mtu:-1420}" >/dev/null 2>&1
	if ! ip link set "${ifn}" up >/dev/null 2>&1; then
		echo_date "❌ ${tag}: 接口 ${ifn} 无法启用"
		ip link del "${ifn}" >/dev/null 2>&1
		return 1
	fi
	# 回程包从 WG 接口进来、源地址是公网目标；按主路由表反查不走 WG，严格反向路径过滤会把它丢掉
	echo 0 > /proc/sys/net/ipv4/conf/${ifn}/rp_filter 2>/dev/null
	ip route replace default dev "${ifn}" table "${tbl}"
	[ -n "${u2r}" ] && __fss_wg_u2r_start "${id}" "${u2r_remote}" "$(__fss_wg_u2r_opt "${id}" mode)"
	echo_date "✅ ${tag}: 已启动 (${ifn}, 地址 ${addr}, MTU ${mtu:-1420}${vinfo})"
	if [ -n "${u2r}" ]; then
		if __fss_wg_u2r_ready "${id}"; then
			echo_date "✅ ${tag}: udp2raw 已连上服务端 ${u2r_remote}"
		else
			echo_date "⚠️ ${tag}: udp2raw 暂未连上服务端 ${u2r_remote}（会一直自动重试）。请核对服务端是否在运行，以及地址 / 密码 / 伪装模式 / 加密 / 校验是否与服务端一致；日志 ${FSS_WG_RUN_DIR}/u2r_${id}.log"
		fi
	fi
	return 0
}

# 删除本插件建立的全部 WG 接口、策略路由规则与路由表
fss_wg_stop_all() {
	local ifn="" p=""
	__fss_wg_u2r_stop_all
	for ifn in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1 | grep -E "^${FSS_WG_IF_PREFIX}[0-9]+$"); do
		ip link del "${ifn}" >/dev/null 2>&1
	done
	# 只删本插件的规则：pref 在本插件区间、且查的是与 pref 配对的本插件路由表（320+id）。
	# 不误伤同区间的别家规则（如不带 pref 自动落位的 TPROXY 规则 fwmark 0x07 lookup 310）。
	local id=""
	for p in $(ip rule show 2>/dev/null | awk -v pb="${FSS_WG_PREF_BASE}" -v tb="${FSS_WG_TABLE_BASE}" '
		{ p = $1; sub(/:$/, "", p); p += 0; t = "" }
		{ for (i = 2; i < NF; i++) if ($i == "lookup") t = $(i + 1) }
		p > pb && p <= pb + 255 && t != "" && (t + 0) == tb + (p - pb) { print p }'); do
		id=$((p - FSS_WG_PREF_BASE))
		ip rule del pref "${p}" table $((FSS_WG_TABLE_BASE + id)) >/dev/null 2>&1
		ip route flush table $((FSS_WG_TABLE_BASE + id)) >/dev/null 2>&1
	done
	rm -rf "${FSS_WG_RUN_DIR}"
}

fss_wg_start_all() {
	fss_wg_stop_all
	local ids=$(fss_wg_line_ids)
	[ -n "${ids}" ] || return 0
	echo_date "------------------------- 启动 WG 线路 -------------------------"
	mkdir -p "${FSS_WG_RUN_DIR}"
	local id=""
	for id in ${ids}; do
		__fss_wg_start_line "${id}"
	done
	return 0
}

# WG 接口配套防火墙规则：出接口地址伪装 / TCP MSS 钳制 / 放行转发与回程。
# 用 fsswg+ 通配所有线路，规则数与线路数量无关。
fss_wg_load_iptables() {
	[ -n "$(fss_wg_line_ids)" ] || return 0
	local w="${FSS_WG_IF_PREFIX}+" _ifn=""
	# 固件重载防火墙（宽带重拨、改固件设置等）会把各接口 rp_filter 改回 1，WG 回包的源地址是公网目标，
	# 严格反向路径过滤会把它丢掉，线路就断到下次重启插件（实测）。这里随防火墙规则一起改回 0
	for _ifn in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1 | grep -E "^${FSS_WG_IF_PREFIX}[0-9]+$"); do
		echo 0 > /proc/sys/net/ipv4/conf/${_ifn}/rp_filter 2>/dev/null
	done
	# nat：LAN 源地址出 WG 前伪装成 WG 地址（对端只认 WG 地址回包）
	iptables -t nat -N FSS_WG_NAT >/dev/null 2>&1
	iptables -t nat -F FSS_WG_NAT
	iptables -t nat -A FSS_WG_NAT -o "${w}" -j MASQUERADE
	iptables -t nat -C POSTROUTING -j FSS_WG_NAT >/dev/null 2>&1 || iptables -t nat -I POSTROUTING -j FSS_WG_NAT
	iptables -t mangle -N FSS_WG_MSS >/dev/null 2>&1
	iptables -t mangle -F FSS_WG_MSS
	# mangle ①：博通 flow cache（硬件加速）学到一条连接后，会把后续包挪到快速通道转发，跳过地址伪装
	# 和「超 MTU 回 ICMP」——WG 服务端收到未伪装的局域网源地址直接丢弃。实测：上传开头 1~2 秒正常、
	# 加速接手后卡死或掉到很低；超过 MTU 的 ping 直接超时而不是回「需要分片」。与固件自家 VPN 的做法
	# 一致，给经过 WG 接口转发的包打 0x01/0x7，flow cache 就不加速这些流量（其它流量照常加速）。
	iptables -t mangle -A FSS_WG_MSS -o "${w}" -j MARK --set-xmark 0x01/0x7
	iptables -t mangle -A FSS_WG_MSS -i "${w}" -j MARK --set-xmark 0x01/0x7
	# mangle ②：WG 封装后 MTU 变小，不钳制 MSS 的话大包会卡住（网页转圈加载不完）。
	# 客户端 SYN 按隧道 MTU 钳制（管下载方向）；服务端 SYN-ACK 进来时按该线路 MTU 直接改小（管上传方向，
	# 客户端从一开始就不发超过隧道的包，不依赖 PMTU 探测——客户端防火墙拦 ICMP 时也不会卡）。
	iptables -t mangle -A FSS_WG_MSS -o "${w}" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
	iptables -t mangle -A FSS_WG_MSS -i "${w}" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
	local ifn="" mtu=""
	for ifn in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d'@' -f1 | grep -E "^${FSS_WG_IF_PREFIX}[0-9]+$"); do
		mtu=$(cat /sys/class/net/${ifn}/mtu 2>/dev/null)
		case "${mtu}" in ''|*[!0-9]*) continue ;; esac
		[ "${mtu}" -gt 576 ] || continue
		iptables -t mangle -A FSS_WG_MSS -i "${ifn}" -p tcp --tcp-flags SYN,RST SYN -m tcpmss --mss $((mtu - 39)):65535 -j TCPMSS --set-mss $((mtu - 40))
	done
	iptables -t mangle -C FORWARD -j FSS_WG_MSS >/dev/null 2>&1 || iptables -t mangle -I FORWARD -j FSS_WG_MSS
	# 清掉规则生效前已被加速的连接，让它们重新走慢速通道判定
	command -v fc >/dev/null 2>&1 && fc flush >/dev/null 2>&1
	# filter：放行 LAN→WG 转发与回程（部分固件 FORWARD 默认策略为 DROP）
	iptables -N FSS_WG_FWD >/dev/null 2>&1
	iptables -F FSS_WG_FWD
	iptables -A FSS_WG_FWD -i br+ -o "${w}" -j ACCEPT
	iptables -A FSS_WG_FWD -i "${w}" -o br+ -m state --state RELATED,ESTABLISHED -j ACCEPT
	iptables -C FORWARD -j FSS_WG_FWD >/dev/null 2>&1 || iptables -I FORWARD -j FSS_WG_FWD
	# INPUT：本机 xray 经 WG 出站（out_wg_*）的回包
	iptables -N FSS_WG_IN >/dev/null 2>&1
	iptables -F FSS_WG_IN
	iptables -A FSS_WG_IN -i "${w}" -m state --state RELATED,ESTABLISHED -j ACCEPT
	iptables -C INPUT -j FSS_WG_IN >/dev/null 2>&1 || iptables -I INPUT -j FSS_WG_IN
	# udp2raw 拦截规则（防火墙重载会清空 filter 表）
	ls "${FSS_WG_RUN_DIR}"/u2r_*.match >/dev/null 2>&1 && __fss_wg_u2r_iptables
}

fss_wg_flush_iptables() {
	while iptables -t nat -D POSTROUTING -j FSS_WG_NAT >/dev/null 2>&1; do :; done
	while iptables -t mangle -D FORWARD -j FSS_WG_MSS >/dev/null 2>&1; do :; done
	while iptables -D FORWARD -j FSS_WG_FWD >/dev/null 2>&1; do :; done
	while iptables -D INPUT -j FSS_WG_IN >/dev/null 2>&1; do :; done
	iptables -t nat -F FSS_WG_NAT >/dev/null 2>&1
	iptables -t nat -X FSS_WG_NAT >/dev/null 2>&1
	iptables -t mangle -F FSS_WG_MSS >/dev/null 2>&1
	iptables -t mangle -X FSS_WG_MSS >/dev/null 2>&1
	iptables -F FSS_WG_FWD >/dev/null 2>&1
	iptables -X FSS_WG_FWD >/dev/null 2>&1
	iptables -F FSS_WG_IN >/dev/null 2>&1
	iptables -X FSS_WG_IN >/dev/null 2>&1
	__fss_wg_u2r_iptables_flush
}

# ---------------------------------------------------------------------------
# IP 层分流
# ---------------------------------------------------------------------------

__fss_split_mode_slot_by_id() {
	local target="$1" m=1 cnt=$(dbus get ss_split_mode_count 2>/dev/null)
	[ -z "${cnt}" ] && cnt=0
	while [ "${m}" -le "${cnt}" ]; do
		if [ "$(dbus get ss_split_mode_${m}_id 2>/dev/null)" = "${target}" ]; then
			echo "${m}"
			return 0
		fi
		m=$((m + 1))
	done
	return 1
}

# 同一进程内缓存启用 IP 层分流的 Mode 列表：load_iptables_split 每台设备都要问一次，
# 不缓存的话每台设备多出 O(Mode 数) 次 dbus 调用（没用这个功能的用户也要付）。
fss_iplayer_mode_enabled() {
	[ -n "${__fss_ipl_mode_ids_cache}" ] || __fss_ipl_mode_ids_cache="x $(fss_iplayer_mode_ids | tr '\n' ' ')"
	case " ${__fss_ipl_mode_ids_cache} " in
	*" $1 "*) return 0 ;;
	esac
	return 1
}

# 启用了 IP 层分流的 Mode id 列表
fss_iplayer_mode_ids() {
	local m=1 cnt=$(dbus get ss_split_mode_count 2>/dev/null) mid=""
	[ -z "${cnt}" ] && cnt=0
	while [ "${m}" -le "${cnt}" ]; do
		mid=$(dbus get ss_split_mode_${m}_id 2>/dev/null)
		if [ -n "${mid}" ] && [ "$(dbus get ss_split_mode_${m}_ip_layer 2>/dev/null)" = "1" ]; then
			echo "${mid}"
		fi
		m=$((m + 1))
	done
}

# 文本（每行一条）里的 IPv4 / CIDR → ipset restore 的 add 语句（非法项丢弃，避免 restore 中途报错）
__fss_ipl_ipv4_adds() {
	awk -v s="$1" '
		{ sub(/#.*/, ""); gsub(/[[:space:]]+/, "") }
		/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ {
			split($0, p, "/"); split(p[1], o, ".")
			if (o[1] > 255 || o[2] > 255 || o[3] > 255 || o[4] > 255) next
			if (p[2] != "" && (p[2] < 1 || p[2] > 32)) next
			print "add " s " " $0
		}
	'
}

# 文本里的域名 → 一行一个（去掉 + / domain: / full: 前缀；IP、CIDR、非法字符行丢弃）
__fss_ipl_domains() {
	awk '
		{ sub(/#.*/, ""); gsub(/[[:space:]]+/, "") }
		!$0 { next }
		/\// { next }
		/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { next }
		/:/ && /^[0-9a-fA-F:]+$/ { next }
		{
			sub(/^\+/, ""); sub(/^(domain|full):/, ""); sub(/^\./, ""); sub(/\.$/, "")
			if ($0 !~ /^[A-Za-z0-9_.-]+$/ || $0 !~ /[A-Za-z]/ || length($0) > 253) next
			# dnsmasq 读到超长 label 的 ipset= 会报配置错误，主 dnsmasq 起不来 = 整个局域网断 DNS
			n = split($0, L, ".")
			for (i = 1; i <= n; i++) if (length(L[i]) < 1 || length(L[i]) > 63) next
			print
		}
	'
}

# 为一条 host 规则建两个集合：fss_rip_<rid>（规则里的 IP 段，静态）+ fss_rdm_<rid>（规则里的域名，
# 由 dnsmasq 解析时动态写入），并把 ipset= 行追加到 dnsmasq 配置。同一规则只处理一次。
__fss_ipl_prepare_rule() {
	local rid="$1"
	case " ${__fss_ipl_done_rules} " in *" ${rid} "*) return 0 ;; esac
	__fss_ipl_done_rules="${__fss_ipl_done_rules} ${rid}"
	echo "rule ${rid}" >> "${FSS_IPL_PREPARED_FILE}"
	local rfile="${FSS_IPL_RULES_DIR}/rule_${rid}.txt"
	local sip="fss_rip_${rid}" sdm="fss_rdm_${rid}"
	{
		echo "create ${sip} nethash ${FSS_IPL_SET_OPTS} -exist"
		echo "flush ${sip}"
		echo "create ${sdm} nethash ${FSS_IPL_SET_OPTS} -exist"
		echo "flush ${sdm}"
		[ -f "${rfile}" ] && __fss_ipl_ipv4_adds "${sip}" < "${rfile}"
		echo "COMMIT"
	} | ipset -exist -R >/dev/null 2>&1
	if [ ! -f "${rfile}" ]; then
		# 规则文件缺失（会在后面 xray 生成时自愈重建），这次启动 IP 层匹配不到它
		echo "${rid}" >> "${FSS_IPL_INCOMPLETE_FILE}"
		return 0
	fi
	local tmp="/tmp/fss_ipl_dom.$$"
	__fss_ipl_domains < "${rfile}" > "${tmp}"
	local n=$(wc -l < "${tmp}" | tr -d ' ')
	if [ "${n:-0}" -gt "${FSS_IPL_MAX_DOMAINS}" ]; then
		# 十万级的表（如内置大陆白名单 chnlist）放进 dnsmasq 太吃内存，IP 层只按其中的 IP 段匹配
		echo_date "    规则 #${rid}: 域名 ${n} 条超过 ${FSS_IPL_MAX_DOMAINS} 条上限，IP 层只按其中的 IP 段匹配"
		echo "${rid}" >> "${FSS_IPL_INCOMPLETE_FILE}"
	elif [ "${n:-0}" -gt 0 ]; then
		awk -v s="${sdm}" '{print $0 " " s}' "${tmp}" >> "${FSS_IPL_PAIRS_FILE}"
	fi
	rm -f "${tmp}"
}

# 黑白名单集合（与 generate_xray_json_split §4.4 #2 同源同序；白名单域名含梅林生态开关内置域名）。
# IP 段从 dbus 重读原始 base64：全局变量已被 add_white_black 就地解码成明文（D34）。
__fss_ipl_prepare_blackwhite() {
	local wdom=$(fss_b64_decode "$(dbus get ss_wan_white_domain 2>/dev/null)" 2>/dev/null)
	local asusgo=$(dbus get ss_basic_direct_asusgo 2>/dev/null)
	if [ "${asusgo:-1}" = "1" ]; then
		wdom=$(printf '%s\nkoolcenter.com\nddnsto.com\nkoolddns.com\nngrok.wang\n' "${wdom}")
	fi
	{
		echo "create fss_bw_wip nethash ${FSS_IPL_SET_OPTS} -exist"
		echo "flush fss_bw_wip"
		echo "create fss_bw_wdm nethash ${FSS_IPL_SET_OPTS} -exist"
		echo "flush fss_bw_wdm"
		echo "create fss_bw_bip nethash ${FSS_IPL_SET_OPTS} -exist"
		echo "flush fss_bw_bip"
		echo "create fss_bw_bdm nethash ${FSS_IPL_SET_OPTS} -exist"
		echo "flush fss_bw_bdm"
		fss_b64_decode "$(dbus get ss_wan_white_ip 2>/dev/null)" 2>/dev/null | __fss_ipl_ipv4_adds fss_bw_wip
		fss_b64_decode "$(dbus get ss_wan_black_ip 2>/dev/null)" 2>/dev/null | __fss_ipl_ipv4_adds fss_bw_bip
		echo "COMMIT"
	} | ipset -exist -R >/dev/null 2>&1
	printf '%s\n' "${wdom}" | __fss_ipl_domains | awk '{print $0 " fss_bw_wdm"}' >> "${FSS_IPL_PAIRS_FILE}"
	fss_b64_decode "$(dbus get ss_wan_black_domain 2>/dev/null)" 2>/dev/null | __fss_ipl_domains | awk '{print $0 " fss_bw_bdm"}' >> "${FSS_IPL_PAIRS_FILE}"
}

# 启动时（dnsmasq 重启之前）调用：建 IP 层分流用到的全部集合，生成 dnsmasq ipset 配置。
# 主 dnsmasq 经 /jffs/configs/dnsmasq.d 读取；DNS 重定向的重试前端（65356/65357）用 --conf-file 读取。
# dnsmasq 对一个查询名只取「最长匹配」的那一条 ipset=（同长取最后一条），所以同一域名出现在
# 多条规则 / 黑白名单里时必须合并成一行写全部集合；子域名那一行还要并上所有父域名的集合，
# 否则 a.example.com 命中自己那行后，example.com 所在规则的集合就收不到这个 IP。
__fss_ipl_build_dnsmasq_conf() {
	awk '
		{
			d = tolower($1); s = $2
			if (d == "" || s == "") next
			if (!(d in sets)) { order[++n] = d; sets[d] = "" }
			if (index("," sets[d] ",", "," s ",") == 0) sets[d] = (sets[d] == "" ? s : sets[d] "," s)
		}
		END {
			for (i = 1; i <= n; i++) {
				d = order[i]; all = sets[d]; p = d
				while ((k = index(p, ".")) > 0) {
					p = substr(p, k + 1)
					if (p in sets) {
						m = split(sets[p], A, ",")
						for (j = 1; j <= m; j++) if (index("," all ",", "," A[j] ",") == 0) all = all "," A[j]
					}
				}
				print "ipset=/" d "/" all
			}
		}
	' "${FSS_IPL_PAIRS_FILE}" > "${FSS_IPL_DNSMASQ_CONF}"
}

fss_iplayer_prepare() {
	rm -f "${FSS_IPL_DNSMASQ_CONF}" "${FSS_IPL_DNSMASQ_LINK}" "${FSS_IPL_INCOMPLETE_FILE}" "${FSS_IPL_PAIRS_FILE}" "${FSS_IPL_PREPARED_FILE}"
	__fss_ipl_done_rules=""
	local mids=$(fss_iplayer_mode_ids)
	[ -n "${mids}" ] || return 0
	echo_date "------------------ 准备 IP 层分流（真实 Tcping）------------------"
	: > "${FSS_IPL_PAIRS_FILE}"
	: > "${FSS_IPL_PREPARED_FILE}"
	local need_bw=0 mid="" slot="" rcnt="" r="" rid=""
	for mid in ${mids}; do
		slot=$(__fss_split_mode_slot_by_id "${mid}") || continue
		echo "mode ${mid}" >> "${FSS_IPL_PREPARED_FILE}"
		[ "$(dbus get ss_split_mode_${slot}_apply_blackwhite 2>/dev/null)" != "0" ] && need_bw=1
		rcnt=$(dbus get ss_split_mode_${slot}_rule_count 2>/dev/null)
		r=1
		while [ "${r}" -le "${rcnt:-0}" ]; do
			rid=$(dbus get ss_split_mode_${slot}_rule_${r}_rid 2>/dev/null)
			if [ -n "${rid}" ] && [ "$(__split_rule_kind_by_id "${rid}")" != "port" ]; then
				__fss_ipl_prepare_rule "${rid}"
			fi
			r=$((r + 1))
		done
	done
	[ "${need_bw}" = "1" ] && __fss_ipl_prepare_blackwhite
	__fss_ipl_build_dnsmasq_conf
	rm -f "${FSS_IPL_PAIRS_FILE}"
	if [ -s "${FSS_IPL_DNSMASQ_CONF}" ]; then
		mkdir -p /jffs/configs/dnsmasq.d
		ln -sf "${FSS_IPL_DNSMASQ_CONF}" "${FSS_IPL_DNSMASQ_LINK}"
		echo_date "    共 $(wc -l < "${FSS_IPL_DNSMASQ_CONF}" | tr -d ' ') 个域名在解析时写入 IP 集合"
	else
		rm -f "${FSS_IPL_DNSMASQ_CONF}"
	fi
	echo_date "    启用 IP 层分流的 Mode:$(printf ' #%s' ${mids})"
}

# 集合在 iptables 引用前必须存在；正常已由 fss_iplayer_prepare 建好，这里只兜底建空集合（不 flush，
# 防火墙重载时保留 dnsmasq 已写入的 IP）
__fss_ipl_ensure_set() {
	ipset -! -N "$1" nethash ${FSS_IPL_SET_OPTS} >/dev/null 2>&1
}

# 动作 → mangle 目标：直连 RETURN（回到 SHADOWSOCKS 链由设备那条 RETURN 收尾）；
# WG → 跳到打标记的链；线路不存在 → DROP（fail-closed）；其余（代理/屏蔽/未设置）→ 交 xray。
# 用 -g（goto）而非 -j：被跳链 RETURN 时直接回到调用 FSS_ML_* 的 SHADOWSOCKS 链。
__fss_ipl_add() {
	local ch="$1" match="$2" act="$3" mid="$4" wid="" tgt=""
	case "${act}" in
	direct)
		tgt="-j RETURN"
		;;
	wg:*)
		wid="${act#wg:}"
		if fss_wg_line_exists "${wid}"; then
			# 线路刚配好、还没重启插件时（防火墙重载会走到这里），策略路由规则可能还不存在：
			# 先装 fail-closed，否则打了标记的包会按主路由表走宽带直连
			__fss_wg_ensure_failclosed "${wid}"
			if ! iptables -t mangle -L "FSS_WGM_${wid}" >/dev/null 2>&1; then
				iptables -t mangle -N "FSS_WGM_${wid}"
				iptables -t mangle -A "FSS_WGM_${wid}" -j MARK --set-xmark "$(fss_wg_mark "${wid}")/${FSS_WG_MARK_MASK}"
			fi
			tgt="-g FSS_WGM_${wid}"
		else
			tgt="-j DROP"
		fi
		;;
	*)
		tgt="-g FSS_MLX_${mid}"
		;;
	esac
	iptables -t mangle -A "${ch}" ${match} ${tgt}
}

# 为 IP 层 Mode 装配 mangle 链 FSS_ML_<mid>（同一 Mode 只装一次）。规则顺序与
# generate_xray_json_split 一致：白名单 → 黑名单 → Mode 规则（按序）→ 兜底。
# 返回非 0 时调用方回退到普通 TPROXY（交 xray），不会断网。
fss_iplayer_ensure_mode() {
	local mid="$1"
	case " ${__fss_ipl_built_modes} " in *" ${mid} "*) return 0 ;; esac
	local slot=""
	slot=$(__fss_split_mode_slot_by_id "${mid}") || return 1
	# 集合 / dnsmasq 配置只在完整启动时准备。Mode 开关或规则改了还没重启（防火墙重载先跑到）时，
	# 新规则在 IP 层匹配不到 → 这个 Mode 暂时整体交 xray（普通方式），重启插件后才走 IP 层。
	if ! grep -qx "mode ${mid}" "${FSS_IPL_PREPARED_FILE}" 2>/dev/null; then
		echo_date "    IP 层分流 Mode #${mid}: 配置改动后还没重启插件，暂按普通方式交 xray"
		return 1
	fi
	local _rc=$(dbus get ss_split_mode_${slot}_rule_count 2>/dev/null) _r=1 _rid=""
	while [ "${_r}" -le "${_rc:-0}" ]; do
		_rid=$(dbus get ss_split_mode_${slot}_rule_${_r}_rid 2>/dev/null)
		if [ -n "${_rid}" ] && [ "$(__split_rule_kind_by_id "${_rid}")" != "port" ] && ! grep -qx "rule ${_rid}" "${FSS_IPL_PREPARED_FILE}" 2>/dev/null; then
			echo_date "    IP 层分流 Mode #${mid}: 规则改动后还没重启插件，暂按普通方式交 xray"
			return 1
		fi
		_r=$((_r + 1))
	done
	local port=$(__split_mode_port_by_id "${mid}" 2>/dev/null)
	[ -n "${port}" ] || return 1
	local udp_proxy=$(dbus get ss_split_mode_${slot}_udp_proxy 2>/dev/null)
	local apply_bw=$(dbus get ss_split_mode_${slot}_apply_blackwhite 2>/dev/null)
	local da=$(dbus get ss_split_mode_${slot}_default_action 2>/dev/null)
	local ch="FSS_ML_${mid}" xch="FSS_MLX_${mid}"

	iptables -t mangle -N "${ch}" >/dev/null 2>&1
	iptables -t mangle -F "${ch}" || return 1
	iptables -t mangle -N "${xch}" >/dev/null 2>&1
	iptables -t mangle -F "${xch}" || return 1
	# 交 xray：TCP 一律 TPROXY；UDP 仅 udp_proxy=1 时 TPROXY，否则落到链尾 = 直连（与非 IP 层 Mode 同口径）
	iptables -t mangle -A "${xch}" -p tcp -j TPROXY --tproxy-mark 0x07/0x07 --on-port "${port}"
	[ "${udp_proxy:-1}" = "1" ] && iptables -t mangle -A "${xch}" -p udp -j TPROXY --tproxy-mark 0x07/0x07 --on-port "${port}"

	if [ "${apply_bw:-1}" = "1" ]; then
		local s=""
		for s in fss_bw_wip fss_bw_wdm fss_bw_bip fss_bw_bdm; do __fss_ipl_ensure_set "${s}"; done
		__fss_ipl_add "${ch}" "-m set --match-set fss_bw_wip dst" direct "${mid}"
		__fss_ipl_add "${ch}" "-m set --match-set fss_bw_wdm dst" direct "${mid}"
		# 黑名单 = 强制走该 Mode 兜底；兜底本身是直连时跳过（同 xray 侧，避免黑名单反成直连）
		if [ "${da}" != "direct" ]; then
			__fss_ipl_add "${ch}" "-m set --match-set fss_bw_bip dst" "${da}" "${mid}"
			__fss_ipl_add "${ch}" "-m set --match-set fss_bw_bdm dst" "${da}" "${mid}"
		fi
	fi

	local rcnt=$(dbus get ss_split_mode_${slot}_rule_count 2>/dev/null)
	local r=1 rid="" act="" pline="" incomplete=0
	while [ "${r}" -le "${rcnt:-0}" ]; do
		rid=$(dbus get ss_split_mode_${slot}_rule_${r}_rid 2>/dev/null)
		act=$(dbus get ss_split_mode_${slot}_rule_${r}_action 2>/dev/null)
		if [ -z "${rid}" ]; then
			r=$((r + 1))
			continue
		fi
		if [ "$(__split_rule_kind_by_id "${rid}")" = "port" ]; then
			# 端口规则：TCP/UDP 都按目标端口匹配（与 xray 侧 port matcher 同语义）
			for pline in $(awk '/^[[:space:]]*[#;]/{next} {gsub(/[[:space:]]/, "")} /^[0-9]+$/ || /^[0-9]+-[0-9]+$/ {sub(/-/, ":"); print}' "${FSS_IPL_RULES_DIR}/rule_${rid}.txt" 2>/dev/null); do
				__fss_ipl_add "${ch}" "-p tcp --dport ${pline}" "${act}" "${mid}"
				__fss_ipl_add "${ch}" "-p udp --dport ${pline}" "${act}" "${mid}"
			done
		else
			__fss_ipl_ensure_set "fss_rip_${rid}"
			__fss_ipl_ensure_set "fss_rdm_${rid}"
			__fss_ipl_add "${ch}" "-m set --match-set fss_rip_${rid} dst" "${act}" "${mid}"
			__fss_ipl_add "${ch}" "-m set --match-set fss_rdm_${rid} dst" "${act}" "${mid}"
			if [ "${act}" != "direct" ] && grep -qx "${rid}" "${FSS_IPL_INCOMPLETE_FILE}" 2>/dev/null; then
				incomplete=1
			fi
		fi
		r=$((r + 1))
	done

	# 有「非直连」规则的域名没能下沉到 IP 层时，兜底若是直连就会把这些域名放成直连（如 GFW 站点直连打不开）。
	# 这种情况兜底改交 xray，由 xray 按嗅探域名补判（xray 里兜底同样是直连，结果一致；只是这部分 tcping 不真实）。
	if [ "${da}" = "direct" ] && [ "${incomplete}" = "1" ]; then
		echo_date "    IP 层分流 Mode #${mid}: 有代理类规则的域名超过上限，兜底改交 xray 补判（避免这些域名被直连）"
		__fss_ipl_add "${ch}" "" "proxy_main" "${mid}"
	else
		__fss_ipl_add "${ch}" "" "${da}" "${mid}"
	fi
	__fss_ipl_built_modes="${__fss_ipl_built_modes} ${mid}"
	echo_date "    IP 层分流 Mode #${mid}: 规则 ${rcnt:-0} 条已下沉到 iptables（兜底 ${da:-proxy_main}）"
	return 0
}

# 删除 IP 层分流的 mangle 链（须在 SHADOWSOCKS 链对它们的引用清掉之后调用）
fss_iplayer_flush_iptables() {
	local chains=$(iptables -t mangle -S 2>/dev/null | awk '$1 == "-N" && $2 ~ /^FSS_(ML|MLX|WGM)_[0-9]+$/ {print $2}')
	local c=""
	for c in ${chains}; do iptables -t mangle -F "${c}" >/dev/null 2>&1; done
	for c in ${chains}; do iptables -t mangle -X "${c}" >/dev/null 2>&1; done
	__fss_ipl_built_modes=""
}

# 删除 IP 层分流的全部集合与 dnsmasq 配置（停止插件 / 完整重启时调用）
fss_iplayer_destroy_ipsets() {
	local s=""
	for s in $(ipset -L -n 2>/dev/null | grep -E '^fss_(rip|rdm)_[0-9]+$|^fss_bw_(wip|wdm|bip|bdm)$'); do
		ipset -F "${s}" >/dev/null 2>&1
		ipset -X "${s}" >/dev/null 2>&1
	done
	rm -f "${FSS_IPL_DNSMASQ_CONF}" "${FSS_IPL_DNSMASQ_LINK}" "${FSS_IPL_INCOMPLETE_FILE}" "${FSS_IPL_PREPARED_FILE}"
}

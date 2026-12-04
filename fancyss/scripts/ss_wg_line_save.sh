#!/bin/sh

# fancyss fork doge.14.x — WG 线路持久化 helper
# 由 Module_shadowsocks.asp 的 WG 线路弹窗触发：
#   POST /_api/ {"id":<rid>,"method":"ss_wg_line_save.sh","params":[],"fields":{...}}
#
# 框架契约：koolshare /_api/ 调度器会先把 fields 写到 dbus，再以 $1=请求id 调用本脚本。
#
# Frontend 传入的临时 keys：
#   ss_wg_line_save_op       = "create" | "update" | "delete"
#   ss_wg_line_save_id       = <线路 id>（update/delete 必填；create 留空由本脚本分配 1~255）
#   ss_wg_line_save_name     = <显示名>（create/update 必填）
#   ss_wg_line_save_conf_b64 = base64(wg-quick 格式配置全文)（create 必填；update 留空 = 不改配置）
#   ss_wg_line_save_u2r      = "1" = 经 udp2raw 伪装成 TCP（create/update；空 = 不用）
#   ss_wg_line_save_u2r_server / _u2r_key（base64）/ _u2r_mode / _u2r_cipher / _u2r_auth / _u2r_extra
#                            = udp2raw 参数；关闭时也照存（下次打开不用重填），启用时服务端地址和密码必填
#
# 输出 keys（前端轮询读）：
#   ss_wg_line_save_result   = "ok" | "error"
#   ss_wg_line_save_error    = 失败原因（仅 result=error 时）
#
# 永久 keys：ss_wg_line_<id>_name / _conf / _u2r / _u2r_*（详见 ss_wg_line.sh 头注释）

export KSROOT=/koolshare
source $KSROOT/scripts/base.sh

LOG_TAG="[ss_wg_line_save]"
MAX_CONF_BYTES=16384

TMP_OP_KEY="ss_wg_line_save_op"
TMP_ID_KEY="ss_wg_line_save_id"
TMP_NAME_KEY="ss_wg_line_save_name"
TMP_CONF_KEY="ss_wg_line_save_conf_b64"
# udp2raw 参数字段（临时 key = ss_wg_line_save_u2r_<f>，永久 key = ss_wg_line_<id>_u2r_<f>）
U2R_FIELDS="server key mode cipher auth extra"
TMP_RESULT_KEY="ss_wg_line_save_result"
TMP_ERROR_KEY="ss_wg_line_save_error"

log() {
	echo "$(date +'%Y%m%d %H:%M:%S') ${LOG_TAG} $*" >> /tmp/syslog.log 2>/dev/null
}

cleanup_tmp() {
	dbus remove ${TMP_OP_KEY} >/dev/null 2>&1
	dbus remove ${TMP_ID_KEY} >/dev/null 2>&1
	dbus remove ${TMP_NAME_KEY} >/dev/null 2>&1
	dbus remove ${TMP_CONF_KEY} >/dev/null 2>&1
	dbus remove ss_wg_line_save_u2r >/dev/null 2>&1
	local f
	for f in ${U2R_FIELDS}; do
		dbus remove ss_wg_line_save_u2r_${f} >/dev/null 2>&1
	done
}

fail() {
	dbus set ${TMP_RESULT_KEY}="error"
	dbus set ${TMP_ERROR_KEY}="$1"
	log "FAIL: $1"
	cleanup_tmp
	rm -f "${conf_tmp}" >/dev/null 2>&1
	http_response "$2"
	exit 0
}

ok() {
	dbus set ${TMP_RESULT_KEY}="ok"
	dbus remove ${TMP_ERROR_KEY} >/dev/null 2>&1
	log "OK: $1"
	cleanup_tmp
	rm -f "${conf_tmp}" >/dev/null 2>&1
	http_response "$2"
	exit 0
}

# base64 字母表纯度检查（避免 busybox base64 -d 在脏输入上死循环）
b64_safe() {
	printf '%s' "$1" | tr -d '\n\r\t ' | grep -qE '^[A-Za-z0-9+/]*=*$'
}

# 同 ss_split_mode_save.sh：dbus 文本格式破坏字符 (" ` $ \ = CR LF)
has_dbus_forbidden_chars() {
	case "$1" in
		*\"*|*\`*|*\$*|*=*|*\\*) return 0;;
	esac
	[ "$(printf '%s' "$1" | tr -cd '\r\n' | wc -c)" -gt 0 ]
}

# 解码并做最基本的结构校验；成功时 conf_b64_clean 为去空白后的 base64
check_conf() {
	local b64="$1"
	b64_safe "${b64}" || fail "conf contains non-base64 chars" "${REQ_ID}"
	conf_b64_clean="$(printf '%s' "${b64}" | tr -d '\n\r\t ')"
	printf '%s' "${conf_b64_clean}" | base64 -d > "${conf_tmp}" 2>/dev/null
	local bytes=$(wc -c < "${conf_tmp}" 2>/dev/null | tr -d ' ')
	[ "${bytes:-0}" -gt 0 ] || fail "conf is empty" "${REQ_ID}"
	[ "${bytes}" -gt "${MAX_CONF_BYTES}" ] && fail "conf too large (${bytes}B > ${MAX_CONF_BYTES}B)" "${REQ_ID}"
	grep -qi '^[[:space:]]*\[Interface\]' "${conf_tmp}" || fail "conf missing [Interface] section" "${REQ_ID}"
	grep -qi '^[[:space:]]*\[Peer\]' "${conf_tmp}" || fail "conf missing [Peer] section" "${REQ_ID}"
	grep -qi '^[[:space:]]*PrivateKey[[:space:]]*=' "${conf_tmp}" || fail "conf missing PrivateKey" "${REQ_ID}"
	grep -qi '^[[:space:]]*PublicKey[[:space:]]*=' "${conf_tmp}" || fail "conf missing PublicKey" "${REQ_ID}"
	grep -qi '^[[:space:]]*Address[[:space:]]*=' "${conf_tmp}" || fail "conf missing Address" "${REQ_ID}"
}

# udp2raw 参数校验（口径同 ss_wg_line.sh / 前端）。启用时服务端地址和密码必填；关闭时只校验填了的项
check_u2r() {
	if [ "${u2r}" = "1" ]; then
		[ -z "${u2r_server}" ] && fail "udp2raw server is required" "${REQ_ID}"
		[ -z "${u2r_key}" ] && fail "udp2raw password is required" "${REQ_ID}"
	elif [ -n "${u2r}" ]; then
		fail "invalid u2r flag: '${u2r}'" "${REQ_ID}"
	fi
	if [ -n "${u2r_server}" ]; then
		has_dbus_forbidden_chars "${u2r_server}" && fail "udp2raw server contains forbidden chars" "${REQ_ID}"
		local h="${u2r_server%:*}" p="${u2r_server##*:}"
		[ "${h}" = "${u2r_server}" ] && fail "invalid udp2raw server (host:port): '${u2r_server}'" "${REQ_ID}"
		# 整串匹配（grep 按行匹配，夹带换行的值会混过去）
		case "${h}" in ''|*[!A-Za-z0-9.-]*) fail "invalid udp2raw server host: '${h}'" "${REQ_ID}";; esac
		case "${p}" in ''|0*|*[!0-9]*) fail "invalid udp2raw server port: '${p}'" "${REQ_ID}";; esac
		[ "${p}" -ge 1 ] && [ "${p}" -le 65535 ] || fail "invalid udp2raw server port: '${p}'" "${REQ_ID}"
	fi
	if [ -n "${u2r_key}" ]; then
		b64_safe "${u2r_key}" || fail "udp2raw password is not base64" "${REQ_ID}"
		u2r_key="$(printf '%s' "${u2r_key}" | tr -d '\n\r\t ')"
		local k="$(printf '%s' "${u2r_key}" | base64 -d 2>/dev/null)"
		[ -n "${k}" ] || fail "udp2raw password is empty" "${REQ_ID}"
		[ "$(printf '%s' "${k}" | tr -cd '\r\n' | wc -c)" -gt 0 ] && fail "udp2raw password contains line breaks" "${REQ_ID}"
	fi
	case "${u2r_mode}" in ''|faketcp|easy-faketcp|udp|icmp) ;; *) fail "invalid udp2raw mode: '${u2r_mode}'" "${REQ_ID}";; esac
	case "${u2r_cipher}" in ''|aes128cbc|aes128cfb|xor|none) ;; *) fail "invalid udp2raw cipher: '${u2r_cipher}'" "${REQ_ID}";; esac
	case "${u2r_auth}" in ''|md5|hmac_sha1|crc32|simple|none) ;; *) fail "invalid udp2raw auth: '${u2r_auth}'" "${REQ_ID}";; esac
	if [ -n "${u2r_extra}" ]; then
		[ -z "$(printf '%s' "${u2r_extra}" | tr -d 'A-Za-z0-9 ._:/,-')" ] || fail "udp2raw extra options contain invalid chars" "${REQ_ID}"
		printf '%s\n' "${u2r_extra}" | awk '
			{
				for (i = 1; i <= NF; i++) {
					if ($i ~ /^-/) {
						if ($i ~ /^(-c|-s|-l|-r|-k|--key|-a|--auto-rule|-g|--gen-rule|--gen-add|--keep-rule|--clear|--conf-file|--raw-mode|--cipher-mode|--auth-mode|--log-level|--fifo|-h|--help)$/) exit 1
					} else if (i == 1 && NR == 1) exit 1
				}
			}' || fail "udp2raw extra options must be udp2raw options not managed by the plugin: '${u2r_extra}'" "${REQ_ID}"
	fi
}

# 写 udp2raw 参数（空值删 key）；顺带清掉已移除的「经由节点」旧 key
write_u2r() {
	if [ "${u2r}" = "1" ]; then
		dbus set ss_wg_line_${target_id}_u2r=1
	else
		dbus remove ss_wg_line_${target_id}_u2r >/dev/null 2>&1
	fi
	local f v
	for f in ${U2R_FIELDS}; do
		eval "v=\${u2r_${f}}"
		if [ -n "${v}" ]; then
			dbus set ss_wg_line_${target_id}_u2r_${f}="${v}"
		else
			dbus remove ss_wg_line_${target_id}_u2r_${f} >/dev/null 2>&1
		fi
	done
	dbus remove ss_wg_line_${target_id}_via >/dev/null 2>&1
	dbus remove ss_wg_line_${target_id}_via_target >/dev/null 2>&1
}

# 被哪些 Mode 引用（输出 Mode 名，逗号分隔；无引用输出空）
mode_refs() {
	local wid="$1" k slot names=""
	for k in $(dbus list ss_split_mode_ 2>/dev/null | grep -E "_(default_action|action)=wg:${wid}$" | cut -d= -f1); do
		slot="$(echo "${k}" | awk -F'_' '{print $4}')"
		names="${names}${names:+,}$(dbus get ss_split_mode_${slot}_name 2>/dev/null)"
	done
	echo "${names}"
}

# ============================================================================
# Main
# ============================================================================
REQ_ID="$1"
conf_tmp="/tmp/ss_wg_line_save.$$.conf"
conf_b64_clean=""

op="$(dbus get ${TMP_OP_KEY} 2>/dev/null)"
target_id="$(dbus get ${TMP_ID_KEY} 2>/dev/null)"
name="$(dbus get ${TMP_NAME_KEY} 2>/dev/null)"
conf_b64="$(dbus get ${TMP_CONF_KEY} 2>/dev/null)"
u2r="$(dbus get ss_wg_line_save_u2r 2>/dev/null)"
for f in ${U2R_FIELDS}; do
	eval "u2r_${f}=\"\$(dbus get ss_wg_line_save_u2r_${f} 2>/dev/null)\""
done

[ -z "${op}" ] && fail "missing op" "${REQ_ID}"

case "${op}" in
	create)
		[ -z "${name}" ] && fail "missing name" "${REQ_ID}"
		has_dbus_forbidden_chars "${name}" && fail "name contains forbidden chars (\" \` \$ \\ = CR LF)" "${REQ_ID}"
		[ -z "${conf_b64}" ] && fail "missing conf" "${REQ_ID}"
		check_conf "${conf_b64}"
		check_u2r
		# 分配最小的空闲 id（1~255；id 决定 fwmark / 路由表，删除后可复用）
		target_id=""
		i=1
		while [ "${i}" -le 255 ]; do
			if [ -z "$(dbus get ss_wg_line_${i}_conf 2>/dev/null)" ]; then
				target_id="${i}"
				break
			fi
			i=$((i + 1))
		done
		[ -z "${target_id}" ] && fail "too many wg lines (max 255)" "${REQ_ID}"
		dbus set ss_wg_line_${target_id}_name="${name}"
		dbus set ss_wg_line_${target_id}_conf="${conf_b64_clean}"
		write_u2r
		ok "wg line id=${target_id} created" "${REQ_ID}"
		;;
	update)
		case "${target_id}" in ''|*[!0-9]*) fail "invalid id" "${REQ_ID}";; esac
		[ -z "$(dbus get ss_wg_line_${target_id}_conf 2>/dev/null)" ] && fail "wg line id ${target_id} not found" "${REQ_ID}"
		[ -z "${name}" ] && fail "missing name" "${REQ_ID}"
		has_dbus_forbidden_chars "${name}" && fail "name contains forbidden chars (\" \` \$ \\ = CR LF)" "${REQ_ID}"
		check_u2r
		if [ -n "${conf_b64}" ]; then
			check_conf "${conf_b64}"
			dbus set ss_wg_line_${target_id}_conf="${conf_b64_clean}"
		fi
		dbus set ss_wg_line_${target_id}_name="${name}"
		write_u2r
		ok "wg line id=${target_id} updated" "${REQ_ID}"
		;;
	delete)
		case "${target_id}" in ''|*[!0-9]*) fail "invalid id" "${REQ_ID}";; esac
		refs="$(mode_refs "${target_id}")"
		[ -n "${refs}" ] && fail "in_use:${refs}" "${REQ_ID}"
		# dbus remove 是精确匹配，按前缀列出来逐个删（CLAUDE.md 硬规则 #15）
		for k in $(dbus list ss_wg_line_${target_id}_ 2>/dev/null | cut -d= -f1); do
			dbus remove "${k}" >/dev/null 2>&1
		done
		ok "wg line id=${target_id} deleted" "${REQ_ID}"
		;;
	*)
		fail "unknown op: ${op}" "${REQ_ID}"
		;;
esac

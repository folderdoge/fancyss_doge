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
#   ss_wg_line_save_via      = 经由节点 id（create/update；空 = 不经由）
#   ss_wg_line_save_via_target = 经由时落地上的 WG 服务端「主机:端口」（空 = 127.0.0.1:<Endpoint 端口>）
#
# 输出 keys（前端轮询读）：
#   ss_wg_line_save_result   = "ok" | "error"
#   ss_wg_line_save_error    = 失败原因（仅 result=error 时）
#
# 永久 keys：ss_wg_line_<id>_name / _conf / _via / _via_target（详见 ss_wg_line.sh 头注释）

export KSROOT=/koolshare
source $KSROOT/scripts/base.sh

LOG_TAG="[ss_wg_line_save]"
MAX_CONF_BYTES=16384

TMP_OP_KEY="ss_wg_line_save_op"
TMP_ID_KEY="ss_wg_line_save_id"
TMP_NAME_KEY="ss_wg_line_save_name"
TMP_CONF_KEY="ss_wg_line_save_conf_b64"
TMP_VIA_KEY="ss_wg_line_save_via"
TMP_VIA_TARGET_KEY="ss_wg_line_save_via_target"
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
	dbus remove ${TMP_VIA_KEY} >/dev/null 2>&1
	dbus remove ${TMP_VIA_TARGET_KEY} >/dev/null 2>&1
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

# 经由节点 / 落地 WG 地址格式校验（只接受 IPv4 / 主机名 + 端口）
check_via() {
	case "${via}" in
		'') return 0;;
		*[!0-9]*) fail "invalid via node id: '${via}'" "${REQ_ID}";;
	esac
	[ -z "${via_target}" ] && return 0
	has_dbus_forbidden_chars "${via_target}" && fail "via target contains forbidden chars" "${REQ_ID}"
	local h="${via_target%:*}" p="${via_target##*:}"
	[ "${h}" = "${via_target}" ] && fail "invalid via target (host:port): '${via_target}'" "${REQ_ID}"
	# 整串匹配（grep 按行匹配，夹带换行的值会混过去）
	case "${h}" in ''|*[!A-Za-z0-9.-]*) fail "invalid via target host: '${h}'" "${REQ_ID}";; esac
	case "${p}" in ''|0*|*[!0-9]*) fail "invalid via target port: '${p}'" "${REQ_ID}";; esac
	[ "${p}" -ge 1 ] && [ "${p}" -le 65535 ] || fail "invalid via target port: '${p}'" "${REQ_ID}"
}

# 经由节点为空时连同落地地址一起删掉，避免残留
write_via() {
	if [ -n "${via}" ]; then
		dbus set ss_wg_line_${target_id}_via="${via}"
		if [ -n "${via_target}" ]; then
			dbus set ss_wg_line_${target_id}_via_target="${via_target}"
		else
			dbus remove ss_wg_line_${target_id}_via_target >/dev/null 2>&1
		fi
	else
		dbus remove ss_wg_line_${target_id}_via >/dev/null 2>&1
		dbus remove ss_wg_line_${target_id}_via_target >/dev/null 2>&1
	fi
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
via="$(dbus get ${TMP_VIA_KEY} 2>/dev/null)"
via_target="$(dbus get ${TMP_VIA_TARGET_KEY} 2>/dev/null)"

[ -z "${op}" ] && fail "missing op" "${REQ_ID}"

case "${op}" in
	create)
		[ -z "${name}" ] && fail "missing name" "${REQ_ID}"
		has_dbus_forbidden_chars "${name}" && fail "name contains forbidden chars (\" \` \$ \\ = CR LF)" "${REQ_ID}"
		[ -z "${conf_b64}" ] && fail "missing conf" "${REQ_ID}"
		check_conf "${conf_b64}"
		check_via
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
		write_via
		ok "wg line id=${target_id} created" "${REQ_ID}"
		;;
	update)
		case "${target_id}" in ''|*[!0-9]*) fail "invalid id" "${REQ_ID}";; esac
		[ -z "$(dbus get ss_wg_line_${target_id}_conf 2>/dev/null)" ] && fail "wg line id ${target_id} not found" "${REQ_ID}"
		[ -z "${name}" ] && fail "missing name" "${REQ_ID}"
		has_dbus_forbidden_chars "${name}" && fail "name contains forbidden chars (\" \` \$ \\ = CR LF)" "${REQ_ID}"
		check_via
		if [ -n "${conf_b64}" ]; then
			check_conf "${conf_b64}"
			dbus set ss_wg_line_${target_id}_conf="${conf_b64_clean}"
		fi
		dbus set ss_wg_line_${target_id}_name="${name}"
		write_via
		ok "wg line id=${target_id} updated" "${REQ_ID}"
		;;
	delete)
		case "${target_id}" in ''|*[!0-9]*) fail "invalid id" "${REQ_ID}";; esac
		refs="$(mode_refs "${target_id}")"
		[ -n "${refs}" ] && fail "in_use:${refs}" "${REQ_ID}"
		dbus remove ss_wg_line_${target_id}_name >/dev/null 2>&1
		dbus remove ss_wg_line_${target_id}_conf >/dev/null 2>&1
		dbus remove ss_wg_line_${target_id}_via >/dev/null 2>&1
		dbus remove ss_wg_line_${target_id}_via_target >/dev/null 2>&1
		ok "wg line id=${target_id} deleted" "${REQ_ID}"
		;;
	*)
		fail "unknown op: ${op}" "${REQ_ID}"
		;;
esac

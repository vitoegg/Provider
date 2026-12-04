#!/bin/bash

set -o pipefail

readonly TABLE_NAME="gateway"
readonly NFT_MAIN_CONFIG_FILE="/etc/nftables.conf"
readonly NFT_INCLUDE_DIR="/etc/nftables.d"
readonly RULES_FILE="/etc/nftables.d/gateway.nft"
readonly NFT_INCLUDE_MARKER="# Managed by Provider nftables.sh"
readonly STATE_DIR="/etc/gateway"
readonly LOCK_FILE="/run/gateway.lock"
readonly SYSCTL_FILE="/etc/sysctl.d/99-gateway-forward.conf"
readonly SYSTEMD_DIR="/etc/systemd/system"
readonly SYNC_SERVICE="gateway-sync.service"
readonly SYNC_TIMER="gateway-sync.timer"
readonly URL_MAX_AGE_SECONDS=86400
readonly STATE_FILE="${STATE_DIR}/state"
readonly DNS_CACHE_FILE="${STATE_DIR}/dns.cache"
readonly LISTS_DIR="${STATE_DIR}/lists"
readonly IPV4_OCTET='(25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
readonly DOMAIN_LABEL='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'

FORWARDS=()
WHITELIST=()
NEW_FORWARDS=()
NEW_WHITELIST=()
SET_FORWARD=0
SET_WHITELIST=0
SYNC_MODE=""
TX_DIR=""
NEED_SYNC=0
SOURCES_CHANGED=0
declare -gA RESOLVED=() CACHED_DNS=() LIST_SOURCE=() LIST_STATE=()

log_info() { printf '[INFO] %s\n' "$*"; }
log_warning() { printf '[WARNING] %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }
fail() { log_error "$*"; exit 1; }
require_root() { [ "$EUID" -eq 0 ] || fail "此操作必须以 root 权限运行"; }
validate_port() { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]; }
validate_ipv4() { [[ "$1" =~ ^(${IPV4_OCTET}\.){3}${IPV4_OCTET}$ ]]; }
validate_cidr() { [[ "$1" =~ ^(${IPV4_OCTET}\.){3}${IPV4_OCTET}(/([0-9]|[12][0-9]|3[0-2]))?$ ]]; }
validate_domain() { [ "${#1}" -le 253 ] && [[ "$1" =~ ^${DOMAIN_LABEL}(\.${DOMAIN_LABEL})*$ ]] && [[ ! "$1" =~ ^[0-9.]+$ ]]; }

show_help() {
    cat << 'EOF'
用法:
  nftables.sh --forward <源端口:目标IP或域名:目标端口[:SNAT_IP[:MSS]]> [...]
  nftables.sh --forward off
  nftables.sh --whitelist <IP|IP段|域名|URL|文件路径> [...]
  nftables.sh --whitelist off
  nftables.sh --list
  nftables.sh -u, --uninstall
  nftables.sh -h, --help
EOF
}

item_kind() {
    local _item="$1"
    local -n _kind_out="$2"
    if [[ "$_item" =~ ^https://[^[:space:]]+$ ]]; then _kind_out="url"
    elif [[ "$_item" =~ ^/[^[:space:]]*[^/[:space:]]$ ]]; then _kind_out="file"
    elif validate_cidr "$_item"; then _kind_out="ip"
    elif validate_domain "$_item"; then _kind_out="domain"
    else return 1
    fi
}

parse_forward_rule() {
    local _rule="$1" sport target dport snat mss
    local -n _rule_out="$2"
    [[ "$_rule" =~ ^[^:]+:[^:]+:[^:]+(:([^:]+|[^:]*:[^:]+))?$ ]] ||
        fail "规则格式错误：${_rule}，正确格式为 源端口:目标IP或域名:目标端口[:SNAT_IP[:MSS]]"
    IFS=':' read -r sport target dport snat mss <<< "$_rule"
    target="${target,,}"
    mss="${mss,,}"
    validate_port "$sport" || fail "无效的源端口：${sport}"
    validate_port "$dport" || fail "无效的目标端口：${dport}"
    validate_ipv4 "$target" || validate_domain "$target" || fail "无效的目标地址：${target}"
    [ -z "$snat" ] || validate_ipv4 "$snat" || fail "无效的 SNAT IP：${snat}"
    if [ -n "$mss" ] && [ "$mss" != auto ]; then
        [[ "$mss" =~ ^[1-9][0-9]{2,3}$ ]] && [ "$mss" -ge 536 ] && [ "$mss" -le 9000 ] ||
            fail "无效的 MSS：${mss}，必须为 auto 或 536-9000"
    fi
    _rule_out="${sport} ${target} ${dport} ${snat:--} ${mss:--}"
}

parse_declaration() {
    local section="" arg parsed sport kind
    local -a forward_args=() whitelist_args=()
    local -A seen_ports=() seen_items=()
    for arg in "$@"; do
        case "$arg" in
            --forward) [ "$SET_FORWARD" -eq 0 ] || fail "--forward 只能指定一次"; SET_FORWARD=1; section="forward" ;;
            --whitelist) [ "$SET_WHITELIST" -eq 0 ] || fail "--whitelist 只能指定一次"; SET_WHITELIST=1; section="whitelist" ;;
            *)
                if [ "$section" = forward ]; then forward_args+=("$arg")
                elif [ "$section" = whitelist ]; then whitelist_args+=("$arg")
                else fail "未知参数：${arg}，请执行 --help 查看用法"
                fi
                ;;
        esac
    done
    if [ "$SET_FORWARD" -eq 1 ]; then
        [ "${#forward_args[@]}" -gt 0 ] || fail "--forward 需要规则或 off"
        if [ "${#forward_args[@]}" -ne 1 ] || [ "${forward_args[0],,}" != off ]; then
            for arg in "${forward_args[@]}"; do
                parse_forward_rule "$arg" parsed
                sport="${parsed%% *}"
                [ -z "${seen_ports[$sport]:-}" ] || fail "源端口重复：${sport}"
                seen_ports["$sport"]=1
                NEW_FORWARDS+=("$parsed")
            done
        fi
    fi
    if [ "$SET_WHITELIST" -eq 1 ]; then
        [ "${#whitelist_args[@]}" -gt 0 ] || fail "--whitelist 需要来源或 off"
        if [ "${#whitelist_args[@]}" -ne 1 ] || [ "${whitelist_args[0],,}" != off ]; then
            for arg in "${whitelist_args[@]}"; do
                [[ "$arg" == /* || "$arg" == https://* ]] || arg="${arg,,}"
                [ "$arg" != off ] || fail "off 不能与其他来源同时使用"
                item_kind "$arg" kind || fail "无效的白名单来源：${arg}"
                [ -n "${seen_items[$arg]:-}" ] || { seen_items["$arg"]=1; NEW_WHITELIST+=("$arg"); }
            done
        fi
    fi
}

ensure_dependencies() {
    local -a missing=()
    command -v nft >/dev/null 2>&1 || missing+=(nftables)
    command -v flock >/dev/null 2>&1 || missing+=(util-linux)
    command -v curl >/dev/null 2>&1 || missing+=(curl)
    [ "${#missing[@]}" -gt 0 ] || return 0
    command -v apt-get >/dev/null 2>&1 || fail "缺少依赖且未检测到 apt-get：${missing[*]}"
    log_info "正在安装缺失依赖：${missing[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 update -qq >/dev/null 2>&1 || fail "软件包索引更新失败"
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=60 install -y -qq "${missing[@]}" >/dev/null 2>&1 ||
        fail "依赖安装失败：${missing[*]}"
    log_info "已安装依赖：${missing[*]}"
}

acquire_lock() {
    command -v flock >/dev/null 2>&1 || fail "缺少依赖命令：flock"
    exec 9>"$LOCK_FILE" || fail "无法创建锁文件：${LOCK_FILE}"
    flock -w 10 9 || fail "已有网关任务正在执行，请稍后重试"
}

open_transaction() {
    TX_DIR="$(mktemp -d "${LOCK_FILE%/*}/gateway-tx.XXXXXX")" || fail "无法创建候选目录"
    trap 'rm -rf "$TX_DIR"; rmdir "$STATE_DIR" 2>/dev/null || true' EXIT
    mkdir "${TX_DIR}/lists" || fail "无法创建候选目录"
}

load_state() {
    local kind first second third fourth fifth
    FORWARDS=()
    WHITELIST=()
    [ -f "$STATE_FILE" ] || return 0
    while read -r kind first second third fourth fifth; do
        case "$kind" in
            forward) FORWARDS+=("${first} ${second} ${third} ${fourth} ${fifth}") ;;
            whitelist) WHITELIST+=("$first") ;;
        esac
    done < "$STATE_FILE" || fail "无法读取状态文件：${STATE_FILE}"
}

load_dns_cache() {
    local domain ip
    CACHED_DNS=()
    [ -f "$DNS_CACHE_FILE" ] || return 0
    while read -r domain ip; do
        [ -n "$domain" ] && [ -n "$ip" ] && CACHED_DNS["$domain"]="$ip"
    done < "$DNS_CACHE_FILE"
}

table_exists() {
    local tables
    command -v nft >/dev/null 2>&1 || return 1
    tables="$(nft list tables 2>/dev/null)" || fail "无法读取 nftables 状态，已保留网关状态"
    grep -Fqx "table inet ${TABLE_NAME}" <<< "$tables"
}

resolve_domain() {
    local domain="$1" ip
    [ -z "${RESOLVED[$domain]:-}" ] || return 0
    ip="$(timeout 5 getent ahostsv4 "$domain" 2>/dev/null | awk '/STREAM/ { print $1; exit }')"
    if ! validate_ipv4 "$ip"; then
        [ "$SYNC_MODE" != user ] || fail "域名解析失败：${domain}"
        ip="${CACHED_DNS[$domain]:-}"
        validate_ipv4 "$ip" || fail "域名解析失败且无可用缓存：${domain}"
        log_warning "域名解析失败，沿用缓存：${domain} -> ${ip}"
    fi
    RESOLVED["$domain"]="$ip"
    [ "${CACHED_DNS[$domain]:-}" = "$ip" ] || SOURCES_CHANGED=1
    printf '%s %s\n' "$domain" "$ip" >> "${TX_DIR}/dns.cache" || fail "无法写入解析缓存"
}

list_copy_name() {
    local sum
    sum="$(printf '%s' "$1" | cksum)" || return 1
    printf '%s.txt\n' "${sum%% *}"
}

fetch_list() {
    local item="$1" kind="$2" output="$3"
    local awk_prog='
        BEGIN { o="(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"; re="^" o "\\." o "\\." o "\\." o "(/([0-9]|[12][0-9]|3[0-2]))?$" }
        { sub(/#.*/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, "") }
        $0 == "" { next }
        $0 !~ re { invalid = 1; exit }
        { print }
        END { exit invalid }
    '
    if [ "$kind" = url ]; then
        curl -fsSL --connect-timeout 10 -m 60 "$item" | awk "$awk_prog" > "$output"
    elif [ -f "$item" ] && [ -r "$item" ]; then
        awk "$awk_prog" "$item" > "$output"
    else
        false
    fi && [ -s "$output" ] && return 0
    rm -f "$output"
    return 1
}

refresh_list() {
    local item="$1" kind="$2" name current candidate mtime
    name="$(list_copy_name "$item")" || fail "无法计算白名单副本名称"
    current="${LISTS_DIR}/${name}"
    candidate="${TX_DIR}/lists/${name}"
    if [ "$kind" = url ] && [ "$SYNC_MODE" != user ] && [ -f "$current" ] &&
        mtime="$(stat -c %Y "$current" 2>/dev/null)" && (( EPOCHSECONDS - mtime < URL_MAX_AGE_SECONDS )); then
        LIST_SOURCE["$item"]="$current"
        LIST_STATE["$name"]="keep"
        return 0
    fi
    if fetch_list "$item" "$kind" "$candidate"; then
        if [ -f "$current" ] && cmp -s "$candidate" "$current"; then
            rm -f "$candidate"
            LIST_SOURCE["$item"]="$current"
            if [ "$kind" = url ]; then LIST_STATE["$name"]="touch"; else LIST_STATE["$name"]="keep"; fi
        else
            LIST_SOURCE["$item"]="$candidate"
            LIST_STATE["$name"]="update"
            SOURCES_CHANGED=1
        fi
        return 0
    fi
    [ "$SYNC_MODE" != user ] || fail "白名单来源获取失败或内容无效：${item}"
    [ -f "$current" ] || fail "白名单来源获取失败且无可用副本：${item}"
    log_warning "白名单来源获取失败或内容无效，沿用旧副本：${item}"
    LIST_SOURCE["$item"]="$current"
    LIST_STATE["$name"]="keep"
}

refresh_sources() {
    local entry target item kind
    load_dns_cache
    : > "${TX_DIR}/dns.cache" || fail "无法创建解析缓存"
    for entry in "${FORWARDS[@]}"; do
        read -r _ target _ <<< "$entry"
        if ! validate_ipv4 "$target"; then
            NEED_SYNC=1
            resolve_domain "$target"
        fi
    done
    for item in "${WHITELIST[@]}"; do
        item_kind "$item" kind
        case "$kind" in
            domain) NEED_SYNC=1; resolve_domain "$item" ;;
            url|file) NEED_SYNC=1; refresh_list "$item" "$kind" ;;
        esac
    done
}

build_elements() {
    local item kind
    [ "${#WHITELIST[@]}" -gt 0 ] || return 0
    {
        for item in "${WHITELIST[@]}"; do
            item_kind "$item" kind
            case "$kind" in
                ip) printf '%s\n' "$item" ;;
                domain) printf '%s\n' "${RESOLVED[$item]}" ;;
                url|file) cat "${LIST_SOURCE[$item]}" || return 1 ;;
            esac
        done
    } | LC_ALL=C sort -u > "${TX_DIR}/elements" || fail "无法整理白名单候选"
}

render_set() {
    printf '\n    %s %s {\n        type %s\n        elements = {\n%s        }\n    }\n' "$1" "$2" "$3" "$4"
}

compile_rules() {
    local output="$1" entry sport target dport snat mss ip key
    local dnat_elems="" masq_elems="" snat_elems=""
    local -a mss_keys=()
    local -A mss_elems=()
    for entry in "${FORWARDS[@]}"; do
        read -r sport target dport snat mss <<< "$entry"
        ip="$target"
        validate_ipv4 "$ip" || ip="${RESOLVED[$target]}"
        dnat_elems+="            ${sport} : ${ip} . ${dport},"$'\n'
        if [ "$snat" = - ]; then masq_elems+="            ${sport},"$'\n'
        else snat_elems+="            ${sport} : ${snat},"$'\n'
        fi
        if [ "$mss" != - ]; then
            [ -n "${mss_elems[$mss]:-}" ] || mss_keys+=("$mss")
            mss_elems["$mss"]+="            ${sport},"$'\n'
        fi
    done
    {
        printf '#!/usr/sbin/nft -f\n%s\n\n' "$NFT_INCLUDE_MARKER"
        printf 'table inet %s\ndelete table inet %s\n\n' "$TABLE_NAME" "$TABLE_NAME"
        printf 'table inet %s {' "$TABLE_NAME"
        if [ "${#WHITELIST[@]}" -gt 0 ]; then
            printf '\n    set whitelist {\n        type ipv4_addr\n        flags interval\n        auto-merge\n        elements = {\n'
            awk '{ printf "            %s,\n", $0 }' "${TX_DIR}/elements" || exit 1
            cat << 'EOF'
        }
    }

    chain admission {
        type filter hook prerouting priority -150; policy drop;
        ct state established,related accept
        iif "lo" accept
        ip saddr @whitelist accept
        icmpv6 type != echo-request accept
        udp sport 67 udp dport 68 accept
        ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept
    }
EOF
        fi
        if [ -n "$dnat_elems" ]; then
            render_set map dnat_map "inet_service : ipv4_addr . inet_service" "$dnat_elems"
            [ -z "$masq_elems" ] || render_set set masq_ports "inet_service" "$masq_elems"
            [ -z "$snat_elems" ] || render_set map snat_map "inet_service : ipv4_addr" "$snat_elems"
            for key in "${mss_keys[@]}"; do
                render_set set "mss_${key}_ports" "inet_service" "${mss_elems[$key]}"
            done
            cat << 'EOF'

    chain forward_dnat {
        type nat hook prerouting priority dstnat; policy accept;
        meta nfproto ipv4 meta l4proto { tcp, udp } fib daddr type local dnat ip to th dport map @dnat_map
    }

    chain forward_snat {
        type nat hook postrouting priority srcnat; policy accept;
        meta nfproto != ipv4 return
        ct status & dnat == 0 return
EOF
            [ -z "$masq_elems" ] || printf '        meta l4proto { tcp, udp } ct original proto-dst @masq_ports masquerade\n'
            [ -z "$snat_elems" ] || printf '        meta l4proto { tcp, udp } snat ip to ct original proto-dst map @snat_map\n'
            printf '    }\n'
            if [ "${#mss_keys[@]}" -gt 0 ]; then
                cat << 'EOF'

    chain forward_mss {
        type filter hook forward priority mangle; policy accept;
        meta l4proto != tcp return
        tcp flags != syn / syn,rst return
        ct status & dnat == 0 return
EOF
                for key in "${mss_keys[@]}"; do
                    mss="$key"
                    [ "$mss" != auto ] || mss="rt mtu"
                    printf '        meta l4proto tcp ct original proto-dst @mss_%s_ports tcp option maxseg size set %s\n' "$key" "$mss"
                done
                printf '    }\n'
            fi
        fi
        printf '}\n'
    } > "$output" || fail "无法生成 nftables 规则"
}

check_lockout() {
    local peer="${SSH_CONNECTION:-}"
    peer="${peer%% *}"
    peer="${peer#::ffff:}"
    [ "${#WHITELIST[@]}" -gt 0 ] && [ "${GATEWAY_ALLOW_LOCKOUT:-0}" != 1 ] && [ -n "$peer" ] || return 0
    validate_ipv4 "$peer" ||
        fail "当前 SSH 来源 ${peer} 无法被 IPv4 白名单覆盖；确认后可设置 GATEWAY_ALLOW_LOCKOUT=1 重试"
    awk -v peer="$peer" '
        function number(ip,    octets) {
            split(ip, octets, ".")
            return ((octets[1] * 256 + octets[2]) * 256 + octets[3]) * 256 + octets[4]
        }
        BEGIN { target = number(peer) }
        {
            bits = 32
            if (split($0, parts, "/") == 2) bits = parts[2] + 0
            size = 2 ^ (32 - bits)
            if (int(target / size) == int(number(parts[1]) / size)) { found = 1; exit }
        }
        END { exit !found }
    ' "${TX_DIR}/elements" && return 0
    fail "当前 SSH 来源 ${peer} 不在白名单中，应用后将无法建立新连接；确认后可设置 GATEWAY_ALLOW_LOCKOUT=1 重试"
}

install_file() {
    local source="$1" target="$2" mode="${3:-600}" tmp
    cmp -s "$source" "$target" && return 0
    tmp="$(mktemp "${target}.XXXXXX")" || return 1
    if cp "$source" "$tmp" && chmod "$mode" "$tmp" && mv "$tmp" "$target"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

publish_lists() {
    local name file
    if [ "${#LIST_STATE[@]}" -eq 0 ]; then
        rm -rf "$LISTS_DIR" || return 1
        return 0
    fi
    mkdir -p "$LISTS_DIR" || return 1
    for name in "${!LIST_STATE[@]}"; do
        case "${LIST_STATE[$name]}" in
            update) install_file "${TX_DIR}/lists/${name}" "${LISTS_DIR}/${name}" || return 1 ;;
            touch) touch "${LISTS_DIR}/${name}" || return 1 ;;
        esac
    done
    for file in "${LISTS_DIR}"/*.txt; do
        [ -f "$file" ] || continue
        [ -n "${LIST_STATE[${file##*/}]:-}" ] || rm -f "$file" || return 1
    done
}

nft_include_present() {
    grep -Eq "^[[:space:]]*include[[:space:]]+\"?${NFT_INCLUDE_DIR}/(\\*|${TABLE_NAME})\\.nft\"?;?[[:space:]]*$" \
        "$NFT_MAIN_CONFIG_FILE" 2>/dev/null
}

ensure_nft_include() {
    local candidate="${TX_DIR}/nftables.conf" mode="644"
    if ! nft_include_present; then
        if [ -f "$NFT_MAIN_CONFIG_FILE" ]; then
            mode="$(stat -c %a "$NFT_MAIN_CONFIG_FILE" 2>/dev/null || printf 644)"
            { cat "$NFT_MAIN_CONFIG_FILE"; printf '\n%s\ninclude "%s"\n' "$NFT_INCLUDE_MARKER" "$RULES_FILE"; } > "$candidate"
        else
            printf '%s\ninclude "%s"\n' "$NFT_INCLUDE_MARKER" "$RULES_FILE" > "$candidate"
        fi || fail "无法写入 nftables include"
        install_file "$candidate" "$NFT_MAIN_CONFIG_FILE" "$mode" || fail "无法写入 nftables include"
        log_info "已写入 nftables include：${NFT_MAIN_CONFIG_FILE}"
    fi
    systemctl is-enabled --quiet nftables.service 2>/dev/null && return 0
    systemctl enable nftables.service >/dev/null 2>&1 || fail "无法启用 nftables.service，重启后规则将丢失"
    log_info "已启用系统服务：nftables.service"
}

remove_nft_include() {
    local tmp
    [ -f "$NFT_MAIN_CONFIG_FILE" ] && grep -Fqx "$NFT_INCLUDE_MARKER" "$NFT_MAIN_CONFIG_FILE" || return 0
    tmp="$(mktemp "${NFT_MAIN_CONFIG_FILE}.XXXXXX")" || return 1
    if awk -v marker="$NFT_INCLUDE_MARKER" '
            $0 == marker { pending = 0; skip = 1; next }
            skip { skip = 0; next }
            $0 == "" { if (pending) print ""; pending = 1; next }
            { if (pending) { print ""; pending = 0 } print }
            END { if (pending) print "" }
        ' "$NFT_MAIN_CONFIG_FILE" > "$tmp" &&
        chmod --reference="$NFT_MAIN_CONFIG_FILE" "$tmp" &&
        mv "$tmp" "$NFT_MAIN_CONFIG_FILE"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

ensure_forwarding() {
    local current=""
    if [ "${#FORWARDS[@]}" -eq 0 ]; then
        rm -f "$SYSCTL_FILE" || fail "无法删除 IPv4 转发配置：${SYSCTL_FILE}"
        return 0
    fi
    mkdir -p "${SYSCTL_FILE%/*}" || fail "无法创建 IPv4 转发配置目录"
    printf 'net.ipv4.ip_forward=1\n' > "${TX_DIR}/sysctl.conf" || fail "无法生成 IPv4 转发配置"
    install_file "${TX_DIR}/sysctl.conf" "$SYSCTL_FILE" 644 || fail "无法写入 IPv4 转发配置：${SYSCTL_FILE}"
    { read -r current < /proc/sys/net/ipv4/ip_forward; } 2>/dev/null || true
    [ "$current" = 1 ] && return 0
    { printf '1\n' > /proc/sys/net/ipv4/ip_forward; } 2>/dev/null || fail "无法启用 IPv4 转发"
    log_info "已启用 IPv4 转发"
}

install_sync_units() {
    local script unit changed=0
    script="$(readlink -f "$0")" || fail "无法定位脚本路径"
    [ -f "$script" ] || fail "无法定位脚本文件：${script}"
    cat > "${TX_DIR}/${SYNC_SERVICE}" << EOF || fail "无法生成 systemd 单元"
[Unit]
Description=Gateway nftables sync
After=network-online.target nftables.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash "${script}" --sync
EOF
    cat > "${TX_DIR}/${SYNC_TIMER}" << EOF || fail "无法生成 systemd 单元"
[Unit]
Description=Gateway nftables sync timer

[Timer]
OnBootSec=1min
OnUnitActiveSec=10min
AccuracySec=5s
Unit=${SYNC_SERVICE}

[Install]
WantedBy=timers.target
EOF
    for unit in "$SYNC_SERVICE" "$SYNC_TIMER"; do
        if ! cmp -s "${TX_DIR}/${unit}" "${SYSTEMD_DIR}/${unit}"; then
            install_file "${TX_DIR}/${unit}" "${SYSTEMD_DIR}/${unit}" 644 || fail "无法写入 systemd 单元：${unit}"
            changed=1
        fi
    done
    [ "$changed" -eq 0 ] || systemctl daemon-reload >/dev/null 2>&1 || fail "systemd daemon-reload 失败"
    if systemctl is-enabled --quiet "$SYNC_TIMER" 2>/dev/null &&
        systemctl is-active --quiet "$SYNC_TIMER" 2>/dev/null; then
        return 0
    fi
    systemctl enable --now "$SYNC_TIMER" >/dev/null 2>&1 || fail "定时同步启用失败：${SYNC_TIMER}"
    log_info "已启用定时同步：${SYNC_TIMER}"
}

remove_sync_units() {
    local timer="${SYSTEMD_DIR}/${SYNC_TIMER}" service="${SYSTEMD_DIR}/${SYNC_SERVICE}"
    [ -e "$timer" ] || [ -e "$service" ] || return 0
    if [ -e "$timer" ]; then
        systemctl disable --now "$SYNC_TIMER" >/dev/null 2>&1 || fail "定时同步停用失败：${SYNC_TIMER}"
    fi
    rm -f "$timer" "$service" || fail "无法删除定时同步单元"
    systemctl daemon-reload >/dev/null 2>&1 || fail "systemd daemon-reload 失败"
    log_info "已移除定时同步：${SYNC_TIMER}"
}

teardown() {
    local has_table="${1:-auto}"
    if [ "$has_table" = auto ]; then
        if table_exists; then has_table=1; else has_table=0; fi
    fi
    remove_sync_units
    [ "$has_table" -eq 0 ] || nft delete table inet "$TABLE_NAME" >/dev/null 2>&1 || fail "无法删除 nftables 表：${TABLE_NAME}"
    remove_nft_include || fail "无法清理 nftables include"
    rm -f "$RULES_FILE" "$SYSCTL_FILE" || fail "无法删除网关规则文件"
    rm -rf "$STATE_DIR" || fail "无法删除状态目录：${STATE_DIR}"
}

commit_changes() {
    local candidate="${TX_DIR}/gateway.nft" output applied=0 name entry item
    if [ "${#FORWARDS[@]}" -eq 0 ] && [ "${#WHITELIST[@]}" -eq 0 ]; then
        teardown
        log_info "转发与白名单均已关闭，网关规则已全部移除"
        return 0
    fi
    refresh_sources
    if [ "$SYNC_MODE" = timer ] && [ "$SOURCES_CHANGED" -eq 0 ] && [ -f "$RULES_FILE" ] && table_exists; then
        for name in "${!LIST_STATE[@]}"; do
            [ "${LIST_STATE[$name]}" != touch ] || touch "${LISTS_DIR}/${name}" || fail "白名单副本刷新失败"
        done
        ensure_forwarding
        return 0
    fi
    build_elements
    check_lockout
    {
        for entry in "${FORWARDS[@]}"; do printf 'forward %s\n' "$entry"; done
        for item in "${WHITELIST[@]}"; do printf 'whitelist %s\n' "$item"; done
    } > "${TX_DIR}/state" || fail "无法写入状态候选"
    compile_rules "$candidate"
    if [ "$SYNC_MODE" = user ] || ! cmp -s "$candidate" "$RULES_FILE" || ! table_exists; then
        output="$(nft -f "$candidate" 2>&1)" || fail "规则应用失败，运行规则与持久规则保持不变：${output}"
        mkdir -p "$NFT_INCLUDE_DIR" || fail "无法创建目录：${NFT_INCLUDE_DIR}"
        install_file "$candidate" "$RULES_FILE" || fail "规则已生效但持久化失败；修复后请执行 --sync"
        applied=1
    fi
    install -d -m 700 "$STATE_DIR" || fail "无法创建状态目录：${STATE_DIR}"
    install_file "${TX_DIR}/state" "$STATE_FILE" || fail "规则已生效但状态持久化失败"
    install_file "${TX_DIR}/dns.cache" "$DNS_CACHE_FILE" || fail "规则已生效但解析缓存持久化失败"
    publish_lists || fail "规则已生效但白名单副本持久化失败"
    ensure_nft_include
    ensure_forwarding
    if [ "$NEED_SYNC" -eq 1 ]; then install_sync_units; else remove_sync_units; fi
    [ "$applied" -eq 0 ] || log_info "网关规则已应用：白名单 ${#WHITELIST[@]} 项，转发 ${#FORWARDS[@]} 条"
}

run_change() {
    SYNC_MODE="$1"
    require_root
    ensure_dependencies
    acquire_lock
    if [ "$SYNC_MODE" = timer ] && [ ! -f "$STATE_FILE" ]; then
        log_info "未配置网关规则，无需同步"
        return 0
    fi
    open_transaction
    load_state
    if [ "$SYNC_MODE" != timer ]; then
        [ "$SET_FORWARD" -eq 0 ] || FORWARDS=("${NEW_FORWARDS[@]}")
        [ "$SET_WHITELIST" -eq 0 ] || WHITELIST=("${NEW_WHITELIST[@]}")
    fi
    commit_changes
}

run_uninstall() {
    local path has_table=0 present=0
    require_root
    acquire_lock
    for path in "$STATE_DIR" "$RULES_FILE" "$SYSCTL_FILE" \
        "${SYSTEMD_DIR}/${SYNC_TIMER}" "${SYSTEMD_DIR}/${SYNC_SERVICE}"; do
        [ ! -e "$path" ] || present=1
    done
    ! grep -Fqx "$NFT_INCLUDE_MARKER" "$NFT_MAIN_CONFIG_FILE" 2>/dev/null || present=1
    if table_exists; then has_table=1; present=1; fi
    if [ "$present" -eq 0 ]; then
        log_info "网关已不存在，无需卸载"
        return 0
    fi
    teardown "$has_table"
    log_info "网关已卸载"
}

show_list() {
    local entry item kind count note sport target dport snat mss extra
    load_state
    if [ "${#FORWARDS[@]}" -eq 0 ] && [ "${#WHITELIST[@]}" -eq 0 ]; then
        printf '无\n'
        return 0
    fi
    load_dns_cache
    if [ "${#WHITELIST[@]}" -eq 0 ]; then
        printf '准入：全部放行\n'
    else
        printf '准入：白名单（%s 项）\n' "${#WHITELIST[@]}"
        for item in "${WHITELIST[@]}"; do
            item_kind "$item" kind
            note=""
            case "$kind" in
                domain) note="（解析：${CACHED_DNS[$item]:-}）" ;;
                url|file)
                    count="$(wc -l < "${LISTS_DIR}/$(list_copy_name "$item")" 2>/dev/null || true)"
                    note="（${count// /} 条）"
                    ;;
            esac
            printf -- '- %s%s\n' "$item" "$note"
        done
    fi
    [ "${#FORWARDS[@]}" -gt 0 ] || return 0
    printf '\n转发：\n'
    for entry in "${FORWARDS[@]}"; do
        read -r sport target dport snat mss <<< "$entry"
        extra=""
        validate_ipv4 "$target" || extra="解析：${CACHED_DNS[$target]:-}"
        [ "$snat" = - ] || extra+="${extra:+，}SNAT：${snat}"
        [ "$mss" = - ] || extra+="${extra:+，}MSS：${mss/auto/自动}"
        printf -- '- %s -> %s:%s%s\n' "$sport" "$target" "$dport" "${extra:+（${extra}）}"
    done
}

main() {
    local command="${1:-}"
    case "$command" in
        --help|-h|--list|--sync|-u|--uninstall)
            [ "$#" -eq 1 ] || fail "${command} 不接受额外参数"
            ;;
    esac
    case "$command" in
        --help|-h) show_help ;;
        --list) require_root; show_list ;;
        --forward|--whitelist) parse_declaration "$@"; run_change user ;;
        --sync) run_change timer ;;
        -u|--uninstall) run_uninstall ;;
        "") show_help; return 1 ;;
        *) fail "未知参数：${command}，请执行 --help 查看用法" ;;
    esac
}

main "$@"

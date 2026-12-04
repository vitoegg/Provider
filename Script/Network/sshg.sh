#!/bin/bash

set -o pipefail

SSHD_DROPIN="/etc/ssh/sshd_config.d/00-sshg.conf"
KEY_FILE="/root/.ssh/authorized_keys3"
ROOT_KEYS=(/root/.ssh/authorized_keys /root/.ssh/authorized_keys2)
SSH_CONFIG_CHANGED=0
SSHD_CFG="PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin prohibit-password
MaxAuthTries 3
MaxStartups 10:30:60
AuthorizedKeysFile .ssh/authorized_keys .ssh/authorized_keys2 .ssh/authorized_keys3
"

log_info() {
    printf '[INFO] %s\n' "$*"
}

fail() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

show_help() {
    printf '%s' "用法:
  sshg.sh --apply [config=ssh] [key='ssh-ed25519 AAAA...']
  sshg.sh --reset [config=ssh] [key='ssh-ed25519 AAAA...']
  sshg.sh --remove | -u, --uninstall
  sshg.sh -h, --help
"
}

parse_key() {
    [[ "$1" != *$'\n'* && "$1" =~ ^[[:space:]]*(ssh-ed25519|ssh-rsa)[[:blank:]]+([A-Za-z0-9+/=]+)([[:space:]]|$) ]] ||
        return 1
    REPLY="${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
}

has_key() {
    local target="$1" file line
    shift
    if [ -n "$target" ]; then
        parse_key "$target" || return 1
        target="$REPLY"
    fi
    for file in "$@"; do
        [ -s "$file" ] || continue
        while IFS= read -r line || [ -n "$line" ]; do
            parse_key "${line%%#*}" || continue
            if [ -z "$target" ] || [ "$REPLY" = "$target" ]; then
                return 0
            fi
        done < "$file"
    done
    return 1
}

acquire_lock() {
    command -v flock >/dev/null 2>&1 || fail "缺少依赖命令：flock"
    mkdir -p /run/sshg || fail "无法创建锁目录"
    exec 9>/run/sshg/lock || fail "无法创建锁文件"
    flock -w 5 9 || fail "检测到其他任务正在执行中，请稍后重试"
}

remove_key() {
    [ -e "$KEY_FILE" ] || [ -L "$KEY_FILE" ] || return 0
    rm -f "$KEY_FILE" || fail "无法删除托管密钥"
    log_info "已删除托管密钥"
}

write_key() {
    local key="$1" tmp
    if has_key "$key" "${ROOT_KEYS[@]}"; then
        remove_key
        return 0
    fi
    has_key "$key" "$KEY_FILE" && return 0
    mkdir -p "${KEY_FILE%/*}" || fail "无法创建密钥目录"
    chmod 700 "${KEY_FILE%/*}" 2>/dev/null || true
    tmp="$(mktemp "${KEY_FILE}.XXXXXX")" || fail "无法创建托管密钥临时文件"
    printf '%s\n' "$key" > "$tmp" || fail "无法写入托管密钥"
    chmod 600 "$tmp" 2>/dev/null || true
    mv "$tmp" "$KEY_FILE" || fail "无法安装托管密钥"
    log_info "已写入托管密钥"
}

write_ssh_config() {
    local sshd tmp
    SSH_CONFIG_CHANGED=0
    grep -Eiq '^[[:space:]]*Include[[:space:]]+"?/etc/ssh/sshd_config\.d/\*\.conf"?([[:space:]]|$)' \
        /etc/ssh/sshd_config 2>/dev/null || fail "sshd_config 未包含 /etc/ssh/sshd_config.d/*.conf"
    sshd="$(command -v sshd 2>/dev/null || true)"
    if [ -z "$sshd" ] && [ -x /usr/sbin/sshd ]; then
        sshd="/usr/sbin/sshd"
    fi
    [ -n "$sshd" ] || fail "未检测到 sshd"
    mkdir -p /run/sshd 2>/dev/null || true
    mkdir -p "${SSHD_DROPIN%/*}" || fail "无法创建 SSH 配置目录"
    if ! { [ -f "$SSHD_DROPIN" ] && printf '%s' "$SSHD_CFG" | cmp -s - "$SSHD_DROPIN" 2>/dev/null; }; then
        tmp="$(mktemp "${SSHD_DROPIN}.XXXXXX")" || fail "无法创建 SSH 配置临时文件"
        printf '%s' "$SSHD_CFG" > "$tmp" || fail "无法写入 SSH 配置"
        mv "$tmp" "$SSHD_DROPIN" || fail "无法安装 SSH 配置"
        SSH_CONFIG_CHANGED=1
    fi
    # sshd -T 只读真实路径，候选必须先落盘才能校验；失败时保留候选并停在此处。
    "$sshd" -T -C user=root,host=localhost,addr=127.0.0.1 2>/dev/null | awk '
        {
            k = tolower($1)
            $1 = ""
            sub(/^[ \t]+/, "")
            if (NR == FNR) {
                want[k] = $0
                n++
            } else {
                got[k] = $0
            }
        }
        END {
            if (!n) {
                exit 1
            }
            if (got["permitrootlogin"] == "without-password") {
                got["permitrootlogin"] = "prohibit-password"
            }
            for (k in want) {
                if (got[k] != want[k]) {
                    exit 1
                }
            }
        }
    ' "$SSHD_DROPIN" - || fail "SSH 生效配置不符合预期"
    if [ "$SSH_CONFIG_CHANGED" = "1" ]; then
        log_info "SSH 配置已应用"
    fi
}

remove_ssh_config() {
    SSH_CONFIG_CHANGED=0
    [ -e "$SSHD_DROPIN" ] || [ -L "$SSHD_DROPIN" ] || return 0
    rm -f "$SSHD_DROPIN" || fail "无法删除 SSH 配置"
    SSH_CONFIG_CHANGED=1
    log_info "SSH 配置已删除"
}

reload_ssh() {
    local unit
    command -v systemctl >/dev/null 2>&1 || fail "未检测到 systemctl，无法重载 SSH"
    for unit in ssh.service sshd.service; do
        systemctl is-active --quiet "$unit" >/dev/null 2>&1 || continue
        if ! systemctl reload "$unit" >/dev/null 2>&1 ||
           ! systemctl is-active --quiet "$unit" >/dev/null 2>&1; then
            fail "SSH 重载失败：$unit"
        fi
        log_info "SSH 已重载：$unit"
        return 0
    done
    fail "SSH 服务未运行，请执行：systemctl status ssh.service sshd.service"
}

admission_auth() {
    local managed="$1" key="$2" cfg="$3"
    has_key "" "${ROOT_KEYS[@]}" && return 0
    case "$managed" in
        set)
            has_key "$key" "$KEY_FILE" ||
                printf '[WARNING] %s\n' "提交后 root 仅保留本次提供的公钥，请确认该公钥可用" >&2
            ;;
        keep)
            [ "$cfg" = "0" ] || has_key "" "$KEY_FILE" || fail "未检测到 root SSH 公钥"
            ;;
        remove)
            [ "$cfg" = "0" ] || fail "未检测到 root SSH 公钥"
            has_key "" "$KEY_FILE" || return 0
            [ "${SSHG_ALLOW_LOCKOUT:-0}" = "1" ] ||
                fail "移除托管公钥后 root 将没有可用公钥；如确认请设置 SSHG_ALLOW_LOCKOUT=1 重试"
            ;;
    esac
}

main() {
    local action="" key="" arg key_seen=0 cfg_seen=0 managed="keep"
    case "${1:-}" in
        --apply|--reset|--remove)
            action="${1#--}"
            shift
            ;;
        -u|--uninstall)
            action="remove"
            shift
            ;;
        -h|--help)
            show_help
            return 0
            ;;
        "")
            show_help
            return 1
            ;;
        *)
            fail "未知操作：$1"
            ;;
    esac

    if [ "$action" = "remove" ]; then
        [ "$#" -eq 0 ] || fail "动作 --remove 不接受参数"
        action="reset"
    fi

    for arg in "$@"; do
        case "$arg" in
            key=*)
                key_seen=1
                key="${arg#key=}"
                key="${key#"${key%%[![:space:]]*}"}"
                key="${key%"${key##*[![:space:]]}"}"
                ;;
            config=ssh)
                cfg_seen=1
                ;;
            config=*)
                fail "配置参数无效"
                ;;
            *)
                fail "未知参数: $arg"
                ;;
        esac
    done

    if [ "$key_seen" = "1" ]; then
        parse_key "$key" || fail "SSH 公钥格式无效"
    fi
    if [ "$action" = "apply" ] && [ "$key_seen$cfg_seen" = "00" ]; then
        fail "没有需要执行的操作"
    fi

    (( EUID == 0 )) || fail "此操作必须以 root 权限运行"
    acquire_lock

    if [ "$key_seen" = "1" ]; then
        managed="set"
    elif [ "$action" = "reset" ]; then
        managed="remove"
    fi

    admission_auth "$managed" "$key" "$cfg_seen"
    if [ "$managed" = "set" ]; then
        write_key "$key"
    elif [ "$managed" = "remove" ]; then
        remove_key
    fi
    if [ "$cfg_seen" = "1" ]; then
        write_ssh_config
    elif [ "$action" = "reset" ]; then
        remove_ssh_config
    fi
    [ "$SSH_CONFIG_CHANGED" = "0" ] || reload_ssh
}

main "$@"

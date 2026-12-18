#!/bin/bash

set -o pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

readonly NGINX_CONF="/etc/nginx/nginx.conf"
readonly CA_BUNDLE="/etc/ssl/certs/ca-certificates.crt"
readonly RELOAD_PATH="/etc/systemd/system/nginx-cert-reload.path"
readonly RELOAD_SVC="/etc/systemd/system/nginx-cert-reload.service"

PORT="" DOMAIN="" UPSTREAM="" CERT_PATH="" KEY_PATH="" PATH_SEG="" UA_REGEX=""
UNINSTALL=0

log_info() { printf '[INFO] %s\n' "$*"; }
fail()     { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

show_help() {
    cat <<'EOF'
用法:
  emby.sh --port PORT --domain DOMAIN --upstream HOST --cert-path FILE --key-path FILE [--path /PREFIX] [--ua REGEX]
  emby.sh -u, --uninstall
  emby.sh -h, --help
EOF
}

parse_args() {
    local k v
    while [ "$#" -gt 0 ]; do
        k="$1"
        case "$k" in
            -h|--help)      show_help; exit 0 ;;
            -u|--uninstall) UNINSTALL=1; shift; continue ;;
            --*=*)          v="${k#*=}"; k="${k%%=*}"; shift ;;
            --*)            [ "$#" -ge 2 ] || fail "${k} 缺少参数"; v="$2"; shift 2 ;;
            *)              fail "未知参数：$k" ;;
        esac
        case "$k" in
            --port)      [ -z "$PORT" ] || fail "重复参数：$k"; PORT="$v" ;;
            --domain)    [ -z "$DOMAIN" ] || fail "重复参数：$k"; DOMAIN="$v" ;;
            --upstream)  [ -z "$UPSTREAM" ] || fail "重复参数：$k"; UPSTREAM="$v" ;;
            --cert-path) [ -z "$CERT_PATH" ] || fail "重复参数：$k"; CERT_PATH="$v" ;;
            --key-path)  [ -z "$KEY_PATH" ] || fail "重复参数：$k"; KEY_PATH="$v" ;;
            --path)      [ -z "$PATH_SEG" ] || fail "重复参数：$k"; v="${v#/}"; v="${v%/}"; [ -n "$v" ] || fail "无效的 --path"; PATH_SEG="$v" ;;
            --ua)        [ -z "$UA_REGEX" ] || fail "重复参数：$k"; UA_REGEX="$v" ;;
            *)           fail "未知参数：$k" ;;
        esac
    done
    if [ "$UNINSTALL" -eq 1 ]; then
        [ -z "${PORT}${DOMAIN}${UPSTREAM}${CERT_PATH}${KEY_PATH}${PATH_SEG}${UA_REGEX}" ] ||
            fail "卸载参数不能与配置参数混用"
        return 0
    fi
    [[ "$PORT" =~ ^[0-9]+$ ]] && [ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || fail "无效的 --port：$PORT"
    [[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+$ && "$DOMAIN" == *.* && "$DOMAIN" != *..* ]] || fail "无效的 --domain：$DOMAIN"
    [[ "$UPSTREAM" =~ ^[A-Za-z0-9.-]+$ && "$UPSTREAM" == *.* && "$UPSTREAM" != *..* ]] || fail "无效的 --upstream：$UPSTREAM"
    [ -s "$CERT_PATH" ] || fail "证书文件不存在或为空：$CERT_PATH"
    [ -s "$KEY_PATH" ] || fail "私钥文件不存在或为空：$KEY_PATH"
    if [ -n "$PATH_SEG" ]; then
        [[ "$PATH_SEG" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ && "$PATH_SEG" != *..* ]] || fail "无效的 --path：$PATH_SEG"
    fi
    if [ -n "$UA_REGEX" ]; then
        [[ "$UA_REGEX" != *$'\n'* && "$UA_REGEX" != *$'\r'* && "$UA_REGEX" != *[\"\;\{\}]* ]] || fail "无效的 --ua：$UA_REGEX"
    fi
}

ensure_dependencies() {
    local missing=()
    [ -x /usr/sbin/nginx ] || missing+=(nginx)
    [ -s "$CA_BUNDLE" ] || missing+=(ca-certificates)
    command -v ss >/dev/null 2>&1 || missing+=(iproute2)
    [ "${#missing[@]}" -gt 0 ] || return 0
    log_info "正在安装缺失依赖：${missing[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || fail "软件包索引更新失败"
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}" >/dev/null 2>&1 ||
        fail "依赖安装失败：${missing[*]}"
    log_info "已安装依赖：${missing[*]}"
}

write_if_changed() {
    local target="$1" src="$2" tmp
    [ -f "$target" ] && cmp -s "$src" "$target" && return 1
    mkdir -p "$(dirname "$target")" || fail "无法创建目录：$(dirname "$target")"
    tmp="$(mktemp "${target}.XXXXXX")" || fail "无法创建临时文件：$target"
    install -m 0644 "$src" "$tmp" && mv -f "$tmp" "$target" || { rm -f "$tmp"; fail "发布文件失败：$target"; }
    return 0
}

render_nginx_conf() {
    local prefix="" rw="" sub_target="https://\$http_host" redir_root="" ua_block=""
    if [ -n "$PATH_SEG" ]; then
        prefix="/${PATH_SEG}"
        rw="            rewrite ^/${PATH_SEG}(/.*)$ \$1 break;"$'\n'
        sub_target="https://\$http_host/${PATH_SEG}"
        redir_root="        proxy_redirect /                       /${PATH_SEG}/;"$'\n'
    fi
    if [ -n "$UA_REGEX" ]; then
        ua_block=$'\n'"        if (\$http_user_agent !~ \"${UA_REGEX}\") {"$'\n'"            return 444;"$'\n'"        }"$'\n'
    fi

    cat <<EOF
user www-data;
worker_processes 1;
worker_rlimit_nofile 65535;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log warn;

events {
    worker_connections 2048;
    multi_accept on;
}

http {
    sendfile on;
    tcp_nopush off;
    tcp_nodelay on;
    server_tokens off;
    keepalive_timeout 65;
    access_log off;

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    map \$http_upgrade \$connection_upgrade {
        default upgrade;
        ''      '';
    }

    limit_req_zone  \$binary_remote_addr zone=emby_auth:2m rate=10r/m;
    limit_req_zone  \$binary_remote_addr zone=emby_meta:2m rate=5r/s;
    limit_conn_zone \$binary_remote_addr zone=emby_conn:2m;

    upstream emby_upstream {
        server ${UPSTREAM}:443 max_fails=3 fail_timeout=10s;
        keepalive 32;
        keepalive_timeout 60s;
        keepalive_requests 1000;
    }

    server {
        listen ${PORT} ssl http2 default_server;
        listen [::]:${PORT} ssl http2 default_server;
        ssl_reject_handshake on;
    }

    server {
        listen ${PORT} ssl http2;
        listen [::]:${PORT} ssl http2;
        server_name ${DOMAIN};

        ssl_certificate     ${CERT_PATH};
        ssl_certificate_key ${KEY_PATH};
${ua_block}
        client_max_body_size 0;
        limit_conn emby_conn 64;
        limit_conn_status 429;
        limit_req_status 429;

        proxy_http_version 1.1;
        proxy_ssl_server_name on;
        proxy_ssl_name ${UPSTREAM};
        proxy_ssl_verify on;
        proxy_ssl_trusted_certificate ${CA_BUNDLE};
        proxy_ssl_verify_depth 3;
        proxy_ssl_session_reuse on;

        proxy_set_header Host ${UPSTREAM};
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
        proxy_set_header X-Forwarded-For "";
        proxy_set_header X-Real-IP "";
        proxy_hide_header X-Powered-By;

        proxy_redirect https://${UPSTREAM}/ ${sub_target}/;
        proxy_redirect http://${UPSTREAM}/  ${sub_target}/;
${redir_root}
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_cache off;
        proxy_ignore_client_abort off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_connect_timeout 10s;

        location ~* ^${prefix}/(emby/)?(System/Ext/ServerDomains/?\$|api/danmu/) {
            return 404;
        }

        location ~* ^${prefix}/(emby/)?(System/Info(/Public)?|Items/[^/]+/PlaybackInfo|Users/[^/]+/Items/[^/]+)\$ {
            limit_req zone=emby_meta burst=20 nodelay;
${rw}            proxy_set_header Host ${UPSTREAM};
            proxy_set_header Connection "";
            proxy_set_header X-Forwarded-For "";
            proxy_set_header X-Real-IP "";
            proxy_set_header Accept-Encoding "";
            sub_filter_types application/json;
            sub_filter 'https://${UPSTREAM}' '${sub_target}';
            sub_filter 'http://${UPSTREAM}'  '${sub_target}';
            sub_filter_once off;
            proxy_pass https://emby_upstream;
        }

        location ~* ^${prefix}/(emby/)?Users/AuthenticateByName\$ {
            limit_req zone=emby_auth burst=5 nodelay;
${rw}            proxy_pass https://emby_upstream;
        }

        location ~* ^${prefix}/(emby/)?(Items|Users)/[^/]+/Images/ {
${rw}            proxy_intercept_errors on;
            error_page 301 302 = @img_follow;
            proxy_pass https://emby_upstream;
        }

        location @img_follow {
            internal;
            set \$img_loc \$upstream_http_location;
            if (\$img_loc !~ "^/img/") {
                return 302 \$img_loc;
            }
            proxy_pass https://emby_upstream\$img_loc;
        }

        location ~* ^${prefix}/(emby|Users|img|play|Videos|Items|Shows|Sessions|System|Audio|Subtitles|embywebsocket|socket)(/|\$) {
${rw}            proxy_pass https://emby_upstream;
        }

        location / {
            return 444;
        }
    }
}
EOF
}

apply_config() (
    local stage old_port="" nginx_changed=0 unit_changed=0
    stage="$(mktemp -d /tmp/emby-stage.XXXXXX)" || fail "无法创建暂存目录"
    trap 'rm -rf "$stage"' EXIT

    old_port="$(sed -n 's/^[[:space:]]*listen \([0-9][0-9]*\) ssl.*/\1/p' "$NGINX_CONF" 2>/dev/null | head -n 1)"
    render_nginx_conf > "$stage/nginx.conf"

    cat > "$stage/reload.path" <<EOF
[Unit]
Description=Watch Emby TLS certificate updates

[Path]
PathChanged=${CERT_PATH}
Unit=nginx-cert-reload.service

[Install]
WantedBy=multi-user.target
EOF

    cat > "$stage/reload.service" <<'EOF'
[Unit]
Description=Reload Nginx after TLS certificate update
After=nginx.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c '/usr/sbin/nginx -t && /bin/systemctl reload nginx'
EOF

    if ! cmp -s "$stage/nginx.conf" "$NGINX_CONF" 2>/dev/null; then
        if ss -H -lntup "sport = :$PORT" 2>/dev/null | grep -v '"nginx"' | grep -q .; then
            fail "端口 ${PORT} 已被其它服务占用"
        fi
        /usr/sbin/nginx -t -c "$stage/nginx.conf" >/dev/null 2>&1 || fail "Nginx 配置预检失败"
        write_if_changed "$NGINX_CONF" "$stage/nginx.conf" && nginx_changed=1 || true
    fi
    rm -f /etc/nginx/conf.d/emby.conf /etc/nginx/sites-enabled/default

    write_if_changed "$RELOAD_PATH" "$stage/reload.path" && unit_changed=1 || true
    write_if_changed "$RELOAD_SVC" "$stage/reload.service" && unit_changed=1 || true
    if [ "$unit_changed" -eq 1 ]; then
        systemctl daemon-reload >/dev/null 2>&1 || fail "systemd daemon-reload 失败"
    fi

    if [ "$nginx_changed" -eq 0 ] && [ "$unit_changed" -eq 0 ] &&
        systemctl is-active --quiet nginx.service nginx-cert-reload.path 2>/dev/null; then
        return 0
    fi

    systemctl enable nginx.service nginx-cert-reload.path >/dev/null 2>&1 || fail "无法启用服务"
    if ! systemctl is-active --quiet nginx.service 2>/dev/null || [ "$old_port" != "$PORT" ]; then
        systemctl restart nginx.service >/dev/null 2>&1 || fail "Nginx 启动失败"
    elif [ "$nginx_changed" -eq 1 ]; then
        systemctl reload nginx.service >/dev/null 2>&1 || fail "Nginx 重载失败"
    fi
    if [ "$unit_changed" -eq 1 ] || ! systemctl is-active --quiet nginx-cert-reload.path 2>/dev/null; then
        systemctl restart nginx-cert-reload.path >/dev/null 2>&1 || fail "证书监听单元启动失败"
    fi
    systemctl is-active --quiet nginx.service nginx-cert-reload.path || fail "Emby 反代服务未运行"
)

uninstall_emby() {
    if [ ! -x /usr/sbin/nginx ] && [ ! -e "$RELOAD_PATH" ] && [ ! -e "$RELOAD_SVC" ]; then
        log_info "Emby 反代已不存在，无需卸载"
        return 0
    fi
    systemctl disable --now nginx-cert-reload.path nginx.service >/dev/null 2>&1 || true
    rm -f "$RELOAD_PATH" "$RELOAD_SVC"
    systemctl daemon-reload >/dev/null 2>&1 || true
    if dpkg-query -W -f='${db:Status-Abbrev}' nginx 2>/dev/null | grep -q '^ii '; then
        DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq nginx nginx-common >/dev/null 2>&1 || fail "卸载 Nginx 失败"
        rm -rf /etc/nginx
    fi
    log_info "Emby 反代已卸载"
}

main() {
    parse_args "$@"
    [ "$(id -u)" = "0" ] || fail "此操作必须以 root 权限运行"
    command -v apt-get >/dev/null 2>&1 || fail "仅支持 Debian/Ubuntu apt-get 环境"
    command -v systemctl >/dev/null 2>&1 || fail "未检测到 systemd"
    if [ "$UNINSTALL" -eq 1 ]; then
        uninstall_emby
        return 0
    fi
    ensure_dependencies
    apply_config || return 1
    log_info "Emby 反代已运行，入口：https://${DOMAIN}:${PORT}${PATH_SEG:+/${PATH_SEG}} -> https://${UPSTREAM}"
}

main "$@"

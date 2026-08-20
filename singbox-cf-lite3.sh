#!/usr/bin/env bash
set -euo pipefail

# ═══════════════════════════════════════════════════════════
#  sing-box-cf-lite — 六协议版
#
#  Cloudflare:
#    VLESS+WS
#    Trojan+WS
#    VMess+WS
#
#  Direct:
#    VLESS+Reality
#    Hysteria2
#    TUIC
#
#  支持:
#    systemd / OpenRC
#    Cloudflare DNS
#    Cloudflare SSL Flexible
#    Cloudflare Origin Rules
#    低内存 / 128M swap
#    订阅链接
#    端口修改
#    WS 路径修改
#    Reality 密钥重生成
#    Hysteria2/TUIC 密码重生成
#
# ═══════════════════════════════════════════════════════════

set +H

# ─────────────────────────────────────────────────────────
# 常量
# ─────────────────────────────────────────────────────────

SINGBOX_CONF_DIR="/etc/sing-box/conf"
SINGBOX_BINARY="/usr/local/bin/sing-box"
SINGBOX_WORK_DIR="/etc/sing-box"

STATE_DIR="/etc/singbox-cf-lite"
STATE_PATH="$STATE_DIR/state.json"
CF_ACCOUNT_PATH="$STATE_DIR/cf_account.json"

LAST_LINKS_PATH="$(pwd)/sb_cf_lite_last_links.txt"

CF_API="https://api.cloudflare.com/client/v4"
MANAGED_PREFIX="sb-cf-lite "

SINGBOX_MINI_URL="${SINGBOX_MINI_URL:-}"
SINGBOX_OFFICIAL_API="https://api.github.com/repos/SagerNet/sing-box/releases/latest"

CF_PROTOCOLS=(
    vless_ws
    trojan_ws
    vmess_ws
)

DIRECT_PROTOCOLS=(
    reality
    hysteria2
    tuic
)

declare -A PROTO_SUFFIX=(
    [vless_ws]="vl"
    [trojan_ws]="tr"
    [vmess_ws]="vm"
    [reality]="reality"
    [hysteria2]="hy2"
    [tuic]="tuic"
)

declare -A PROTO_LABEL=(
    [vless_ws]="VLESS+WS(CF)"
    [trojan_ws]="Trojan+WS(CF)"
    [vmess_ws]="VMess+WS(CF)"
    [reality]="VLESS+Reality"
    [hysteria2]="Hysteria2"
    [tuic]="TUIC"
)

# Cloudflare HTTP/HTTPS 代理端口
CF_EDGE_PORTS="443 2053 2083 2087 2096 8443"

# 直连 TLS
DIRECT_TLS_DIR="$SINGBOX_WORK_DIR/tls"
DIRECT_CERT_PATH="$DIRECT_TLS_DIR/server.crt"
DIRECT_KEY_PATH="$DIRECT_TLS_DIR/server.key"

REALITY_KEY_PATH="$STATE_DIR/reality_key.json"

# OpenRC
SINGBOX_OPENRC_SCRIPT="/etc/init.d/sing-box"

INIT_SYSTEM=""

CF_EMAIL=""
CF_KEY=""

# ─────────────────────────────────────────────────────────
# 基础输出
# ─────────────────────────────────────────────────────────

die() {
    printf '\033[31m✗ %s\033[0m\n' "$*" >&2
    exit 1
}

ok() {
    printf '\033[32m✓\033[0m %s\n' "$*" >&2
}

info() {
    printf '\033[36m·\033[0m %s\n' "$*" >&2
}

warn() {
    printf '\033[33m! %s\033[0m\n' "$*" >&2
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "缺少依赖: $1"
}

# ─────────────────────────────────────────────────────────
# 随机数据
# ─────────────────────────────────────────────────────────

gen_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 24
    else
        od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
    fi
}

gen_uuid() {
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    elif command -v uuidgen >/dev/null 2>&1; then
        uuidgen | tr '[:upper:]' '[:lower:]'
    else
        die "无法生成 UUID，请安装 uuidgen"
    fi
}

# ─────────────────────────────────────────────────────────
# URL 编码
# ─────────────────────────────────────────────────────────

urlencode() {
    local s="$1"
    local c
    local i

    for ((i=0; i<${#s}; i++)); do
        c="${s:i:1}"

        case "$c" in
            [a-zA-Z0-9.~_-])
                printf '%s' "$c"
                ;;
            *)
                printf '%%%02X' "'$c"
                ;;
        esac
    done
}

# ─────────────────────────────────────────────────────────
# 端口
# ─────────────────────────────────────────────────────────

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] &&
        (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

require_port() {
    valid_port "$1" ||
        die "无效端口: $1（1-65535）"
}

port_free() {
    local p="$1"

    ! ss -H -lntup 2>/dev/null |
        grep -qE "([.:])${p}[[:space:]]"
}

get_listening_ports() {
    ss -tlnH 2>/dev/null |
        awk '{print $4}' |
        grep -oE '[0-9]+$' |
        sort -un |
        tr '\n' ' '
}

rand_port() {
    local existing="$1"
    local p

    while true; do
        p=$((RANDOM % 50000 + 10000))

        if ! echo "$existing" | grep -qw "$p"; then
            echo "$p"
            return
        fi
    done
}

# ─────────────────────────────────────────────────────────
# 内存 / Swap
# ─────────────────────────────────────────────────────────

get_mem_mb() {
    local mem

    mem=$(free -m 2>/dev/null |
        awk '/Mem:/{print $2}')

    if [[ -z "$mem" || "$mem" == "0" ]]; then
        mem=999
    fi

    echo "$mem"
}

has_swap() {
    awk '
        NR > 1 && $1 != "" {
            found=1
        }
        END {
            exit !found
        }
    ' /proc/swaps 2>/dev/null
}

ensure_swap() {
    local mem

    mem=$(get_mem_mb)

    if [[ "$mem" -ge 128 ]]; then
        return 0
    fi

    if has_swap; then
        info "检测到低内存 ${mem}MB，但系统已有 swap"
        return 0
    fi

    info "低内存 ${mem}MB，创建 128M swap..."

    if command -v fallocate >/dev/null 2>&1; then
        fallocate -l 128M /swapfile 2>/dev/null || true
    fi

    if [[ ! -s /swapfile ]]; then
        dd if=/dev/zero of=/swapfile \
            bs=1M count=128 \
            status=none 2>/dev/null || true
    fi

    if [[ -s /swapfile ]]; then
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1 || true

        if swapon /swapfile >/dev/null 2>&1; then
            ok "128M swap 已启用"

            if ! grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab 2>/dev/null; then
                echo '/swapfile none swap sw 0 0' >> /etc/fstab
            fi
        else
            warn "swap 启用失败"
        fi
    else
        warn "swap 文件创建失败"
    fi
}

# ─────────────────────────────────────────────────────────
# init 检测
# ─────────────────────────────────────────────────────────

detect_init() {
    if command -v systemctl >/dev/null 2>&1 &&
       systemctl --version >/dev/null 2>&1; then

        INIT_SYSTEM="systemd"

    elif command -v rc-service >/dev/null 2>&1; then

        INIT_SYSTEM="openrc"

    else
        die "不支持的 init 系统，需要 systemd 或 OpenRC"
    fi
}

# ─────────────────────────────────────────────────────────
# 包管理
# ─────────────────────────────────────────────────────────

install_deps() {
    local missing=()

    command -v curl >/dev/null 2>&1 ||
        missing+=(curl)

    command -v openssl >/dev/null 2>&1 ||
        missing+=(openssl)

    command -v jq >/dev/null 2>&1 ||
        missing+=(jq)

    command -v ss >/dev/null 2>&1 ||
        missing+=(iproute2)

    [[ ${#missing[@]} -eq 0 ]] && return 0

    echo "需要安装依赖: ${missing[*]}"

    if command -v apk >/dev/null 2>&1; then
        apk add --no-cache "${missing[@]}"

    elif command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq
        apt-get install -y -qq "${missing[@]}"

    elif command -v yum >/dev/null 2>&1; then
        yum install -y "${missing[@]}"

    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y "${missing[@]}"

    else
        die "无法自动安装依赖: ${missing[*]}"
    fi
}

# ─────────────────────────────────────────────────────────
# 公网 IP
# ─────────────────────────────────────────────────────────

get_public_ip() {
    local ip

    for url in \
        "https://api.ipify.org" \
        "https://ipv4.icanhazip.com" \
        "https://ifconfig.me/ip"
    do
        ip=$(curl -sf --max-time 8 "$url" 2>/dev/null || true)

        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done

    die "获取公网 IPv4 失败"
}

# ─────────────────────────────────────────────────────────
# 网络模式
# ─────────────────────────────────────────────────────────

detect_nat() {
    local public_ip="$1"

    if ip addr show 2>/dev/null |
        grep -qE "inet ${public_ip}/"; then
        echo "direct"
    else
        echo "nat"
    fi
}

net_mode_label() {
    if [[ "$1" == "direct" ]]; then
        echo "直连"
    else
        echo "NAT"
    fi
}

prompt_net_mode() {
    local detected="$1"
    local ans

    echo
    info "网络探测结果: $(net_mode_label "$detected")"

    if [[ "$detected" == "nat" ]]; then
        echo "如果公网端口能够直接映射到本机，请选择直连。"
    else
        echo "如果本机位于软路由/NAT 后面，请选择 NAT。"
    fi

    read -rp "模式 [1=直连, 2=NAT, 回车=自动]: " ans

    case "$ans" in
        1)
            echo direct
            ;;
        2)
            echo nat
            ;;
        "")
            echo "$detected"
            ;;
        *)
            die "无效选项"
            ;;
    esac
}

# ─────────────────────────────────────────────────────────
# Cloudflare API
# ─────────────────────────────────────────────────────────

cf_call() {
    local method="$1"
    local endpoint="$2"
    local data="${3:-}"

    local args=(
        -s
        -f
        -X "$method"
        -H "X-Auth-Email: $CF_EMAIL"
        -H "X-Auth-Key: $CF_KEY"
        -H "Content-Type: application/json"
    )

    [[ -n "$data" ]] &&
        args+=(-d "$data")

    curl "${args[@]}" "${CF_API}${endpoint}"
}

cf_call_raw() {
    local method="$1"
    local endpoint="$2"
    local data="${3:-}"

    local args=(
        -s
        -X "$method"
        -H "X-Auth-Email: $CF_EMAIL"
        -H "X-Auth-Key: $CF_KEY"
        -H "Content-Type: application/json"
    )

    [[ -n "$data" ]] &&
        args+=(-d "$data")

    curl "${args[@]}" "${CF_API}${endpoint}"
}

# ─────────────────────────────────────────────────────────
# Cloudflare 凭据
# ─────────────────────────────────────────────────────────

load_cf_account() {
    [[ -f "$CF_ACCOUNT_PATH" ]] || return 1

    CF_EMAIL=$(jq -r '.email // ""' "$CF_ACCOUNT_PATH")
    CF_KEY=$(jq -r '.api_key // ""' "$CF_ACCOUNT_PATH")

    [[ -n "$CF_EMAIL" && -n "$CF_KEY" ]]
}

save_cf_account() {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"

    jq -n \
        --arg e "$CF_EMAIL" \
        --arg k "$CF_KEY" \
        '{email:$e,api_key:$k}' \
        > "$CF_ACCOUNT_PATH"

    chmod 600 "$CF_ACCOUNT_PATH"
}

cf_verify_credentials() {
    local r

    r=$(curl -s \
        --max-time 15 \
        -X GET \
        "${CF_API}/user/tokens/verify" \
        -H "X-Auth-Email: $CF_EMAIL" \
        -H "X-Auth-Key: $CF_KEY" \
        -H "Content-Type: application/json" \
        2>/dev/null || true)

    if echo "$r" |
        jq -e '.success == true' >/dev/null 2>&1; then
        return 0
    fi

    r=$(curl -s \
        --max-time 15 \
        -X GET \
        "${CF_API}/zones?per_page=1" \
        -H "X-Auth-Email: $CF_EMAIL" \
        -H "X-Auth-Key: $CF_KEY" \
        -H "Content-Type: application/json" \
        2>/dev/null || true)

    echo "$r" |
        jq -e '.success == true' >/dev/null 2>&1
}

prompt_cf() {
    if load_cf_account; then

        local masked

        if [[ ${#CF_KEY} -gt 10 ]]; then
            masked="${CF_KEY:0:6}...${CF_KEY: -4}"
        else
            masked="******"
        fi

        read -rp \
            "复用已保存 CF 凭据 ($CF_EMAIL, Key=$masked)? [Y/n]: " ans

        if [[ "${ans,,}" =~ ^(y|yes)?$ ]]; then

            if cf_verify_credentials; then
                ok "CF 凭据验证通过"
                return 0
            fi

            warn "保存的 CF 凭据验证失败"
        fi
    fi

    while true; do

        read -rp "Cloudflare 邮箱: " CF_EMAIL ||
            die "输入中断"

        read -rsp "Cloudflare Global API Key: " CF_KEY ||
            die "输入中断"

        echo

        if [[ -z "$CF_EMAIL" || -z "$CF_KEY" ]]; then
            warn "邮箱和 API Key 不能为空"
            continue
        fi

        echo -n "验证 CF 凭据... "

        if cf_verify_credentials; then
            echo "通过"
            save_cf_account
            return 0
        fi

        echo "失败"
    done
}

# ─────────────────────────────────────────────────────────
# Cloudflare Zone / DNS
# ─────────────────────────────────────────────────────────

cf_find_zone() {
    local domain="$1"
    local zones
    local zone_name
    local zone_id

    local best_name=""
    local best_id=""

    zones=$(
        cf_call GET "/zones?per_page=100" |
            jq -r '.result[]? | "\(.name) \(.id)"'
    )

    while IFS=' ' read -r zone_name zone_id; do

        [[ -z "$zone_name" ]] && continue

        if [[ "$domain" == "$zone_name" ||
              "$domain" == *".$zone_name" ]]; then

            if [[ ${#zone_name} -gt ${#best_name} ]]; then
                best_name="$zone_name"
                best_id="$zone_id"
            fi
        fi

    done <<< "$zones"

    [[ -n "$best_id" ]] || return 1

    echo "$best_id"
}

cf_get_dns() {
    cf_call GET \
        "/zones/$1/dns_records?type=A&name=$2" |
        jq '.result[0] // empty'
}

cf_upsert_dns() {
    local zone_id="$1"
    local domain="$2"
    local ip="$3"

    local payload
    local existing
    local rid

    payload=$(
        jq -n \
            --arg n "$domain" \
            --arg c "$ip" \
            '{
                type:"A",
                name:$n,
                content:$c,
                proxied:true,
                ttl:1
            }'
    )

    existing=$(cf_get_dns "$zone_id" "$domain")

    if [[ -n "$existing" ]]; then

        rid=$(echo "$existing" | jq -r '.id')

        cf_call PUT \
            "/zones/${zone_id}/dns_records/${rid}" \
            "$payload" |
            jq -r '.result.id'

    else

        cf_call POST \
            "/zones/${zone_id}/dns_records" \
            "$payload" |
            jq -r '.result.id'
    fi
}

# ─────────────────────────────────────────────────────────
# Cloudflare SSL
# ─────────────────────────────────────────────────────────

cf_get_ssl() {
    cf_call GET \
        "/zones/$1/settings/ssl" |
        jq -r '.result.value // ""'
}

cf_set_ssl() {
    cf_call PATCH \
        "/zones/$1/settings/ssl" \
        "$(jq -n --arg v "$2" '{value:$v}')" \
        >/dev/null
}

# ─────────────────────────────────────────────────────────
# Cloudflare Security
# ─────────────────────────────────────────────────────────

cf_get_security_level() {
    cf_call GET \
        "/zones/$1/settings/security_level" |
        jq -r '.result.value // ""'
}

cf_set_security_level() {
    cf_call PATCH \
        "/zones/$1/settings/security_level" \
        "$(jq -n --arg v "$2" '{value:$v}')" \
        >/dev/null
}

cf_get_browser_check() {
    cf_call GET \
        "/zones/$1/settings/browser_check" |
        jq -r '.result.value // ""'
}

cf_set_browser_check() {
    cf_call PATCH \
        "/zones/$1/settings/browser_check" \
        "$(jq -n --arg v "$2" '{value:$v}')" \
        >/dev/null
}

cf_get_bot_management() {
    cf_call_raw GET \
        "/zones/$1/bot_management" |
        jq '.result // {}'
}

cf_set_bot_fight_off() {
    local zone_id="$1"

    cf_call_raw PUT \
        "/zones/${zone_id}/bot_management" \
        "$(jq -n '{
            enable_js:false,
            sbfm_likely_automated:"allow",
            sbfm_definitely_automated:"allow",
            sbfm_verified_bots:"allow",
            sbfm_static_resource_protection:false
        }')" |
        jq -e '.success == true' >/dev/null
}

cf_restore_bot_management() {
    local zone_id="$1"
    local backup="$2"
    local payload

    payload=$(
        echo "$backup" |
            jq '{
                enable_js:.enable_js,
                sbfm_likely_automated:.sbfm_likely_automated,
                sbfm_definitely_automated:.sbfm_definitely_automated,
                sbfm_verified_bots:.sbfm_verified_bots,
                sbfm_static_resource_protection:.sbfm_static_resource_protection
            }'
    )

    cf_call_raw PUT \
        "/zones/${zone_id}/bot_management" \
        "$payload" |
        jq -e '.success == true' >/dev/null
}

cf_relax_security() {
    local zone_id="$1"

    local sec_level
    local browser_check
    local bot_mgmt

    sec_level=$(cf_get_security_level "$zone_id")
    browser_check=$(cf_get_browser_check "$zone_id")
    bot_mgmt=$(cf_get_bot_management "$zone_id")

    if [[ -n "$sec_level" &&
          "$sec_level" != "essentially_off" ]]; then

        cf_set_security_level "$zone_id" "essentially_off"
        ok "Cloudflare Security Level → essentially_off"
    fi

    if [[ -n "$browser_check" &&
          "$browser_check" != "off" ]]; then

        cf_set_browser_check "$zone_id" "off"
        ok "Cloudflare Browser Check → off"
    fi

    local sbfm_likely

    sbfm_likely=$(
        echo "$bot_mgmt" |
            jq -r '.sbfm_likely_automated // ""'
    )

    if [[ "$sbfm_likely" != "allow" &&
          -n "$sbfm_likely" ]]; then

        cf_set_bot_fight_off "$zone_id" || true
        ok "Cloudflare Bot Fight Mode → allow"
    fi

    jq -n \
        --arg sl "$sec_level" \
        --arg bc "$browser_check" \
        --argjson bm "$bot_mgmt" \
        '{
            security_level:$sl,
            browser_check:$bc,
            bot_management:$bm
        }'
}

cf_restore_security() {
    local zone_id="$1"
    local backup="$2"

    [[ -z "$backup" ||
       "$backup" == "null" ]] &&
        return 0

    local sl
    local bc
    local bm

    sl=$(echo "$backup" | jq -r '.security_level // ""')
    bc=$(echo "$backup" | jq -r '.browser_check // ""')
    bm=$(echo "$backup" | jq '.bot_management // null')

    if [[ -n "$sl" ]]; then
        cf_set_security_level "$zone_id" "$sl" || true
    fi

    if [[ -n "$bc" ]]; then
        cf_set_browser_check "$zone_id" "$bc" || true
    fi

    if [[ "$bm" != "null" ]]; then
        cf_restore_bot_management "$zone_id" "$bm" || true
    fi
}

# ─────────────────────────────────────────────────────────
# Cloudflare Origin Rules
# ─────────────────────────────────────────────────────────

cf_get_origin_rules() {
    local r

    r=$(
        cf_call_raw GET \
            "/zones/$1/rulesets/phases/http_request_origin/entrypoint"
    )

    echo "$r" |
        jq -c '
            if .success == true
            then (.result.rules // [])
            else []
            end
        ' 2>/dev/null || echo '[]'
}

cf_put_origin_rules() {
    local zone_id="$1"
    local rules_json="$2"

    local r

    r=$(
        cf_call_raw PUT \
            "/zones/${zone_id}/rulesets/phases/http_request_origin/entrypoint" \
            "$(jq -n --argjson r "$rules_json" '{rules:$r}')"
    )

    if ! echo "$r" |
        jq -e '.success == true' >/dev/null 2>&1; then

        die "Cloudflare Origin Rules 写入失败: $(echo "$r" | jq -c '.errors // .')"
    fi
}

build_new_origin_rules() {
    local domain="$1"
    local routes_json="$2"

    echo "$routes_json" |
        jq --arg d "$domain" \
           --arg pfx "$MANAGED_PREFIX" '
        map({
            description: ($pfx + .protocol + " " + .path),
            enabled:true,
            expression:
                ("(http.host eq \"" +
                 $d +
                 "\" and http.request.uri.path eq \"" +
                 .path +
                 "\")"),
            action:"route",
            action_parameters:{
                origin:{
                    port:.origin_port
                }
            }
        })
    '
}

apply_origin_rules() {
    local zone_id="$1"
    local domain="$2"
    local routes_json="$3"

    [[ -z "$routes_json" ||
       "$routes_json" == "[]" ]] &&
        return 0

    local existing
    local kept
    local new_managed
    local merged

    existing=$(cf_get_origin_rules "$zone_id")

    kept=$(
        echo "$existing" |
            jq --arg d "$domain" \
               --arg pfx "$MANAGED_PREFIX" '
            map(
                select(
                    (
                        (.description // "") |
                        startswith($pfx) |
                        not
                    )
                    or
                    (
                        (.expression // "") |
                        ascii_downcase |
                        contains(
                            "http.host eq \"" +
                            ($d|ascii_downcase) +
                            "\""
                        ) |
                        not
                    )
                )
            )
        '
    )

    new_managed=$(
        build_new_origin_rules "$domain" "$routes_json"
    )

    merged=$(
        jq -n \
            --argjson a "$kept" \
            --argjson b "$new_managed" \
            '$a + $b'
    )

    cf_put_origin_rules "$zone_id" "$merged"
}

# ─────────────────────────────────────────────────────────
# sing-box 架构
# ─────────────────────────────────────────────────────────

get_singbox_arch() {
    case "$(uname -m)" in
        x86_64|amd64)
            echo amd64
            ;;
        aarch64|arm64)
            echo arm64
            ;;
        armv7l)
            echo armv7
            ;;
        i386|i686)
            echo 386
            ;;
        s390x)
            echo s390x
            ;;
        *)
            die "不支持的 CPU 架构: $(uname -m)"
            ;;
    esac
}

# ─────────────────────────────────────────────────────────
# sing-box 安装
# ─────────────────────────────────────────────────────────

install_singbox() {
    echo
    echo "正在安装 sing-box..."

    if [[ -x "$SINGBOX_BINARY" ]]; then
        ok "sing-box 已存在"
        return 0
    fi

    mkdir -p "$SINGBOX_WORK_DIR"
    mkdir -p "$SINGBOX_CONF_DIR"

    local arch
    local mem

    arch=$(get_singbox_arch)
    mem=$(get_mem_mb)

    local download_url=""

    if [[ -n "$SINGBOX_MINI_URL" ]]; then

        download_url="${SINGBOX_MINI_URL//\{arch\}/$arch}"

        if [[ "$arch" != "amd64" &&
              "$download_url" == *"linux-amd64"* ]]; then

            download_url="${download_url//linux-amd64/linux-$arch}"
        fi

        info "使用自定义 sing-box 地址:"
        info "$download_url"

    elif [[ "$mem" -lt 128 ]]; then

        echo
        warn "检测到内存 ${mem}MB"

        echo "低内存机器建议使用你自己的 UPX 精简版 sing-box。"
        echo
        echo "例如:"
        echo "  export SINGBOX_MINI_URL=https://example.com/sing-box-linux-{arch}"
        echo

        read -rp \
            "继续下载官方完整版? [y/N]: " ans

        if [[ ! "${ans,,}" =~ ^(y|yes)$ ]]; then
            die "已取消"
        fi
    fi

    if [[ -n "$download_url" ]]; then

        info "下载精简版 sing-box (${arch})..."

        curl -fL \
            --retry 3 \
            --connect-timeout 10 \
            "$download_url" \
            -o "$SINGBOX_BINARY" ||
            die "sing-box 精简版下载失败"

        chmod 755 "$SINGBOX_BINARY"

    else

        local ver
        local tmp
        local url

        ver=$(
            curl -sf \
                --max-time 20 \
                "$SINGBOX_OFFICIAL_API" |
                jq -r '.tag_name // ""'
        ) || true

        if [[ -z "$ver" ||
              "$ver" == "null" ]]; then
            die "无法获取 sing-box 最新版本"
        fi

        ver="${ver#v}"

        url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz"

        tmp="/tmp/sb-install-$$"

        mkdir -p "$tmp"

        info "下载 sing-box v${ver} linux/${arch}..."

        curl -fL \
            --retry 3 \
            --connect-timeout 10 \
            "$url" \
            -o "$tmp/sing-box.tar.gz" ||
            die "sing-box 下载失败"

        tar xzf \
            "$tmp/sing-box.tar.gz" \
            -C "$tmp"

        if [[ ! -f "$tmp/sing-box-${ver}-linux-${arch}/sing-box" ]]; then
            rm -rf "$tmp"
            die "sing-box 压缩包结构异常"
        fi

        cp \
            "$tmp/sing-box-${ver}-linux-${arch}/sing-box" \
            "$SINGBOX_BINARY"

        chmod 755 "$SINGBOX_BINARY"

        rm -rf "$tmp"
    fi

    local version_line

    version_line=$(
        "$SINGBOX_BINARY" version 2>&1 |
        head -1
    ) || die "sing-box 无法执行"

    [[ -n "$version_line" ]] ||
        die "sing-box 版本检测失败"

    ok "sing-box 安装完成: $version_line"
}

# ─────────────────────────────────────────────────────────
# systemd
# ─────────────────────────────────────────────────────────

write_systemd_service() {
    local mem_limit=""
    local mem

    mem=$(get_mem_mb)

    if [[ "$mem" -lt 128 ]]; then
        mem_limit=$(
            cat <<EOF
MemoryHigh=48M
MemoryMax=56M
EOF
        )
    fi

    cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=sing-box cf-lite
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
Type=simple
User=root
WorkingDirectory=${SINGBOX_WORK_DIR}

ExecStart=${SINGBOX_BINARY} run -C ${SINGBOX_CONF_DIR}

ExecReload=/bin/kill -HUP \$MAINPID

Restart=on-failure
RestartSec=1

LimitNOFILE=1048576

${mem_limit}

[Install]
WantedBy=multi-user.target
EOF
}

# ─────────────────────────────────────────────────────────
# OpenRC
# ─────────────────────────────────────────────────────────

write_openrc_script() {
    mkdir -p /etc/init.d

    cat > "$SINGBOX_OPENRC_SCRIPT" <<'EOF'
#!/sbin/openrc-run

name="sing-box"
description="sing-box proxy server (cf-lite)"

command="/usr/local/bin/sing-box"
command_args="run -C /etc/sing-box/conf"

command_background=true

pidfile="/run/sing-box.pid"

output_log="/etc/sing-box/sing-box.log"
error_log="/etc/sing-box/sing-box.log"

respawn_delay=1
respawn_max=0
respawn_period=86400

depend() {
    need net
    after firewall
}
EOF

    chmod 755 "$SINGBOX_OPENRC_SCRIPT"
}

# ─────────────────────────────────────────────────────────
# 服务控制
# ─────────────────────────────────────────────────────────

svc_enable() {
    if [[ "$INIT_SYSTEM" == "systemd" ]]; then

        systemctl enable sing-box >/dev/null 2>&1

    else

        [[ -f "$SINGBOX_OPENRC_SCRIPT" ]] ||
            write_openrc_script

        rc-update add sing-box default >/dev/null 2>&1 || true
    fi
}

svc_start() {
    if [[ "$INIT_SYSTEM" == "systemd" ]]; then

        systemctl restart sing-box

    else

        rc-service sing-box restart
    fi
}

svc_stop() {
    if [[ "$INIT_SYSTEM" == "systemd" ]]; then

        systemctl stop sing-box >/dev/null 2>&1 || true
        systemctl disable sing-box >/dev/null 2>&1 || true

    else

        rc-service sing-box stop >/dev/null 2>&1 || true
        rc-update del sing-box default >/dev/null 2>&1 || true
    fi
}

svc_is_active() {
    if [[ "$INIT_SYSTEM" == "systemd" ]]; then

        systemctl is-active sing-box >/dev/null 2>&1

    else

        rc-service sing-box status >/dev/null 2>&1
    fi
}

restart_singbox() {

    if [[ "$INIT_SYSTEM" == "systemd" ]]; then
        write_systemd_service
        systemctl daemon-reload
    else
        write_openrc_script
    fi

    svc_enable

    if ! svc_start; then
        echo
        warn "sing-box 启动失败"

        if [[ "$INIT_SYSTEM" == "systemd" ]]; then
            journalctl -u sing-box \
                -n 50 \
                --no-pager 2>/dev/null || true
        else
            tail -n 50 \
                /etc/sing-box/sing-box.log 2>/dev/null || true
        fi

        die "sing-box 启动失败"
    fi

    sleep 1

    svc_is_active ||
        die "sing-box 未正常运行"

    ok "sing-box 服务运行正常"
}

stop_singbox() {
    svc_stop
}

# ─────────────────────────────────────────────────────────
# sing-box 配置
# ─────────────────────────────────────────────────────────

gen_singbox_config() {
    local routes_json="$1"
    local conf_dir="$SINGBOX_CONF_DIR"

    mkdir -p "$conf_dir"

    # log
    cat > "$conf_dir/log.json" <<'EOF'
{
  "log": {
    "disabled": false,
    "level": "error",
    "output": "/etc/sing-box/sing-box.log",
    "timestamp": false
  }
}
EOF

    # DNS
    cat > "$conf_dir/dns.json" <<'EOF'
{
  "dns": {
    "servers": [
      {
        "tag": "local",
        "type": "local"
      }
    ],
    "strategy": "ipv4_only"
  }
}
EOF

    local inbounds

    inbounds=$(
        echo "$routes_json" |
            jq -c '
            map(
                if .protocol == "vless_ws" then
                    {
                        tag:("in-vless-ws-" + (.listen_port|tostring)),
                        type:"vless",
                        listen:"::",
                        listen_port:.listen_port,
                        users:[
                            {
                                uuid:.uuid
                            }
                        ],
                        transport:{
                            type:"ws",
                            path:.path
                        }
                    }

                elif .protocol == "trojan_ws" then
                    {
                        tag:("in-trojan-ws-" + (.listen_port|tostring)),
                        type:"trojan",
                        listen:"::",
                        listen_port:.listen_port,
                        users:[
                            {
                                password:.password
                            }
                        ],
                        transport:{
                            type:"ws",
                            path:.path
                        }
                    }

                elif .protocol == "vmess_ws" then
                    {
                        tag:("in-vmess-ws-" + (.listen_port|tostring)),
                        type:"vmess",
                        listen:"::",
                        listen_port:.listen_port,
                        users:[
                            {
                                uuid:.uuid
                            }
                        ],
                        transport:{
                            type:"ws",
                            path:.path
                        }
                    }

                elif .protocol == "reality" then
                    {
                        tag:("in-reality-" + (.listen_port|tostring)),
                        type:"vless",
                        listen:"::",
                        listen_port:.listen_port,
                        users:[
                            {
                                uuid:.uuid,
                                flow:"xtls-rprx-vision"
                            }
                        ],
                        tls:{
                            enabled:true,
                            reality:{
                                enabled:true,
                                handshake:{
                                    server:.handshake_server,
                                    server_port:443
                                },
                                private_key:.reality_private_key,
                                short_id:[
                                    .reality_short_id
                                ]
                            }
                        }
                    }

                elif .protocol == "hysteria2" then
                    {
                        tag:("in-hy2-" + (.listen_port|tostring)),
                        type:"hysteria2",
                        listen:"::",
                        listen_port:.listen_port,
                        users:[
                            {
                                name:"default",
                                password:.password
                            }
                        ],
                        tls:{
                            enabled:true,
                            certificate_path:.cert_path,
                            key_path:.key_path
                        }
                    }

                elif .protocol == "tuic" then
                    {
                        tag:("in-tuic-" + (.listen_port|tostring)),
                        type:"tuic",
                        listen:"::",
                        listen_port:.listen_port,
                        users:[
                            {
                                name:"default",
                                uuid:.uuid,
                                password:.password
                            }
                        ],
                        congestion_control:"cubic",
                        zero_rtt_handshake:false,
                        heartbeat:"10s",
                        tls:{
                            enabled:true,
                            certificate_path:.cert_path,
                            key_path:.key_path
                        }
                    }

                else
                    empty
                end
            )
        '
    )

    jq -n \
        --argjson inbounds "$inbounds" \
        '{inbounds:$inbounds}' \
        > "$conf_dir/inbounds.json"

    cat > "$conf_dir/outbounds.json" <<'EOF'
{
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

    cat > "$conf_dir/route.json" <<'EOF'
{
  "route": {
    "final": "direct"
  }
}
EOF

    local check_log="/tmp/singbox-check-$$.log"

    if ! "$SINGBOX_BINARY" check \
        -C "$conf_dir" \
        >"$check_log" 2>&1; then

        echo
        echo "════════ sing-box 配置检查失败 ════════"
        cat "$check_log"

        echo
        echo "inbounds.json:"
        jq . "$conf_dir/inbounds.json" || true

        rm -f "$check_log"

        die "sing-box 配置无效"
    fi

    rm -f "$check_log"

    ok "sing-box 配置检查通过"
}

# ─────────────────────────────────────────────────────────
# Reality
# ─────────────────────────────────────────────────────────

gen_reality_keypair() {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"

    local pair
    local private_key
    local public_key

    pair=$(
        "$SINGBOX_BINARY" generate reality-keypair 2>/dev/null
    ) || die "Reality 密钥生成失败"

    private_key=$(
        echo "$pair" |
            awk -F': ' '/PrivateKey:/{print $2}'
    )

    public_key=$(
        echo "$pair" |
            awk -F': ' '/PublicKey:/{print $2}'
    )

    [[ -n "$private_key" ]] ||
        die "Reality PrivateKey 解析失败"

    [[ -n "$public_key" ]] ||
        die "Reality PublicKey 解析失败"

    jq -n \
        --arg sk "$private_key" \
        --arg pk "$public_key" \
        '{
            private_key:$sk,
            public_key:$pk
        }' \
        > "$REALITY_KEY_PATH"

    chmod 600 "$REALITY_KEY_PATH"
}

# ─────────────────────────────────────────────────────────
# 自签名 TLS
# ─────────────────────────────────────────────────────────

gen_direct_self_signed_cert() {
    local ip="$1"

    mkdir -p "$DIRECT_TLS_DIR"
    chmod 700 "$DIRECT_TLS_DIR"

    if [[ -s "$DIRECT_CERT_PATH" &&
          -s "$DIRECT_KEY_PATH" ]]; then
        return 0
    fi

    info "生成直连 TLS 自签名证书..."

    openssl req \
        -x509 \
        -newkey rsa:2048 \
        -nodes \
        -days 3650 \
        -keyout "$DIRECT_KEY_PATH" \
        -out "$DIRECT_CERT_PATH" \
        -subj "/CN=$ip" \
        -addext "subjectAltName=IP:$ip" \
        >/dev/null 2>&1 ||
        die "自签名证书生成失败"

    chmod 600 "$DIRECT_KEY_PATH"
    chmod 644 "$DIRECT_CERT_PATH"

    ok "自签名 TLS 证书已生成"
}

prompt_direct_tls() {
    local public_ip="$1"

    local mode
    local cert
    local key
    local sni

    echo
    echo "Hysteria2/TUIC 需要 TLS 证书:"
    echo
    echo "  1) 自动生成自签名证书"
    echo "     客户端需要 insecure=1"
    echo
    echo "  2) 使用已有证书"
    echo

    read -rp \
        "证书模式 [1/2，回车=1]: " mode

    mode="${mode:-1}"

    case "$mode" in

        1)
            gen_direct_self_signed_cert "$public_ip"
            sni="$public_ip"
            ;;

        2)
            read -rp "证书文件路径: " cert
            read -rp "私钥文件路径: " key

            [[ -s "$cert" ]] ||
                die "证书不存在: $cert"

            [[ -s "$key" ]] ||
                die "私钥不存在: $key"

            read -rp \
                "TLS SNI（回车=$public_ip）: " sni

            sni="${sni:-$public_ip}"

            DIRECT_CERT_PATH="$cert"
            DIRECT_KEY_PATH="$key"
            ;;

        *)
            die "无效证书模式"
            ;;
    esac

    printf '%s\t%s\n' "$sni" "$mode"
}

# ─────────────────────────────────────────────────────────
# 协议选择
# ─────────────────────────────────────────────────────────

prompt_protocols() {
    echo
    echo "协议选择（可多选，逗号分隔）:"
    echo
    echo "  1) VLESS+WS"
    echo "  2) Trojan+WS"
    echo "  3) VMess+WS"
    echo "  4) VLESS+Reality"
    echo "  5) Hysteria2"
    echo "  6) TUIC"
    echo "  7) 全部六个"
    echo

    read -rp \
        "请选择 [1-7，回车=全部]: " proto_raw

    proto_raw="${proto_raw:-7}"

    proto_raw="${proto_raw//，/,}"
    proto_raw="${proto_raw//、/,}"

    declare -A pmap=(
        [1]=vless_ws
        [2]=trojan_ws
        [3]=vmess_ws
        [4]=reality
        [5]=hysteria2
        [6]=tuic
    )

    local protocols=()

    if [[ "$proto_raw" == "7" ]]; then

        protocols=(
            vless_ws
            trojan_ws
            vmess_ws
            reality
            hysteria2
            tuic
        )

    else

        IFS=',' read -ra tokens <<< "$proto_raw"

        local t
        local p

        for t in "${tokens[@]}"; do

            t="${t// /}"

            p="${pmap[$t]:-}"

            [[ -n "$p" ]] ||
                die "未知协议选择: $t"

            if [[ ! " ${protocols[*]} " =~ " ${p} " ]]; then
                protocols+=("$p")
            fi
        done
    fi

    [[ ${#protocols[@]} -gt 0 ]] ||
        die "至少选择一个协议"

    printf '%s\n' "${protocols[@]}"
}

# ─────────────────────────────────────────────────────────
# UUID
# ─────────────────────────────────────────────────────────

prompt_uuid() {
    local custom_uuid

    read -rp \
        "UUID（留空=自动生成）: " custom_uuid

    if [[ -n "$custom_uuid" ]]; then

        [[ "$custom_uuid" =~
            ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$
        ]] ||
            die "UUID 格式错误"

        echo "${custom_uuid,,}"

    else

        gen_uuid
    fi
}

# ─────────────────────────────────────────────────────────
# WS Path
# ─────────────────────────────────────────────────────────

prompt_path_prefix() {
    local default="$1"
    local pfx

    read -rp \
        "WS 路径前缀（留空=/$default）: " pfx

    [[ -z "$pfx" ]] &&
        pfx="/$default"

    [[ "$pfx" == /* ]] ||
        pfx="/$pfx"

    echo "$pfx"
}

# ─────────────────────────────────────────────────────────
# 创建路由
# ─────────────────────────────────────────────────────────

build_routes() {
    local protocols=("$@")

    local routes_json='[]'
    local existing_ports
    local p

    existing_ports=$(get_listening_ports)

    for p in "${protocols[@]}"; do

        echo
        echo "──────── ${PROTO_LABEL[$p]} ────────"

        local int_port
        local ext_port

        while true; do

            read -rp \
                "内网监听端口: " int_port

            require_port "$int_port"

            if ! port_free "$int_port"; then
                warn "端口 $int_port 已被占用"
                continue
            fi

            break
        done

        existing_ports="$existing_ports $int_port"

        if [[ "$p" =~
            ^(vless_ws|trojan_ws|vmess_ws)$
        ]]; then

            echo
            echo "Cloudflare 支持的代理端口:"
            echo "  $CF_EDGE_PORTS"

            read -rp \
                "CF 外网端口（回车=443）: " ext_port

            ext_port="${ext_port:-443}"

            [[ " $CF_EDGE_PORTS " ==
                *" $ext_port "* ]] ||
                die "CF 不支持外网端口: $ext_port"

            local path

            path="$(
                prompt_path_prefix "${PROTO_SUFFIX[$p]}"
            )"

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg p "$p" \
                        --argjson lp "$((10#$int_port))" \
                        --argjson ep "$((10#$ext_port))" \
                        --arg path "$path" \
                        '
                        . + [{
                            protocol:$p,
                            group:"cf",
                            listen_port:$lp,
                            external_port:$ep,
                            origin_port:$lp,
                            path:$path
                        }]
                        '
            )

        else

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg p "$p" \
                        --argjson lp "$((10#$int_port))" \
                        --argjson ep "$((10#$int_port))" \
                        '
                        . + [{
                            protocol:$p,
                            group:"direct",
                            listen_port:$lp,
                            external_port:$ep
                        }]
                        '
            )
        fi
    done

    # 直连协议允许公网端口与监听端口不同
    for p in "${protocols[@]}"; do

        if [[ "$p" =~
            ^(reality|hysteria2|tuic)$
        ]]; then

            local cur
            local ext_port

            cur=$(
                echo "$routes_json" |
                    jq -r \
                        --arg p "$p" \
                        '.[] | select(.protocol==$p) | .listen_port'
            )

            read -rp \
                "${PROTO_LABEL[$p]} 外网端口（回车=$cur）: " ext_port

            ext_port="${ext_port:-$cur}"

            require_port "$ext_port"

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg p "$p" \
                        --argjson ep "$((10#$ext_port))" \
                        '
                        map(
                            if .protocol==$p
                            then .external_port=$ep
                            else .
                            end
                        )
                        '
            )
        fi
    done

    echo "$routes_json"
}

# ─────────────────────────────────────────────────────────
# Link
# ─────────────────────────────────────────────────────────

build_link() {
    local route="$1"
    local host="$2"

    local p
    local port

    p=$(echo "$route" | jq -r '.protocol')
    port=$(echo "$route" | jq -r '.external_port')

    case "$p" in

        vless_ws)

            local uid
            local path

            uid=$(echo "$route" | jq -r '.uuid')
            path=$(echo "$route" | jq -r '.path')

            echo \
                "vless://${uid}@${host}:${port}?encryption=none&security=tls&sni=$(urlencode "$host")&type=ws&host=$(urlencode "$host")&path=$(urlencode "$path")#VLESS-WS-CF"

            ;;

        trojan_ws)

            local password
            local path

            password=$(echo "$route" | jq -r '.password')
            path=$(echo "$route" | jq -r '.path')

            echo \
                "trojan://${password}@${host}:${port}?security=tls&sni=$(urlencode "$host")&type=ws&host=$(urlencode "$host")&path=$(urlencode "$path")#Trojan-WS-CF"

            ;;

        vmess_ws)

            local uid
            local path
            local vmess_json
            local encoded

            uid=$(echo "$route" | jq -r '.uuid')
            path=$(echo "$route" | jq -r '.path')

            vmess_json=$(
                jq -nc \
                    --arg v "2" \
                    --arg ps "VMess-WS-CF" \
                    --arg add "$host" \
                    --arg port "$port" \
                    --arg id "$uid" \
                    --arg path "$path" \
                    '
                    {
                        v:$v,
                        ps:$ps,
                        add:$add,
                        port:$port,
                        id:$id,
                        aid:"0",
                        scy:"auto",
                        net:"ws",
                        type:"none",
                        host:$add,
                        path:$path,
                        tls:"tls",
                        sni:$add
                    }
                    '
            )

            if base64 --help 2>&1 |
                grep -q -- '--wrap'; then

                encoded=$(
                    printf '%s' "$vmess_json" |
                        base64 --wrap=0
                )

            else

                encoded=$(
                    printf '%s' "$vmess_json" |
                        base64 |
                        tr -d '\n'
                )
            fi

            echo "vmess://${encoded}#VMess-WS-CF"

            ;;

        reality)

            local uid
            local pk
            local sid
            local sni

            uid=$(echo "$route" | jq -r '.uuid')
            pk=$(echo "$route" | jq -r '.reality_public_key')
            sid=$(echo "$route" | jq -r '.reality_short_id')
            sni=$(echo "$route" | jq -r '.handshake_server')

            echo \
                "vless://${uid}@${host}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(urlencode "$sni")&fp=chrome&pbk=$(urlencode "$pk")&sid=$(urlencode "$sid")&type=tcp#VLESS-Reality"

            ;;

        hysteria2)

            local password
            local sni
            local insecure
            local query

            password=$(echo "$route" | jq -r '.password')
            sni=$(echo "$route" | jq -r '.tls_server_name')
            insecure=$(echo "$route" | jq -r '.tls_insecure // false')

            query="sni=$(urlencode "$sni")"

            if [[ "$insecure" == "true" ]]; then
                query="${query}&insecure=1"
            fi

            echo \
                "hysteria2://${password}@${host}:${port}?${query}#Hysteria2"

            ;;

        tuic)

            local uid
            local password
            local sni
            local insecure
            local query

            uid=$(echo "$route" | jq -r '.uuid')
            password=$(echo "$route" | jq -r '.password')
            sni=$(echo "$route" | jq -r '.tls_server_name')
            insecure=$(echo "$route" | jq -r '.tls_insecure // false')

            query="sni=$(urlencode "$sni")&congestion_control=cubic&udp_relay_mode=native"

            if [[ "$insecure" == "true" ]]; then
                query="${query}&insecure=1"
            fi

            echo \
                "tuic://${uid}:${password}@${host}:${port}?${query}#TUIC"

            ;;

        *)
            return 1
            ;;
    esac
}

gen_all_links() {
    local host="$1"
    local routes_json="$2"

    local links_json='{}'
    local route
    local p
    local link

    while IFS= read -r route; do

        p=$(echo "$route" | jq -r '.protocol')
        link=$(build_link "$route" "$host")

        links_json=$(
            echo "$links_json" |
                jq \
                    --arg p "$p" \
                    --arg l "$link" \
                    '. + {($p):$l}'
        )

    done < <(
        echo "$routes_json" |
            jq -c '.[]'
    )

    echo "$links_json"
}

print_links() {
    local links_json="$1"

    local proto
    local link

    while IFS=$'\t' read -r proto link; do

        printf '  %-22s %s\n' \
            "${PROTO_LABEL[$proto]:-$proto}" \
            "$link"

    done < <(
        echo "$links_json" |
            jq -r '
                to_entries[] |
                [.key,.value] |
                @tsv
            '
    )
}

# ─────────────────────────────────────────────────────────
# 状态
# ─────────────────────────────────────────────────────────

load_state() {
    [[ -f "$STATE_PATH" ]] ||
        return 1

    cat "$STATE_PATH"
}

save_state() {
    local json="$1"

    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"

    echo "$json" > "$STATE_PATH"

    chmod 600 "$STATE_PATH"
}

remove_state() {
    rm -f "$STATE_PATH"
}

save_links_snapshot() {
    local domain="$1"
    local uid="$2"
    local links_json="$3"

    {
        echo "域名/IP: $domain"
        echo "UUID: $uid"
        echo
        echo "$links_json" |
            jq -r '
                to_entries[] |
                "\(.key) \(.value)"
            '
    } > "$LAST_LINKS_PATH"

    chmod 600 "$LAST_LINKS_PATH"
}

# ─────────────────────────────────────────────────────────
# 安装
# ─────────────────────────────────────────────────────────

do_install() {
    local state

    state=$(load_state 2>/dev/null || true)

    [[ -z "$state" ]] ||
        die "检测到已有配置，请先卸载或使用修改功能"

    ensure_swap

    if [[ ! -x "$SINGBOX_BINARY" ]]; then
        install_singbox
    else
        ok "sing-box 已安装"
    fi

    local protocols_str
    local protocols

    protocols_str=$(prompt_protocols)

    mapfile -t protocols <<< "$protocols_str"

    local has_cf=false
    local has_direct=false
    local has_quic=false
    local p

    for p in "${protocols[@]}"; do

        case "$p" in

            vless_ws|trojan_ws|vmess_ws)
                has_cf=true
                ;;

            reality)
                has_direct=true
                ;;

            hysteria2|tuic)
                has_direct=true
                has_quic=true
                ;;

        esac
    done

    local public_ip

    public_ip=$(get_public_ip)

    local domain=""
    local zone_id=""

    if [[ "$has_cf" == "true" ]]; then

        prompt_cf

        while true; do

            read -rp \
                "Cloudflare 绑定域名: " domain ||
                die "输入中断"

            [[ -n "$domain" ]] ||
                continue

            if zone_id=$(cf_find_zone "$domain"); then
                ok "匹配到 Cloudflare Zone: $zone_id"
                break
            fi

            warn "无法匹配 Cloudflare Zone"
        done
    fi

    local uid

    uid=$(prompt_uuid)

    local routes_json

    routes_json=$(
        build_routes "${protocols[@]}"
    )

    # ─────────────────────────────────────────────
    # 直连 TLS
    # ─────────────────────────────────────────────

    if [[ "$has_direct" == "true" ]]; then

        local tls_sni=""
        local tls_mode="0"

        if [[ "$has_quic" == "true" ]]; then

            local tls_info

            tls_info=$(
                prompt_direct_tls "$public_ip"
            )

            tls_sni="${tls_info%%$'\t'*}"
            tls_mode="${tls_info##*$'\t'}"
        fi

        # Reality
        if printf '%s\n' "${protocols[@]}" |
            grep -qx 'reality'; then

            gen_reality_keypair

            local rpriv
            local rpub
            local rsid

            rpriv=$(
                jq -r '.private_key' "$REALITY_KEY_PATH"
            )

            rpub=$(
                jq -r '.public_key' "$REALITY_KEY_PATH"
            )

            rsid=$(
                gen_secret |
                    cut -c1-8
            )

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg u "$uid" \
                        --arg sk "$rpriv" \
                        --arg pk "$rpub" \
                        --arg sid "$rsid" \
                        --arg hs "www.cloudflare.com" \
                        '
                        map(
                            if .protocol=="reality"
                            then . + {
                                uuid:$u,
                                handshake_server:$hs,
                                reality_private_key:$sk,
                                reality_public_key:$pk,
                                reality_short_id:$sid
                            }
                            else .
                            end
                        )
                        '
            )
        fi

        # Hysteria2
        if printf '%s\n' "${protocols[@]}" |
            grep -qx 'hysteria2'; then

            local hpw

            hpw=$(gen_secret)

            local insecure=false

            [[ "$tls_mode" == "1" ]] &&
                insecure=true

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg pw "$hpw" \
                        --arg cert "$DIRECT_CERT_PATH" \
                        --arg key "$DIRECT_KEY_PATH" \
                        --arg sni "$tls_sni" \
                        --argjson ins "$insecure" \
                        '
                        map(
                            if .protocol=="hysteria2"
                            then . + {
                                password:$pw,
                                cert_path:$cert,
                                key_path:$key,
                                tls_server_name:$sni,
                                tls_insecure:$ins
                            }
                            else .
                            end
                        )
                        '
            )
        fi

        # TUIC
        if printf '%s\n' "${protocols[@]}" |
            grep -qx 'tuic'; then

            local tpw

            tpw=$(gen_secret)

            local insecure=false

            [[ "$tls_mode" == "1" ]] &&
                insecure=true

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg pw "$tpw" \
                        --arg uuid "$uid" \
                        --arg cert "$DIRECT_CERT_PATH" \
                        --arg key "$DIRECT_KEY_PATH" \
                        --arg sni "$tls_sni" \
                        --argjson ins "$insecure" \
                        '
                        map(
                            if .protocol=="tuic"
                            then . + {
                                uuid:$uuid,
                                password:$pw,
                                cert_path:$cert,
                                key_path:$key,
                                tls_server_name:$sni,
                                tls_insecure:$ins
                            }
                            else .
                            end
                        )
                        '
            )
        fi
    fi

    # ─────────────────────────────────────────────
    # 共用 UUID
    # ─────────────────────────────────────────────

    routes_json=$(
        echo "$routes_json" |
            jq \
                --arg u "$uid" '
                map(
                    if .protocol=="vless_ws" or
                       .protocol=="vmess_ws"
                    then
                        . + {uuid:$u}

                    elif .protocol=="trojan_ws"
                    then
                        . + {password:$u}

                    else .
                    end
                )
                '
    )

    # ─────────────────────────────────────────────
    # 配置预览
    # ─────────────────────────────────────────────

    echo
    echo "════════════ 配置预览 ════════════"

    [[ "$has_cf" == "true" ]] &&
        echo "CF 域名: $domain"

    echo "公网 IP: $public_ip"
    echo "UUID: $uid"

    echo

    echo "$routes_json" |
        jq -r '
            .[] |
            if .group=="cf"
            then
                "  \(.protocol) [CF] 内网:\(.listen_port) → CF:\(.external_port) → 源站:\(.origin_port) path:\(.path)"
            else
                "  \(.protocol) [直连] 内网:\(.listen_port) → 外网:\(.external_port)"
            end
        '

    echo "═════════════════════════════════"

    echo

    read -rp \
        "确认部署? [Y/n]: " confirm

    [[ "${confirm,,}" =~ ^(y|yes)?$ ]] ||
        die "已取消"

    # ─────────────────────────────────────────────
    # 生成 sing-box
    # ─────────────────────────────────────────────

    gen_singbox_config "$routes_json"

    restart_singbox

    local links_json

    # ─────────────────────────────────────────────
    # Cloudflare
    # ─────────────────────────────────────────────

    if [[ "$has_cf" == "true" ]]; then

        local dns_before
        local ssl_before
        local origin_rules_before
        local dns_record_id
        local security_backup

        dns_before=$(
            cf_get_dns "$zone_id" "$domain" ||
            echo "null"
        )

        [[ -n "$dns_before" ]] ||
            dns_before="null"

        ssl_before=$(
            cf_get_ssl "$zone_id"
        )

        origin_rules_before=$(
            cf_get_origin_rules "$zone_id"
        )

        dns_record_id=$(
            cf_upsert_dns \
                "$zone_id" \
                "$domain" \
                "$public_ip"
        )

        cf_set_ssl "$zone_id" "flexible"

        local cf_routes

        cf_routes=$(
            echo "$routes_json" |
                jq '[
                    .[] |
                    select(.group=="cf") |
                    {
                        protocol,
                        path,
                        origin_port,
                        external_port
                    }
                ]'
        )

        apply_origin_rules \
            "$zone_id" \
            "$domain" \
            "$cf_routes"

        security_backup=$(
            cf_relax_security "$zone_id"
        )

        ok "Cloudflare DNS / SSL / Origin Rules 已完成"

        links_json=$(
            gen_all_links \
                "$domain" \
                "$routes_json"
        )

        save_state "$(
            jq -n \
                --arg d "$domain" \
                --arg z "$zone_id" \
                --arg u "$uid" \
                --arg ip "$public_ip" \
                --argjson routes "$routes_json" \
                --argjson links "$links_json" \
                --arg drid "$dns_record_id" \
                --argjson drec "$dns_before" \
                --arg ssl "$ssl_before" \
                --argjson orbk "$origin_rules_before" \
                --argjson secbk "$security_backup" '
                {
                    version:3,
                    domain:$d,
                    zone_id:$z,
                    uuid:$u,
                    public_ip:$ip,
                    routes:$routes,
                    links:$links,

                    managed_dns_record_id:$drid,

                    dns_backup:{
                        existed:($drec!="null"),
                        record:$drec
                    },

                    ssl_backup:$ssl,

                    origin_rules_backup:$orbk,

                    security_backup:$secbk
                }
                '
        )"

    else

        links_json=$(
            gen_all_links \
                "$public_ip" \
                "$routes_json"
        )

        save_state "$(
            jq -n \
                --arg u "$uid" \
                --arg ip "$public_ip" \
                --argjson routes "$routes_json" \
                --argjson links "$links_json" '
                {
                    version:3,
                    domain:"",
                    zone_id:"",
                    uuid:$u,
                    public_ip:$ip,
                    routes:$routes,
                    links:$links,
                    managed_dns_record_id:"",
                    dns_backup:{
                        existed:false,
                        record:null
                    },
                    ssl_backup:"",
                    origin_rules_backup:[],
                    security_backup:null
                }
                '
        )"
    fi

    save_links_snapshot \
        "${domain:-$public_ip}" \
        "$uid" \
        "$links_json"

    echo
    ok "六协议节点部署完成"

    echo
    echo "════════════ 订阅链接 ════════════"

    print_links "$links_json"

    echo
    echo "配置说明:"
    echo "  CF WS      → Cloudflare 域名"
    echo "  Reality    → 公网 IP"
    echo "  Hysteria2  → 公网 IP"
    echo "  TUIC       → 公网 IP"

    echo
    echo "订阅快照:"
    echo "  $LAST_LINKS_PATH"
}

# ─────────────────────────────────────────────────────────
# 卸载
# ─────────────────────────────────────────────────────────

do_uninstall() {
    local state

    state=$(load_state 2>/dev/null || true)

    [[ -n "$state" ]] ||
        die "未检测到部署"

    local domain
    local zone_id

    domain=$(echo "$state" |
        jq -r '.domain // ""')

    zone_id=$(echo "$state" |
        jq -r '.zone_id // ""')

    echo
    echo "即将卸载 sing-box 六协议节点。"

    read -rp \
        "确认卸载? [y/N]: " ans

    [[ "${ans,,}" =~ ^(y|yes)$ ]] ||
        die "已取消"

    stop_singbox

    rm -rf "$SINGBOX_CONF_DIR"

    ok "sing-box 配置已删除"

    # ─────────────────────────────────────────────
    # CF 恢复
    # ─────────────────────────────────────────────

    if [[ -n "$zone_id" ]] &&
       load_cf_account; then

        local origin_backup

        origin_backup=$(
            echo "$state" |
                jq '.origin_rules_backup // []'
        )

        cf_put_origin_rules \
            "$zone_id" \
            "$origin_backup" ||
            true

        local ssl_backup

        ssl_backup=$(
            echo "$state" |
                jq -r '.ssl_backup // ""'
        )

        if [[ -n "$ssl_backup" &&
              "$ssl_backup" != "null" ]]; then

            cf_set_ssl \
                "$zone_id" \
                "$ssl_backup" ||
                true
        fi

        local dns_existed
        local record_id

        dns_existed=$(
            echo "$state" |
                jq -r '.dns_backup.existed // false'
        )

        record_id=$(
            echo "$state" |
                jq -r '.managed_dns_record_id // ""'
        )

        if [[ "$dns_existed" == "true" &&
              -n "$record_id" ]]; then

            local restore_record

            restore_record=$(
                echo "$state" |
                    jq '
                    .dns_backup.record |
                    {
                        type:(.type//"A"),
                        name:(.name//""),
                        content:(.content//""),
                        proxied:(.proxied//false),
                        ttl:(.ttl//1)
                    }
                    '
            )

            cf_call PUT \
                "/zones/${zone_id}/dns_records/${record_id}" \
                "$restore_record" \
                >/dev/null 2>&1 ||
                true

        elif [[ -n "$record_id" ]]; then

            cf_call_raw DELETE \
                "/zones/${zone_id}/dns_records/${record_id}" \
                >/dev/null 2>&1 ||
                true
        fi

        cf_restore_security \
            "$zone_id" \
            "$(echo "$state" |
                jq '.security_backup // null')" ||
            true

        ok "Cloudflare 配置已尝试恢复"
    fi

    # ─────────────────────────────────────────────
    # 删除本地状态
    # ─────────────────────────────────────────────

    remove_state

    rm -f \
        "$LAST_LINKS_PATH" \
        "$CF_ACCOUNT_PATH" \
        "$REALITY_KEY_PATH"

    rm -rf "$DIRECT_TLS_DIR"

    ok "状态 / CF 凭据 / Reality / TLS 已清理"

    echo
    ok "卸载完成"
}

# ─────────────────────────────────────────────────────────
# 查看订阅
# ─────────────────────────────────────────────────────────

do_show() {
    local state

    state=$(load_state 2>/dev/null || true)

    [[ -n "$state" ]] ||
        die "无历史订阅"

    echo
    echo "CF 域名: $(
        echo "$state" |
            jq -r '.domain // "未配置"'
    )"

    echo "公网 IP: $(
        echo "$state" |
            jq -r '.public_ip // "?"'
    )"

    echo "UUID: $(
        echo "$state" |
            jq -r '.uuid // "?"'
    )"

    echo

    print_links "$(
        echo "$state" |
            jq '.links // {}'
    )"
}

# ─────────────────────────────────────────────────────────
# 查看配置
# ─────────────────────────────────────────────────────────

do_show_config() {
    local state

    state=$(load_state 2>/dev/null || true)

    [[ -n "$state" ]] ||
        die "未检测到部署"

    echo
    echo "CF 域名: $(
        echo "$state" |
            jq -r '.domain // "未配置"'
    )"

    echo "公网 IP: $(
        echo "$state" |
            jq -r '.public_ip // "?"'
    )"

    echo "UUID: $(
        echo "$state" |
            jq -r '.uuid // "?"'
    )"

    echo
    echo "协议:"

    echo "$state" |
        jq -r '
        .routes[] |
        if .group=="cf"
        then
            "  \(.protocol) [CF] 内网:\(.listen_port) CF外网:\(.external_port) 源站:\(.origin_port) path:\(.path)"
        else
            "  \(.protocol) [直连] 内网:\(.listen_port) 外网:\(.external_port)"
        end
        '

    echo

    echo -n "sing-box: "

    if svc_is_active; then
        echo "运行中"
    else
        echo "未运行"
    fi

    echo

    echo "内存:"

    ps -o rss= -C sing-box 2>/dev/null |
        awk '
            {
                sum += $1
            }
            END {
                if (sum)
                    printf "  RSS: %.1f MB\n",sum/1024
                else
                    print "  无法获取"
            }
        '

    echo

    print_links "$(
        echo "$state" |
            jq '.links // {}'
    )"
}

# ─────────────────────────────────────────────────────────
# 修改配置
# ─────────────────────────────────────────────────────────

do_modify() {
    local state

    state=$(load_state 2>/dev/null || true)

    [[ -n "$state" ]] ||
        die "未检测到部署"

    local routes_json

    routes_json=$(
        echo "$state" |
            jq '.routes // []'
    )

    echo
    echo "当前协议:"

    echo "$routes_json" |
        jq -r '
        .[] |
        if .group=="cf"
        then
            "  \(.protocol) [CF] 内网:\(.listen_port) CF外网:\(.external_port) 源站:\(.origin_port) path:\(.path)"
        else
            "  \(.protocol) [直连] 内网:\(.listen_port) 外网:\(.external_port)"
        end
        '

    echo
    echo "  1. 修改单个协议端口"
    echo "  2. 修改所有 WS 路径"
    echo "  3. 重新生成 Reality 密钥"
    echo "  4. 重新生成直连认证密码"
    echo "  0. 返回"
    echo

    read -rp "请选择: " mc

    case "$mc" in

        0)
            return 0
            ;;

        1)

            local p
            local lp
            local ep

            read -rp \
                "协议名: " p

            echo "$routes_json" |
                jq -e \
                    --arg p "$p" \
                    'any(.[]; .protocol==$p)' \
                    >/dev/null ||
                die "协议不存在"

            read -rp \
                "新内网监听端口: " lp

            require_port "$lp"

            if ! port_free "$lp"; then
                warn "端口 $lp 当前已占用"
                return 1
            fi

            read -rp \
                "新外网端口: " ep

            require_port "$ep"

            if [[ "$p" =~
                ^(vless_ws|trojan_ws|vmess_ws)$
            ]]; then

                [[ " $CF_EDGE_PORTS " ==
                    *" $ep "* ]] ||
                    die "CF 不支持外网端口 $ep"
            fi

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg p "$p" \
                        --argjson lp "$((10#$lp))" \
                        --argjson ep "$((10#$ep))" '
                        map(
                            if .protocol==$p
                            then
                                .listen_port=$lp |
                                .external_port=$ep |
                                if .group=="cf"
                                then .origin_port=$lp
                                else .
                                end
                            else .
                            end
                        )
                        '
            )

            ;;

        2)

            local np

            read -rp \
                "新的 WS 路径前缀: " np

            [[ -n "$np" ]] ||
                die "路径不能为空"

            [[ "$np" == /* ]] ||
                np="/$np"

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg p "$np" '
                        map(
                            if .group=="cf"
                            then
                                .path =
                                    (
                                        $p +
                                        "-" +
                                        (
                                            .protocol |
                                            if .=="vless_ws"
                                            then "vl"
                                            elif .=="trojan_ws"
                                            then "tr"
                                            else "vm"
                                            end
                                        )
                                    )
                            else .
                            end
                        )
                        '
            )

            ;;

        3)

            echo "$routes_json" |
                jq -e \
                    'any(.[]; .protocol=="reality")' \
                    >/dev/null ||
                die "未部署 Reality"

            gen_reality_keypair

            local sk
            local pk

            sk=$(
                jq -r '.private_key' \
                    "$REALITY_KEY_PATH"
            )

            pk=$(
                jq -r '.public_key' \
                    "$REALITY_KEY_PATH"
            )

            local sid

            sid=$(
                gen_secret |
                    cut -c1-8
            )

            routes_json=$(
                echo "$routes_json" |
                    jq \
                        --arg sk "$sk" \
                        --arg pk "$pk" \
                        --arg sid "$sid" '
                        map(
                            if .protocol=="reality"
                            then
                                .reality_private_key=$sk |
                                .reality_public_key=$pk |
                                .reality_short_id=$sid
                            else .
                            end
                        )
                        '
            )

            ;;

        4)

            read -rp \
                "重新生成 Hysteria2/TUIC 密码? [y/N]: " np

            [[ "${np,,}" =~ ^(y|yes)$ ]] ||
                return 0

            routes_json=$(
                echo "$routes_json" |
                    jq '
                    map(
                        if .protocol=="hysteria2" or
                           .protocol=="tuic"
                        then
                            .password="__NEW_PASSWORD__"
                        else .
                        end
                    )
                    '
            )

            local new_password

            new_password=$(gen_secret)

            routes_json=$(
                echo "$routes_json" |
                    sed \
                        "s/__NEW_PASSWORD__/${new_password}/g"
            )

            ;;

        *)
            die "无效选项"
            ;;
    esac

    gen_singbox_config "$routes_json"

    restart_singbox

    local zone_id
    local domain

    zone_id=$(
        echo "$state" |
            jq -r '.zone_id // ""'
    )

    domain=$(
        echo "$state" |
            jq -r '.domain // ""'
    )

    if [[ -n "$zone_id" &&
          -n "$domain" ]] &&
       load_cf_account; then

        local cf_routes

        cf_routes=$(
            echo "$routes_json" |
                jq '[
                    .[] |
                    select(.group=="cf") |
                    {
                        protocol,
                        path,
                        origin_port,
                        external_port
                    }
                ]'
        )

        apply_origin_rules \
            "$zone_id" \
            "$domain" \
            "$cf_routes" ||
            true
    fi

    local host

    if [[ -n "$domain" ]]; then
        host="$domain"
    else
        host=$(
            echo "$state" |
                jq -r '.public_ip'
        )
    fi

    local links_json

    links_json=$(
        gen_all_links \
            "$host" \
            "$routes_json"
    )

    save_links_snapshot \
        "$host" \
        "$(echo "$state" | jq -r '.uuid')" \
        "$links_json"

    save_state "$(
        echo "$state" |
            jq \
                --argjson r "$routes_json" \
                --argjson l "$links_json" '
                .routes=$r |
                .links=$l
                '
    )"

    ok "配置修改完成"

    echo
    print_links "$links_json"
}

# ─────────────────────────────────────────────────────────
# 更新外网端口
# ─────────────────────────────────────────────────────────

do_update_ports() {
    local state

    state=$(load_state 2>/dev/null || true)

    [[ -n "$state" ]] ||
        die "未检测到部署"

    local routes_json

    routes_json=$(
        echo "$state" |
            jq '.routes'
    )

    echo

    echo "$routes_json" |
        jq -r '
        .[] |
        "\(.protocol)  内网:\(.listen_port)  外网:\(.external_port)"
        '

    echo

    local p
    local ep
    local old

    while IFS= read -r p; do

        old=$(
            echo "$routes_json" |
                jq -r \
                    --arg p "$p" \
                    '.[] |
                     select(.protocol==$p) |
                     .external_port'
        )

        read -rp \
            "${PROTO_LABEL[$p]:-$p} 新外网端口（当前=$old，回车不变）: " ep

        [[ -z "$ep" ]] &&
            continue

        require_port "$ep"

        if [[ "$p" =~
            ^(vless_ws|trojan_ws|vmess_ws)$
        ]]; then

            [[ " $CF_EDGE_PORTS " ==
                *" $ep "* ]] ||
                die "CF 不支持外网端口 $ep"
        fi

        routes_json=$(
            echo "$routes_json" |
                jq \
                    --arg p "$p" \
                    --argjson ep "$((10#$ep))" '
                    map(
                        if .protocol==$p
                        then .external_port=$ep
                        else .
                        end
                    )
                    '
        )

    done < <(
        echo "$routes_json" |
            jq -r '.[].protocol'
    )

    gen_singbox_config "$routes_json"

    restart_singbox

    local zone_id
    local domain

    zone_id=$(
        echo "$state" |
            jq -r '.zone_id // ""'
    )

    domain=$(
        echo "$state" |
            jq -r '.domain // ""'
    )

    if [[ -n "$zone_id" &&
          -n "$domain" ]] &&
       load_cf_account; then

        local cf_routes

        cf_routes=$(
            echo "$routes_json" |
                jq '[
                    .[] |
                    select(.group=="cf") |
                    {
                        protocol,
                        path,
                        origin_port,
                        external_port
                    }
                ]'
        )

        apply_origin_rules \
            "$zone_id" \
            "$domain" \
            "$cf_routes" ||
            true
    fi

    local host

    if [[ -n "$domain" ]]; then
        host="$domain"
    else
        host=$(
            echo "$state" |
                jq -r '.public_ip'
        )
    fi

    local links_json

    links_json=$(
        gen_all_links \
            "$host" \
            "$routes_json"
    )

    save_links_snapshot \
        "$host" \
        "$(echo "$state" | jq -r '.uuid')" \
        "$links_json"

    save_state "$(
        echo "$state" |
            jq \
                --argjson r "$routes_json" \
                --argjson l "$links_json" '
                .routes=$r |
                .links=$l
                '
    )"

    ok "外网端口已更新"

    echo
    print_links "$links_json"
}

# ─────────────────────────────────────────────────────────
# 重启
# ─────────────────────────────────────────────────────────

do_restart() {
    local state

    state=$(load_state 2>/dev/null || true)

    [[ -n "$state" ]] ||
        die "未检测到部署"

    gen_singbox_config "$(
        echo "$state" |
            jq '.routes'
    )"

    restart_singbox
}

# ─────────────────────────────────────────────────────────
# 网络模式说明
# ─────────────────────────────────────────────────────────

do_switch_net_mode() {
    echo
    echo "六协议版本取消全局 NAT/直连切换。"
    echo
    echo "当前结构:"
    echo
    echo "  VLESS+WS      → Cloudflare"
    echo "  Trojan+WS     → Cloudflare"
    echo "  VMess+WS      → Cloudflare"
    echo
    echo "  VLESS+Reality → 公网 IP 直连"
    echo "  Hysteria2     → 公网 IP 直连"
    echo "  TUIC          → 公网 IP 直连"
    echo
    echo "每个协议独立保存:"
    echo "  group"
    echo "  listen_port"
    echo "  external_port"
    echo
    echo "因此修改某一个协议的端口不会影响其它协议。"
}

# ─────────────────────────────────────────────────────────
# 快捷命令
# ─────────────────────────────────────────────────────────

ensure_shortcut() {
    local target="/usr/local/bin/sb"

    if [[ -x "$target" ]]; then
        return 0
    fi

    cat > "$target" <<'EOF'
#!/bin/sh

URL="https://raw.githubusercontent.com/qiuxiaoyu001/singbox-cf-lite2/main/singbox_cf_lite.sh"

exec bash <(
    curl -fsSL "$URL"
) "$@"
EOF

    chmod 755 "$target"
}

# ─────────────────────────────────────────────────────────
# 主菜单
# ─────────────────────────────────────────────────────────

main() {
    [[ "$(id -u)" == "0" ]] ||
        die "请使用 root 运行"

    detect_init

    install_deps

    need_cmd curl
    need_cmd jq
    need_cmd openssl
    need_cmd ss

    ensure_shortcut

    local state
    local current_domain=""

    state=$(load_state 2>/dev/null || true)

    if [[ -n "$state" ]]; then

        current_domain=$(
            echo "$state" |
                jq -r '.domain // ""'
        )
    fi

    clear 2>/dev/null || true

    echo
    echo "  ╔════════════════════════════════════════════╗"
    echo "  ║        sing-box-cf-lite — 六协议版        ║"
    echo "  ╚════════════════════════════════════════════╝"
    echo
    echo "  init: $INIT_SYSTEM"

    if [[ -n "$current_domain" ]]; then
        echo "  CF 域名: $current_domain"
    fi

    echo
    echo "  CF:"
    echo "    1) VLESS+WS"
    echo "    2) Trojan+WS"
    echo "    3) VMess+WS"
    echo
    echo "  直连:"
    echo "    4) VLESS+Reality"
    echo "    5) Hysteria2"
    echo "    6) TUIC"
    echo
    echo "  ────────────────────────────────────────────"
    echo
    echo "  1. 安装/部署节点"
    echo "  2. 卸载"
    echo "  3. 查看订阅"
    echo "  4. 修改配置"
    echo "  5. 查看当前配置"
    echo "  6. 更新各协议外网端口"
    echo "  7. 重启 sing-box"
    echo "  8. 网络模式说明"
    echo
    echo "  0. 退出"
    echo

    read -rp "请选择 [0-8]: " choice

    case "$choice" in

        0)
            exit 0
            ;;

        1)
            do_install
            ;;

        2)
            do_uninstall
            ;;

        3)
            do_show
            ;;

        4)
            do_modify
            ;;

        5)
            do_show_config
            ;;

        6)
            do_update_ports
            ;;

        7)
            do_restart
            ;;

        8)
            do_switch_net_mode
            ;;

        *)
            die "无效选项: $choice"
            ;;
    esac
}

main "$@"

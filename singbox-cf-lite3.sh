#!/usr/bin/env bash
set -euo pipefail
# ═══════════════════════════════════════════════════════════
#  sing-box-cf-lite  —  三协议 Cloudflare 一键脚本
#  协议: VLESS+WS | VMess+WS | Trojan+WS  (CF flexible 边缘 TLS)
#  内核: sing-box 精简版 (UPX) ·小鸡可跑
#  代码透明 · 二进制仅从官方/指定源下载
# ═══════════════════════════════════════════════════════════

# ── 常量 ──────────────────────────────────────────────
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

# 六协议：
# CF 组：VLESS+WS / Trojan+WS / VMess+WS
# 直连组：VLESS+Reality / Hysteria2 / TUIC
declare -A PROTO_SUFFIX=(
    [vless_ws]="vl" [trojan_ws]="tr" [vmess_ws]="vm"
    [reality]="reality" [hysteria2]="hy2" [tuic]="tuic"
)
declare -A PROTO_LABEL=(
    [vless_ws]="VLESS+WS(CF)" [trojan_ws]="Trojan+WS(CF)" [vmess_ws]="VMess+WS(CF)"
    [reality]="VLESS+Reality" [hysteria2]="Hysteria2" [tuic]="TUIC"
)
CF_PROTOCOLS=(vless_ws trojan_ws vmess_ws)
DIRECT_PROTOCOLS=(reality hysteria2 tuic)
CF_EDGE_PORTS="443 2053 2083 2087 2096 8443"

# 直连 TLS/Reality 资料
DIRECT_TLS_DIR="$SINGBOX_WORK_DIR/tls"
REALITY_KEY_PATH="$STATE_DIR/reality_key.json"
DIRECT_CERT_PATH="$DIRECT_TLS_DIR/server.crt"
DIRECT_KEY_PATH="$DIRECT_TLS_DIR/server.key"
# ── 工具 ──────────────────────────────────────────────
die()     { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
ok()      { printf '\033[32m✓\033[0m %s\n' "$*" >&2; }
info()    { printf '\033[36m·\033[0m %s\n' "$*" >&2; }
need_cmd(){ command -v "$1" &>/dev/null || die "缺少依赖: $1"; }
warn()    { printf '\033[33m! %s\033[0m\n' "$*" >&2; }
gen_secret() {
    if command -v openssl &>/dev/null; then
        openssl rand -hex 24
    else
        od -An -N24 -tx1 /dev/urandom | tr -d ' \n'
    fi
}
valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}
port_free() {
    local p="$1"
    ! ss -H -lntup 2>/dev/null | grep -qE "[:.]${p}([[:space:]]|$)"
}
require_port() {
    valid_port "$1" || die "无效端口: $1（1-65535）"
}
urlencode() {
    local s="$1" c
    local -i i
    for ((i=0; i<${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) printf '%s' "$c" ;;
            *) printf '%%%02X' "'$c" ;;
        esac
    done
}
gen_uuid() { cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen | tr '[:upper:]' '[:lower:]'; }

# ── 内存检测（64M 小鸡优化）──────────────────────────
get_mem_mb() {
    local mem
    mem=$(free -m 2>/dev/null | awk '/Mem:/{print $2}')
    [[ -z "$mem" || "$mem" == "0" ]] && mem=999
    echo "$mem"
}
ensure_swap() {
    # 64M 小鸡必加 swap，否则 sing-box 启动时可能 OOM
    local mem
    mem=$(get_mem_mb)
    [[ "$mem" -ge 128 ]] && return 0
    if ! awk 'NR>1 && $1 != "" {found=1} END {exit !found}' /proc/swaps 2>/dev/null; then
        info "低内存 (${mem}MB) 检测到无 swap，自动创建 128M swap..."
        fallocate -l 128M /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=128 2>/dev/null || true
        if [[ -f /swapfile ]]; then
            chmod 600 /swapfile
            mkswap /swapfile >/dev/null 2>&1
            swapon /swapfile 2>/dev/null && ok "swap 已启用 (128M)" || warn "swap 启用失败，请手动配置"
            grep -q '/swapfile' /etc/fstab 2>/dev/null || echo '/swapfile none swap sw 0 0' >> /etc/fstab
        fi
    fi
}

# ── init 系统检测 ─────────────────────────────────────
INIT_SYSTEM=""
detect_init() {
    if command -v systemctl &>/dev/null && systemctl --version &>/dev/null 2>&1; then
        INIT_SYSTEM="systemd"
    elif command -v rc-service &>/dev/null; then
        INIT_SYSTEM="openrc"
    else
        die "不支持的 init 系统（需要 systemd 或 OpenRC）"
    fi
}

# ── 包管理器 ──────────────────────────────────────────
install_deps() {
    local missing=()
    command -v curl  &>/dev/null || missing+=(curl)
    command -v openssl &>/dev/null || missing+=(openssl)
    command -v jq    &>/dev/null || missing+=(jq)
    [[ ${#missing[@]} -eq 0 ]] && return
    echo "安装依赖: ${missing[*]}"
    if command -v apk &>/dev/null; then
        apk add --no-cache "${missing[@]}"
    elif command -v apt-get &>/dev/null; then
        apt-get update -qq && apt-get install -y -qq "${missing[@]}"
    elif command -v yum &>/dev/null; then
        yum install -y "${missing[@]}"
    else
        die "无法安装依赖 ${missing[*]}，请手动安装"
    fi
}

# ── sing-box 服务管理 ─────────────────────────────────
SINGBOX_OPENRC_SCRIPT="/etc/init.d/sing-box"
write_openrc_script() {
    cat > "$SINGBOX_OPENRC_SCRIPT" << 'INITEOF'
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
supervise_daemon_args="--respawn-delay ${respawn_delay} --respawn-max ${respawn_max} --respawn-period ${respawn_period}"
supervisor=supervise-daemon
depend() { need net; after firewall; }
INITEOF
    chmod +x "$SINGBOX_OPENRC_SCRIPT"
}
write_systemd_service() {
    local mem_limit=""
    local total_mem
    total_mem=$(get_mem_mb)
    # 64M 小鸡限制内存，防止 OOM 拖垮系统
    if [[ "$total_mem" -lt 128 ]]; then
        mem_limit="MemoryMax=56M
MemoryHigh=48M"
    fi
    cat > /etc/systemd/system/sing-box.service << EOF
[Unit]
Description=sing-box service (cf-lite)
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
User=root
WorkingDirectory=${SINGBOX_WORK_DIR}
ExecStart=${SINGBOX_BINARY} run -C ${SINGBOX_CONF_DIR}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=1
LimitNOFILE=infinity
${mem_limit}

[Install]
WantedBy=multi-user.target
EOF
}
svc_enable()    { if [[ "$INIT_SYSTEM" == "systemd" ]]; then systemctl enable sing-box &>/dev/null; else rc-update add sing-box default &>/dev/null; fi; true; }
svc_start()     { if [[ "$INIT_SYSTEM" == "systemd" ]]; then systemctl restart sing-box; else [[ -f "$SINGBOX_OPENRC_SCRIPT" ]] || write_openrc_script; rc-service sing-box restart; fi; }
svc_stop()      { if [[ "$INIT_SYSTEM" == "systemd" ]]; then systemctl stop sing-box &>/dev/null; systemctl disable sing-box &>/dev/null; else rc-service sing-box stop &>/dev/null; rc-update del sing-box default &>/dev/null; fi; true; }
svc_is_active() { if [[ "$INIT_SYSTEM" == "systemd" ]]; then systemctl is-active sing-box &>/dev/null; else rc-service sing-box status &>/dev/null 2>&1; fi; }
restart_singbox() {
    [[ "$INIT_SYSTEM" == "systemd" ]] && write_systemd_service && systemctl daemon-reload
    svc_enable
    svc_start || die "sing-box 重启失败"
    sleep 1
    svc_is_active || die "sing-box 未正常启动，请查看日志: journalctl -u sing-box"
    ok "sing-box 服务已启动"
}
stop_singbox() { svc_stop; }

# ── 网络检测 ─────────────────────────────────────────
get_public_ip() {
    local ip
    for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
        ip=$(curl -sf --max-time 8 "$url" 2>/dev/null) && [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && echo "$ip" && return
    done
    die "获取公网 IPv4 失败"
}
detect_nat() {
    local public_ip
    public_ip=$(get_public_ip)
    if ip addr show 2>/dev/null | grep -qE "inet ${public_ip}/"; then
        echo "direct"
        return
    fi
    echo "nat"
}
net_mode_label() {
    [[ "$1" == "direct" ]] && echo "直连（公网端口直达本机）" || echo "NAT（需要端口映射）"
}
prompt_net_mode() {
    local detected="$1" ans
    echo >&2
    info "网络环境探测结果: $(net_mode_label "$detected")" >&2
    if [[ "$detected" == "nat" ]]; then
        echo "  如果这台机器有独立公网 IP、外部能直接连到你要开的端口（常见于云厂商的一对一 NAT）," >&2
        echo "  这里就该选直连，否则会让你填一堆并不存在的端口映射。" >&2
    else
        echo "  如果这台机器其实在 NAT/软路由后面，对外端口和本机监听端口不一致，这里要选 NAT。" >&2
    fi
    read -rp "使用哪种模式? (1=直连, 2=NAT, 回车=用探测结果): " ans
    case "$ans" in
        1) echo "direct" ;;
        2) echo "nat" ;;
        "") echo "$detected" ;;
        *) die "无效选项: $ans" ;;
    esac
}
get_listening_ports() {
    ss -tlnH 2>/dev/null | awk '{print $4}' | grep -oE '[0-9]+$' | sort -un | tr '\n' ' '
}
rand_port() {
    local existing="$1" p
    while true; do
        p=$(( RANDOM % 50000 + 10000 ))
        echo "$existing" | grep -qw "$p" || { echo "$p"; return; }
    done
}

# ── CF API ────────────────────────────────────────────
cf_call() {
    local method="$1" endpoint="$2" data="${3:-}"
    local args=(-s -f -X "$method" -H "X-Auth-Email: $CF_EMAIL" -H "X-Auth-Key: $CF_KEY" -H "Content-Type: application/json")
    [[ -n "$data" ]] && args+=(-d "$data")
    curl "${args[@]}" "${CF_API}${endpoint}"
}
cf_call_raw() {
    local method="$1" endpoint="$2" data="${3:-}"
    local args=(-s -X "$method" -H "X-Auth-Email: $CF_EMAIL" -H "X-Auth-Key: $CF_KEY" -H "Content-Type: application/json")
    [[ -n "$data" ]] && args+=(-d "$data")
    curl "${args[@]}" "${CF_API}${endpoint}"
}

# ── CF 凭据 ───────────────────────────────────────────
CF_EMAIL="" CF_KEY=""
load_cf_account() {
    [[ -f "$CF_ACCOUNT_PATH" ]] || return 1
    CF_EMAIL=$(jq -r '.email // ""' "$CF_ACCOUNT_PATH")
    CF_KEY=$(jq -r '.api_key // ""' "$CF_ACCOUNT_PATH")
    [[ -n "$CF_EMAIL" && -n "$CF_KEY" ]]
}
save_cf_account() {
    mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"
    jq -n --arg e "$CF_EMAIL" --arg k "$CF_KEY" '{email:$e,api_key:$k}' > "$CF_ACCOUNT_PATH"
    chmod 600 "$CF_ACCOUNT_PATH"
}
cf_verify_credentials() {
    local r
    r=$(curl -s -X GET "${CF_API}/user/tokens/verify" \
        -H "X-Auth-Email: $CF_EMAIL" -H "X-Auth-Key: $CF_KEY" -H "Content-Type: application/json")
    if echo "$r" | jq -e '.success == true' &>/dev/null; then
        return 0
    fi
    r=$(curl -s -X GET "${CF_API}/zones?per_page=1" \
        -H "X-Auth-Email: $CF_EMAIL" -H "X-Auth-Key: $CF_KEY" -H "Content-Type: application/json")
    echo "$r" | jq -e '.success == true' &>/dev/null
}
prompt_cf() {
    if load_cf_account; then
        local masked="${CF_KEY:0:6}...${CF_KEY: -4}"
        read -rp "复用已保存 CF 凭据 ($CF_EMAIL, Key=$masked)? (Y/n): " ans
        if [[ "${ans,,}" =~ ^(|y|yes)$ ]]; then
            if cf_verify_credentials; then
                return 0
            fi
            echo "已保存的 CF 凭据校验失败，请重新输入"
        fi
    fi
    while true; do
        read -rp "Cloudflare 邮箱: " CF_EMAIL || die "输入已中断"
        read -rsp "Cloudflare Global API Key: " CF_KEY || die "输入已中断"; echo
        if [[ -z "$CF_EMAIL" || -z "$CF_KEY" ]]; then
            echo "邮箱和 API Key 不能为空，请重试"
            continue
        fi
        echo -n "校验凭据... "
        if cf_verify_credentials; then
            echo "通过"
            save_cf_account
            return 0
        fi
        echo "失败：邮箱或 API Key 错误，请重新输入（Ctrl+C 退出）"
    done
}

# ── CF DNS / SSL / Origin Rules ───────────────────────
cf_find_zone() {
    local domain="$1" zones best_name="" best_id=""
    zones=$(cf_call GET "/zones?per_page=100" | jq -r '.result[] | "\(.name) \(.id)"')
    while IFS=' ' read -r zone_name zone_id; do
        if [[ "$domain" == "$zone_name" || "$domain" == *".$zone_name" ]]; then
            [[ ${#zone_name} -gt ${#best_name} ]] && best_name="$zone_name" && best_id="$zone_id"
        fi
    done <<< "$zones"
    [[ -n "$best_id" ]] || return 1
    echo "$best_id"
}
cf_get_dns() {
    cf_call GET "/zones/$1/dns_records?type=A&name=$2" | jq '.result[0] // empty'
}
cf_upsert_dns() {
    local zone_id="$1" domain="$2" ip="$3"
    local payload existing
    payload=$(jq -n --arg n "$domain" --arg c "$ip" '{type:"A",name:$n,content:$c,proxied:true,ttl:1}')
    existing=$(cf_get_dns "$zone_id" "$domain")
    if [[ -n "$existing" ]]; then
        local rid; rid=$(echo "$existing" | jq -r '.id')
        cf_call PUT "/zones/${zone_id}/dns_records/${rid}" "$payload" | jq -r '.result.id'
    else
        cf_call POST "/zones/${zone_id}/dns_records" "$payload" | jq -r '.result.id'
    fi
}
cf_get_ssl()  { cf_call GET "/zones/$1/settings/ssl" | jq -r '.result.value'; }
cf_set_ssl()  { cf_call PATCH "/zones/$1/settings/ssl" "$(jq -n --arg v "$2" '{value:$v}')" >/dev/null; }

# ── CF 安全规则 ───────────────────────────────────────
cf_get_security_level() { cf_call GET "/zones/$1/settings/security_level" | jq -r '.result.value'; }
cf_set_security_level() { cf_call PATCH "/zones/$1/settings/security_level" "$(jq -n --arg v "$2" '{value:$v}')" >/dev/null; }
cf_get_browser_check() { cf_call GET "/zones/$1/settings/browser_check" | jq -r '.result.value'; }
cf_set_browser_check() { cf_call PATCH "/zones/$1/settings/browser_check" "$(jq -n --arg v "$2" '{value:$v}')" >/dev/null; }
cf_get_bot_management() { cf_call_raw GET "/zones/$1/bot_management" | jq '.result // {}'; }
cf_set_bot_fight_off() {
    local zone_id="$1"
    cf_call_raw PUT "/zones/${zone_id}/bot_management" "$(jq -n '{
        enable_js: false,
        sbfm_likely_automated: "allow",
        sbfm_definitely_automated: "allow",
        sbfm_verified_bots: "allow",
        sbfm_static_resource_protection: false
    }')" | jq -e '.success' &>/dev/null
}
cf_restore_bot_management() {
    local zone_id="$1" backup="$2"
    local payload
    payload=$(echo "$backup" | jq '{
        enable_js: .enable_js,
        sbfm_likely_automated: .sbfm_likely_automated,
        sbfm_definitely_automated: .sbfm_definitely_automated,
        sbfm_verified_bots: .sbfm_verified_bots,
        sbfm_static_resource_protection: .sbfm_static_resource_protection
    }')
    cf_call_raw PUT "/zones/${zone_id}/bot_management" "$payload" | jq -e '.success' &>/dev/null
}
cf_relax_security() {
    local zone_id="$1"
    local sec_level bot_mgmt browser_check
    sec_level=$(cf_get_security_level "$zone_id")
    browser_check=$(cf_get_browser_check "$zone_id")
    bot_mgmt=$(cf_get_bot_management "$zone_id")
    if [[ "$sec_level" != "essentially_off" ]]; then
        cf_set_security_level "$zone_id" "essentially_off"
        ok "Security Level: essentially_off"
    fi
    if [[ "$browser_check" != "off" ]]; then
        cf_set_browser_check "$zone_id" "off"
        ok "Browser Check: off"
    fi
    local sbfm_likely
    sbfm_likely=$(echo "$bot_mgmt" | jq -r '.sbfm_likely_automated // ""')
    if [[ "$sbfm_likely" != "allow" ]]; then
        cf_set_bot_fight_off "$zone_id"
        ok "Bot Fight Mode: 已关闭"
    fi
    jq -n --arg sl "$sec_level" --arg bc "$browser_check" --argjson bm "$bot_mgmt" \
        '{security_level:$sl, browser_check:$bc, bot_management:$bm}'
}
cf_restore_security() {
    local zone_id="$1" backup="$2"
    [[ -z "$backup" || "$backup" == "null" ]] && return
    local sl bc bm
    sl=$(echo "$backup" | jq -r '.security_level // ""')
    bc=$(echo "$backup" | jq -r '.browser_check // ""')
    bm=$(echo "$backup" | jq '.bot_management // null')
    [[ -n "$sl" ]] && cf_set_security_level "$zone_id" "$sl" && ok "Security Level 已恢复: $sl"
    [[ -n "$bc" ]] && cf_set_browser_check "$zone_id" "$bc" && ok "Browser Check 已恢复: $bc"
    [[ "$bm" != "null" ]] && cf_restore_bot_management "$zone_id" "$bm" && ok "Bot Fight Mode 已恢复"
}
cf_get_origin_rules() {
    local r; r=$(cf_call_raw GET "/zones/$1/rulesets/phases/http_request_origin/entrypoint")
    echo "$r" | jq -r 'if .success then .result.rules // [] else [] end' 2>/dev/null || echo '[]'
}
cf_put_origin_rules() {
    local r; r=$(cf_call_raw PUT "/zones/$1/rulesets/phases/http_request_origin/entrypoint" \
        "$(jq -n --argjson r "$2" '{rules:$r}')")
    echo "$r" | jq -e '.success' &>/dev/null || die "Origin Rules 写入失败: $(echo "$r" | jq -c '.errors')"
}
build_new_origin_rules() {
    local domain="$1" routes_json="$2"
    echo "$routes_json" | jq --arg d "$domain" --arg pfx "$MANAGED_PREFIX" '[
      .[] | {
        description: ($pfx + .protocol + " " + .path),
        enabled: true,
        expression: ("(http.host eq \"" + $d + "\" and http.request.uri.path eq \"" + .path + "\")"),
        action: "route",
        action_parameters: { origin: { port: .origin_port } }
      }
    ]'
}
apply_origin_rules() {
    local zone_id="$1" domain="$2" routes_json="$3"
    [[ -z "$routes_json" || "$routes_json" == "[]" ]] && return 0
    local existing kept new_managed merged
    existing=$(cf_get_origin_rules "$zone_id")
    kept=$(echo "$existing" | jq --arg d "$domain" --arg pfx "$MANAGED_PREFIX" '[
      .[] | select(
        (.description | startswith($pfx) | not) or
        (.expression | ascii_downcase | contains("http.host eq \"" + ($d|ascii_downcase) + "\"") | not)
      )
    ]')
    new_managed=$(build_new_origin_rules "$domain" "$routes_json")
    merged=$(jq -n --argjson a "$kept" --argjson b "$new_managed" '$a + $b')
    cf_put_origin_rules "$zone_id" "$merged"
}
# ── sing-box 安装（精简二进制）────────────────────────
get_singbox_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv7l) echo "armv7" ;;
        i386|i686) echo "386" ;;
        s390x) echo "s390x" ;;
        *) die "不支持的架构: $(uname -m)" ;;
    esac
}
install_singbox() {
    echo "正在安装 sing-box ..."
    [[ -f "$SINGBOX_BINARY" ]] && { ok "sing-box 已安装，跳过"; return; }

    local arch
    arch=$(get_singbox_arch)
    local mem
    mem=$(get_mem_mb)

    # 优先级: SINGBOX_MINI_URL 环境变量 > 低内存自动用精简版 > 官方完整版
    local download_url=""
    if [[ -n "$SINGBOX_MINI_URL" ]]; then
        download_url="$SINGBOX_MINI_URL"
        # 支持 URL 中使用 {arch}；若旧地址写死 amd64，则按当前架构自动替换
        download_url="${download_url//\{arch\}/$arch}"
        if [[ "$arch" != "amd64" && "$download_url" == *"linux-amd64"* ]]; then
            download_url="${download_url//linux-amd64/linux-$arch}"
        fi
        info "使用自定义精简版地址: $download_url"
    elif [[ "$mem" -lt 128 ]]; then
        echo ""
        warn "检测到内存仅 ${mem}MB，官方完整版 (~15MB) 可能运行不稳定"
        echo "  精简版 (UPX压缩, ~5MB) 更适合低内存小鸡"
        echo "  编译方法: CGO_ENABLED=0 go build -trimpath -ldflags \"-s -w\" ./cmd/sing-box && upx --best --lzma sing-box"
        read -rp "使用精简版? (Y/n，回车=是): " use_mini
        if [[ "${use_mini,,}" =~ ^(|y|yes)$ ]]; then
            if [[ -z "$SINGBOX_MINI_URL" ]]; then
                echo ""
                echo "  请设置精简版下载地址:"
                echo "    export SINGBOX_MINI_URL=https://你的地址/sing-box-linux-${arch}"
                echo "    bash $0 install"
                echo ""
                echo "  或继续使用官方完整版（可能 OOM）"
                read -rp "继续用官方完整版? (y/N): " use_official
                [[ "${use_official,,}" =~ ^(y|yes)$ ]] || die "已取消，请先配置 SINGBOX_MINI_URL"
            else
                download_url="$SINGBOX_MINI_URL"
            fi
        fi
    fi

    mkdir -p "$SINGBOX_WORK_DIR" "$SINGBOX_CONF_DIR"

    if [[ -n "$download_url" ]]; then
        info "下载精简版 sing-box (${arch})..."
        curl -fsSL "$download_url" -o "$SINGBOX_BINARY" || die "精简版下载失败"
        chmod +x "$SINGBOX_BINARY"
    else
        # 官方完整版
        local ver=""
        ver=$(curl -sf "$SINGBOX_OFFICIAL_API" 2>/dev/null | jq -r '.tag_name' 2>/dev/null) || true
        [[ -n "$ver" && "$ver" != "null" ]] && ver="${ver#v}" || ver="1.11.0"
        info "下载 sing-box v${ver} (linux/${arch})..."
        local url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz"
        local tmp="/tmp/sb-install-$$"
        mkdir -p "$tmp"
        curl -fsSL -o "$tmp/sb.tar.gz" "$url" || die "下载失败"
        tar xzf "$tmp/sb.tar.gz" -C "$tmp/"
        cp "$tmp/sing-box-${ver}-linux-${arch}/sing-box" "$SINGBOX_BINARY"
        chmod +x "$SINGBOX_BINARY"
        rm -rf "$tmp"
    fi

    # 验证二进制可执行；错误的 CPU 架构会在这里被拦截
    local version_line
    version_line=$("$SINGBOX_BINARY" version 2>&1 | head -1) || die "sing-box 二进制不可执行（请检查精简内核是否匹配 $(uname -m)）"
    [[ -n "$version_line" ]] || version_line="custom build"
    ok "sing-box 安装完成: $version_line"
}

# ── sing-box 配置生成（六协议，CF/直连完全分离）──────────
gen_singbox_config() {
    local routes_json="$1"
    local conf_dir="$SINGBOX_CONF_DIR"
    mkdir -p "$conf_dir"

    cat > "$conf_dir/log.json" << 'EOF'
{"log":{"disabled":false,"level":"error","output":"/etc/sing-box/sing-box.log","timestamp":false}}
EOF
    cat > "$conf_dir/dns.json" << 'EOF'
{"dns":{"servers":[{"tag":"local","type":"local"}],"strategy":"ipv4_only"}}
EOF

    local inbounds
    inbounds=$(echo "$routes_json" | jq -c '
      map(
        if .protocol == "vless_ws" then
          {tag:"in-vless-ws-\(.listen_port)",type:"vless",listen:"::",listen_port:.listen_port,
           users:[{uuid:.uuid}],transport:{type:"ws",path:.path}}
        elif .protocol == "trojan_ws" then
          {tag:"in-trojan-ws-\(.listen_port)",type:"trojan",listen:"::",listen_port:.listen_port,
           users:[{password:.password}],transport:{type:"ws",path:.path}}
        elif .protocol == "vmess_ws" then
          {tag:"in-vmess-ws-\(.listen_port)",type:"vmess",listen:"::",listen_port:.listen_port,
           users:[{uuid:.uuid}],transport:{type:"ws",path:.path}}
        elif .protocol == "reality" then
          {tag:"in-reality-\(.listen_port)",type:"vless",listen:"::",listen_port:.listen_port,
           users:[{uuid:.uuid}],tls:{enabled:true,reality:{enabled:true,handshake:{server:.handshake_server,server_port:443},private_key:.reality_private_key,short_id:[.reality_short_id]}}}
        elif .protocol == "hysteria2" then
          {tag:"in-hy2-\(.listen_port)",type:"hysteria2",listen:"::",listen_port:.listen_port,
           users:[{name:"default",password:.password}],tls:{enabled:true,certificate_path:.cert_path,key_path:.key_path}}
        elif .protocol == "tuic" then
          {tag:"in-tuic-\(.listen_port)",type:"tuic",listen:"::",listen_port:.listen_port,
           users:[{name:"default",uuid:.uuid,password:.password}],
           congestion_control:"cubic",zero_rtt_handshake:false,heartbeat:"10s",
           tls:{enabled:true,certificate_path:.cert_path,key_path:.key_path}}
        else empty end
      )')
    echo "{\"inbounds\":$inbounds}" > "$conf_dir/inbounds.json"

    cat > "$conf_dir/outbounds.json" << 'EOF'
{"outbounds":[{"type":"direct","tag":"direct"}]}
EOF
    cat > "$conf_dir/route.json" << 'EOF'
{"route":{"final":"direct"}}
EOF

    if ! "$SINGBOX_BINARY" check -C "$conf_dir" >/tmp/singbox-check-$$.log 2>&1; then
        echo "sing-box 配置校验失败：" >&2
        cat /tmp/singbox-check-$$.log >&2 || true
        rm -f /tmp/singbox-check-$$.log
        echo "inbounds.json：" >&2
        jq . "$conf_dir/inbounds.json" >&2 || true
        die "sing-box 配置无效，未重启服务"
    fi
    rm -f /tmp/singbox-check-$$.log
    ok "sing-box 六协议配置已校验"
}

# ── 直连 TLS / Reality 准备 ─────────────────────────────
gen_reality_keypair() {
    mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
    local pair
    pair=$("$SINGBOX_BINARY" generate reality-keypair 2>/dev/null) || die "Reality 密钥生成失败"
    local private_key public_key
    private_key=$(echo "$pair" | awk -F': ' '/PrivateKey:/{print $2}')
    public_key=$(echo "$pair" | awk -F': ' '/PublicKey:/{print $2}')
    [[ -n "$private_key" && -n "$public_key" ]] || die "Reality 密钥解析失败"
    jq -n --arg sk "$private_key" --arg pk "$public_key" \
        '{private_key:$sk,public_key:$pk}' > "$REALITY_KEY_PATH"
    chmod 600 "$REALITY_KEY_PATH"
}

gen_direct_self_signed_cert() {
    local ip="$1"
    mkdir -p "$DIRECT_TLS_DIR"; chmod 700 "$DIRECT_TLS_DIR"
    if [[ ! -s "$DIRECT_CERT_PATH" || ! -s "$DIRECT_KEY_PATH" ]]; then
        info "生成直连协议自签名 TLS 证书（SAN=$ip）..."
        openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
            -keyout "$DIRECT_KEY_PATH" -out "$DIRECT_CERT_PATH" \
            -subj "/CN=$ip" \
            -addext "subjectAltName=IP:$ip" >/dev/null 2>&1 \
            || die "自签名证书生成失败"
        chmod 600 "$DIRECT_KEY_PATH"; chmod 644 "$DIRECT_CERT_PATH"
    fi
}

prompt_direct_tls() {
    local public_ip="$1"
    local mode cert key sni
    echo >&2
    echo "直连 Hysteria2/TUIC 需要 TLS：" >&2
    echo "  1. 自动生成自签名证书（客户端需关闭证书校验）" >&2
    echo "  2. 使用已有证书/私钥" >&2
    read -rp "证书模式 [1/2，回车=1]: " mode
    mode="${mode:-1}"
    case "$mode" in
      1)
        gen_direct_self_signed_cert "$public_ip"
        sni="$public_ip"
        echo "  使用自签名证书，客户端将使用 insecure=1" >&2
        ;;
      2)
        read -rp "证书文件路径: " cert
        read -rp "私钥文件路径: " key
        [[ -s "$cert" && -s "$key" ]] || die "证书或私钥文件不存在"
        read -rp "TLS Server Name/SNI（留空=$public_ip）: " sni
        sni="${sni:-$public_ip}"
        DIRECT_CERT_PATH="$cert"
        DIRECT_KEY_PATH="$key"
        ;;
      *) die "无效证书模式" ;;
    esac
    printf '%s\t%s\n' "$sni" "$mode"
}

# ── 订阅/客户端链接 ─────────────────────────────────────
build_link() {
    local route="$1" host="$2"
    local p port uid path
    p=$(echo "$route" | jq -r '.protocol')
    port=$(echo "$route" | jq -r '.external_port')
    case "$p" in
      vless_ws)
        uid=$(echo "$route" | jq -r '.uuid'); path=$(echo "$route" | jq -r '.path')
        echo "vless://${uid}@${host}:${port}?encryption=none&security=tls&sni=$(urlencode "$host")&type=ws&host=$(urlencode "$host")&path=$(urlencode "$path")#VLESS-WS-CF"
        ;;
      trojan_ws)
        uid=$(echo "$route" | jq -r '.password'); path=$(echo "$route" | jq -r '.path')
        echo "trojan://${uid}@${host}:${port}?security=tls&sni=$(urlencode "$host")&type=ws&host=$(urlencode "$host")&path=$(urlencode "$path")#Trojan-WS-CF"
        ;;
      vmess_ws)
        uid=$(echo "$route" | jq -r '.uuid'); path=$(echo "$route" | jq -r '.path')
        local vmess_json
        vmess_json=$(jq -nc --arg v "2" --arg ps "VMess-WS-CF" --arg add "$host" \
          --arg port "$port" --arg id "$uid" --arg path "$path" \
          '{v:$v,ps:$ps,add:$add,port:$port,id:$id,aid:"0",scy:"auto",net:"ws",type:"none",host:$add,path:$path,tls:"tls",sni:$add}')
        printf 'vmess://%s#VMess-WS-CF\n' "$(printf '%s' "$vmess_json" | base64 -w0 2>/dev/null || printf '%s' "$vmess_json" | base64 | tr -d '\n')"
        ;;
      reality)
        uid=$(echo "$route" | jq -r '.uuid')
        local pk sid sni
        pk=$(echo "$route" | jq -r '.reality_public_key')
        sid=$(echo "$route" | jq -r '.reality_short_id')
        sni=$(echo "$route" | jq -r '.handshake_server')
        echo "vless://${uid}@${host}:${port}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=$(urlencode "$sni")&fp=chrome&pbk=$(urlencode "$pk")&sid=$(urlencode "$sid")&type=tcp#VLESS-Reality"
        ;;
      hysteria2)
        local pw sni insecure
        pw=$(echo "$route" | jq -r '.password'); sni=$(echo "$route" | jq -r '.tls_server_name')
        insecure=$(echo "$route" | jq -r '.tls_insecure // false')
        local q="sni=$(urlencode "$sni")"
        [[ "$insecure" == "true" ]] && q="${q}&insecure=1"
        echo "hysteria2://${pw}@${host}:${port}?${q}#Hysteria2"
        ;;
      tuic)
        local tuid pw tsni tins
        tuid=$(echo "$route" | jq -r '.uuid'); pw=$(echo "$route" | jq -r '.password')
        tsni=$(echo "$route" | jq -r '.tls_server_name'); tins=$(echo "$route" | jq -r '.tls_insecure // false')
        local tq="sni=$(urlencode "$tsni")&congestion_control=cubic&udp_relay_mode=native"
        [[ "$tins" == "true" ]] && tq="${tq}&insecure=1"
        echo "tuic://${tuid}:${pw}@${host}:${port}?${tq}#TUIC"
        ;;
    esac
}
gen_all_links() {
    local host="$1" routes_json="$2"
    local links_json='{}'
    local route p link
    while IFS= read -r route; do
        p=$(echo "$route" | jq -r '.protocol')
        link=$(build_link "$route" "$host")
        links_json=$(echo "$links_json" | jq --arg p "$p" --arg l "$link" '. + {($p):$l}')
    done < <(echo "$routes_json" | jq -c '.[]')
    echo "$links_json"
}
# ── 状态 ──────────────────────────────────────────────
load_state() { [[ -f "$STATE_PATH" ]] && cat "$STATE_PATH"; }
save_state() { mkdir -p "$STATE_DIR" && chmod 700 "$STATE_DIR"; echo "$1" > "$STATE_PATH"; chmod 600 "$STATE_PATH"; }
remove_state() { rm -f "$STATE_PATH"; }
save_links_snapshot() {
    local domain="$1" uid="$2" links_json="$3"
    { echo "域名: $domain"; echo "UUID: $uid"; echo
      echo "$links_json" | jq -r 'to_entries[] | "\(.key) \(.value)"'
    } > "$LAST_LINKS_PATH"
    chmod 600 "$LAST_LINKS_PATH"
}
print_links() {
    local links_json="$1"
    local proto link
    while IFS=$'\t' read -r proto link; do
        echo "  ${PROTO_LABEL[$proto]:-$proto}订阅 $link"
    done < <(echo "$links_json" | jq -r 'to_entries[] | [.key, .value] | @tsv')
}

# ── 交互辅助 ───────────────────────────────────────────
prompt_protocols() {
    echo >&2
    echo "协议选择（可多选，逗号分隔）：" >&2
    echo "  1) VLESS+WS       → Cloudflare" >&2
    echo "  2) Trojan+WS      → Cloudflare" >&2
    echo "  3) VMess+WS       → Cloudflare" >&2
    echo "  4) VLESS+Reality  → 直连 IP" >&2
    echo "  5) Hysteria2      → 直连 IP" >&2
    echo "  6) TUIC            → 直连 IP" >&2
    echo "  7) 全部六个" >&2
    read -rp "请选择 [1-7]（回车=全部）: " proto_raw
    proto_raw="${proto_raw:-7}"
    # 兼容中文全角分隔符：1，5 / 1、5 / 1,5
    proto_raw="${proto_raw//，/,}"
    proto_raw="${proto_raw//、/,}"
    local -A pmap=(
      [1]=vless_ws [2]=trojan_ws [3]=vmess_ws
      [4]=reality [5]=hysteria2 [6]=tuic
    )
    local protocols=()
    if [[ "$proto_raw" == "7" ]]; then
        protocols=(vless_ws trojan_ws vmess_ws reality hysteria2 tuic)
    else
        IFS=',' read -ra tokens <<< "$proto_raw"
        local t p
        for t in "${tokens[@]}"; do
            t="${t// /}"
            p="${pmap[$t]:-}"
            [[ -n "$p" ]] || die "未知协议选择: $t"
            [[ " ${protocols[*]} " != *" $p "* ]] && protocols+=("$p")
        done
    fi
    [[ ${#protocols[@]} -gt 0 ]] || die "至少选择一个协议"
    printf '%s\n' "${protocols[@]}"
}
prompt_uuid() {
    local custom_uuid
    read -rp "UUID（留空=自动生成）: " custom_uuid
    if [[ -n "$custom_uuid" ]]; then
        [[ "$custom_uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || die "UUID 格式不正确"
        echo "${custom_uuid,,}"
    else
        gen_uuid
    fi
}
prompt_path_prefix() {
    local default="$1" pfx
    read -rp "WS 路径前缀（留空=/$default）: " pfx
    [[ -z "$pfx" ]] && pfx="/${default}"
    [[ "$pfx" == /* ]] || pfx="/${pfx}"
    echo "$pfx"
}
build_routes() {
    local protocols=("$@")
    local routes_json='[]'
    local existing_ports
    existing_ports=$(get_listening_ports)
    local cf_count=0 direct_count=0
    local p

    for p in "${protocols[@]}"; do
        echo
        echo "── ${PROTO_LABEL[$p]} ──" >&2
        local int_port ext_port
        while true; do
            read -rp "内网监听端口: " int_port
            require_port "$int_port"
            port_free "$int_port" || { warn "端口 $int_port 已被占用"; continue; }
            break
        done
        existing_ports="$existing_ports $int_port"

        if [[ "$p" =~ ^(vless_ws|trojan_ws|vmess_ws)$ ]]; then
            ((cf_count+=1))
            echo "CF 外网端口必须是 Cloudflare 支持的 HTTP/HTTPS 代理端口之一。" >&2
            echo "HTTPS: $CF_EDGE_PORTS" >&2
            read -rp "CF 外网端口（回车=443）: " ext_port
            ext_port="${ext_port:-443}"
            [[ " $CF_EDGE_PORTS " == *" $ext_port "* ]] || die "CF 不支持该外网端口: $ext_port"
            local path
            path="$(prompt_path_prefix "${PROTO_SUFFIX[$p]}")"
            routes_json=$(echo "$routes_json" | jq \
              --arg p "$p" --argjson lp "$((int_port))" --argjson ep "$((ext_port))" --arg pa "$path" \
              '. + [{protocol:$p,group:"cf",listen_port:$lp,external_port:$ep,origin_port:$lp,path:$pa}]')
        else
            ((direct_count+=1))
            routes_json=$(echo "$routes_json" | jq \
              --arg p "$p" --argjson lp "$((int_port))" --argjson ep "$((int_port))" \
              '. + [{protocol:$p,group:"direct",listen_port:$lp,external_port:$ep}]')
        fi
    done

    # 直连协议的外网端口允许与内网监听端口不同；这里在创建后统一询问一次。
    for p in "${protocols[@]}"; do
        if [[ "$p" =~ ^(reality|hysteria2|tuic)$ ]]; then
            local cur
            cur=$(echo "$routes_json" | jq -r --arg p "$p" '.[]|select(.protocol==$p)|.listen_port')
            read -rp "${PROTO_LABEL[$p]} 外网端口（回车=${cur}）: " ext_port
            ext_port="${ext_port:-$cur}"
            require_port "$ext_port"
            routes_json=$(echo "$routes_json" | jq --arg p "$p" --argjson ep "$((ext_port))" \
              'map(if .protocol==$p then .external_port=$ep else . end)')
        fi
    done
    echo "$routes_json"
}
# ── 1. 安装 ────────────────────────────────────────────
do_install() {
    local state
    state=$(load_state 2>/dev/null || true)
    [[ -n "$state" ]] && die "检测到上次配置，请先卸载或使用修改功能"

    ensure_swap
    [[ -f "$SINGBOX_BINARY" ]] && ok "sing-box 已安装" || install_singbox

    local protocols_str
    protocols_str=$(prompt_protocols)
    mapfile -t protocols <<< "$protocols_str"

    local has_cf=false has_direct=false p
    for p in "${protocols[@]}"; do
        [[ "$p" =~ ^(vless_ws|trojan_ws|vmess_ws)$ ]] && has_cf=true
        [[ "$p" =~ ^(reality|hysteria2|tuic)$ ]] && has_direct=true
    done

    local public_ip
    public_ip=$(get_public_ip)
    local domain="" zone_id=""
    if [[ "$has_cf" == "true" ]]; then
        prompt_cf
        while true; do
            read -rp "CF 绑定域名（WS 节点）: " domain || die "输入已中断"
            [[ -n "$domain" ]] || { echo "域名不能为空"; continue; }
            if zone_id=$(cf_find_zone "$domain"); then
                info "匹配到 Zone: $zone_id"; break
            fi
            echo "无法匹配 CF Zone，请重试"
        done
    fi

    local uid
    uid=$(prompt_uuid)
    local short_id="${uid:0:8}"
    local path_prefix="/${short_id}"
    local routes_json
    routes_json=$(build_routes "${protocols[@]}")

    # 直连协议参数：Reality 不需要证书；Hysteria2/TUIC 需要 TLS 证书
    local has_quic=false
    for p in "${protocols[@]}"; do
        [[ "$p" == "hysteria2" || "$p" == "tuic" ]] && has_quic=true
    done
    if [[ "$has_direct" == "true" ]]; then
        local tls_sni="" tls_mode="0"
        if [[ "$has_quic" == "true" ]]; then
            local tls_info
            tls_info=$(prompt_direct_tls "$public_ip")
            tls_sni="${tls_info%%$'\t'*}"
            tls_mode="${tls_info##*$'\t'}"
        fi

        if printf '%s\n' "${protocols[@]}" | grep -qx reality; then
            gen_reality_keypair
            local rpriv rpub rsid
            rpriv=$(jq -r '.private_key' "$REALITY_KEY_PATH")
            rpub=$(jq -r '.public_key' "$REALITY_KEY_PATH")
            rsid=$(printf '%s' "$(gen_secret)" | cut -c1-8)
            routes_json=$(echo "$routes_json" | jq \
              --arg u "$uid" --arg sk "$rpriv" --arg pk "$rpub" --arg sid "$rsid" --arg hs "www.cloudflare.com" \
              'map(if .protocol=="reality" then . + {uuid:$u,handshake_server:$hs,reality_private_key:$sk,reality_public_key:$pk,reality_short_id:$sid} else . end)')
        fi

        if printf '%s\n' "${protocols[@]}" | grep -qx hysteria2; then
            local hpw; hpw=$(gen_secret)
            routes_json=$(echo "$routes_json" | jq \
              --arg pw "$hpw" --arg cert "$DIRECT_CERT_PATH" --arg key "$DIRECT_KEY_PATH" \
              --arg sni "$tls_sni" --argjson ins "$([[ "$tls_mode" == "1" ]] && echo true || echo false)" \
              'map(if .protocol=="hysteria2" then . + {password:$pw,cert_path:$cert,key_path:$key,tls_server_name:$sni,tls_insecure:$ins} else . end)')
        fi

        if printf '%s\n' "${protocols[@]}" | grep -qx tuic; then
            local tpw; tpw=$(gen_secret)
            routes_json=$(echo "$routes_json" | jq \
              --arg pw "$tpw" --arg uuid "$uid" --arg cert "$DIRECT_CERT_PATH" --arg key "$DIRECT_KEY_PATH" \
              --arg sni "$tls_sni" --argjson ins "$([[ "$tls_mode" == "1" ]] && echo true || echo false)" \
              'map(if .protocol=="tuic" then . + {uuid:$uuid,password:$pw,cert_path:$cert,key_path:$key,tls_server_name:$sni,tls_insecure:$ins} else . end)')
        fi
    fi

    # WS 协议共用一个 UUID；Trojan 使用同值作为密码。直连 TUIC/Reality 也可复用 UUID。
    routes_json=$(echo "$routes_json" | jq --arg u "$uid" \
      'map(if .protocol=="vless_ws" or .protocol=="vmess_ws" then .+{uuid:$u}
           elif .protocol=="trojan_ws" then .+{password:$u}
           else . end)')

    echo
    echo "════════ 配置预览 ════════"
    [[ "$has_cf" == "true" ]] && echo "CF 域名: $domain"
    echo "公网 IP: $public_ip"
    echo "认证 UUID: $uid"
    echo "$routes_json" | jq -r '.[] |
      if .group=="cf" then "  \(.protocol) [CF] 内网:\(.listen_port) → CF外网:\(.external_port) → 源站:\(.origin_port) path:\(.path)"
      else "  \(.protocol) [直连] 内网:\(.listen_port) → 外网:\(.external_port)" end'
    echo "══════════════════════════"
    read -rp "确认部署? (Y/n): " confirm
    [[ "${confirm,,}" =~ ^(|y|yes)$ ]] || die "已取消"

    gen_singbox_config "$routes_json"
    [[ "$INIT_SYSTEM" == "openrc" && ! -f "$SINGBOX_OPENRC_SCRIPT" ]] && write_openrc_script
    restart_singbox

    local links_json
    if [[ "$has_cf" == "true" ]]; then
        local dns_before ssl_before origin_rules_before dns_record_id security_backup
        dns_before=$(cf_get_dns "$zone_id" "$domain" || echo "null")
        [[ -n "$dns_before" ]] || dns_before="null"
        ssl_before=$(cf_get_ssl "$zone_id")
        origin_rules_before=$(cf_get_origin_rules "$zone_id")
        dns_record_id=$(cf_upsert_dns "$zone_id" "$domain" "$public_ip")
        cf_set_ssl "$zone_id" "flexible"
        apply_origin_rules "$zone_id" "$domain" "$(echo "$routes_json" | jq '[.[]|select(.group=="cf")|{protocol,path,origin_port,external_port}]')"
        security_backup=$(cf_relax_security "$zone_id")
        ok "CF WS 路由已完成：DNS/SSL/Origin Rules"

        links_json=$(gen_all_links "$domain" "$routes_json")

        save_state "$(jq -n \
          --arg d "$domain" --arg z "$zone_id" --arg u "$uid" --arg ip "$public_ip" \
          --argjson routes "$routes_json" --argjson links "$links_json" \
          --arg drid "$dns_record_id" --argjson drec "$dns_before" --arg ssl "$ssl_before" \
          --argjson orbk "${origin_rules_before:-[]}" --argjson secbk "${security_backup:-null}" \
          '{version:2,domain:$d,zone_id:$z,uuid:$u,public_ip:$ip,routes:$routes,links:$links,
            managed_dns_record_id:$drid,dns_backup:{existed:($drec!="null"),record:$drec},
            ssl_backup:$ssl,origin_rules_backup:$orbk,security_backup:$secbk}')
    else
        links_json=$(gen_all_links "$public_ip" "$routes_json")
        save_state "$(jq -n --arg u "$uid" --arg ip "$public_ip" --argjson routes "$routes_json" --argjson links "$links_json" \
          '{version:2,domain:"",zone_id:"",uuid:$u,public_ip:$ip,routes:$routes,links:$links,
            managed_dns_record_id:"",dns_backup:{existed:false,record:null},ssl_backup:"",
            origin_rules_backup:[],security_backup:null}')
    fi

    save_links_snapshot "${domain:-$public_ip}" "$uid" "$links_json"
    echo
    ok "六协议部署完成"
    print_links "$links_json"
    echo
    echo "说明：CF WS 使用域名；Reality/Hysteria2/TUIC 使用公网 IP 直连。"
    [[ "$has_direct" == "true" ]] && echo "直连 TLS 证书: $DIRECT_CERT_PATH"
}
# ── 2. 卸载 ────────────────────────────────────────────
do_uninstall() {
    local state
    state=$(load_state 2>/dev/null || true)
    [[ -n "$state" ]] || die "未检测到部署"
    local domain zone_id
    domain=$(echo "$state" | jq -r '.domain // ""')
    zone_id=$(echo "$state" | jq -r '.zone_id // ""')
    echo "正在卸载六协议节点..."

    stop_singbox
    rm -rf "$SINGBOX_CONF_DIR"
    ok "sing-box 配置已清理"

    if [[ -n "$zone_id" ]] && load_cf_account; then
        cf_put_origin_rules "$zone_id" "$(echo "$state" | jq '.origin_rules_backup // []')" || true
        local ssl_bk; ssl_bk=$(echo "$state" | jq -r '.ssl_backup // ""')
        [[ -n "$ssl_bk" && "$ssl_bk" != "null" ]] && cf_set_ssl "$zone_id" "$ssl_bk" || true

        local dns_existed record_id
        dns_existed=$(echo "$state" | jq -r '.dns_backup.existed // false')
        record_id=$(echo "$state" | jq -r '.managed_dns_record_id // ""')
        if [[ "$dns_existed" == "true" && -n "$record_id" ]]; then
            local rp
            rp=$(echo "$state" | jq '.dns_backup.record | {type:(.type//"A"),name:(.name//""),content:(.content//""),proxied:(.proxied//false),ttl:(.ttl//1)}')
            cf_call PUT "/zones/${zone_id}/dns_records/${record_id}" "$rp" >/dev/null || true
        elif [[ -n "$record_id" ]]; then
            cf_call_raw DELETE "/zones/${zone_id}/dns_records/${record_id}" >/dev/null 2>&1 || true
        fi
        cf_restore_security "$zone_id" "$(echo "$state" | jq '.security_backup // null')" || true
        ok "CF 配置已恢复"
    fi

    remove_state
    rm -f "$LAST_LINKS_PATH" "$CF_ACCOUNT_PATH" "$REALITY_KEY_PATH"
    rm -rf "$DIRECT_TLS_DIR"
    ok "状态、凭据、直连证书/Reality 密钥已清理"
    ok "卸载完成"
}

# ── 3. 查看订阅 ────────────────────────────────────────
do_show() {
    local state
    state=$(load_state 2>/dev/null || true)
    [[ -n "$state" ]] || die "无历史订阅"
    echo "CF 域名: $(echo "$state" | jq -r '.domain // "未配置"')"
    echo "公网 IP: $(echo "$state" | jq -r '.public_ip // "?"')"
    echo "UUID: $(echo "$state" | jq -r '.uuid // "?"')"
    echo
    print_links "$(echo "$state" | jq '.links // {}')"
}

# ── 4. 修改配置 ────────────────────────────────────────
do_modify() {
    local state
    state=$(load_state 2>/dev/null || true)
    [[ -n "$state" ]] || die "未检测到部署"
    local routes_json; routes_json=$(echo "$state" | jq '.routes // []')
    echo
    echo "当前协议："
    echo "$routes_json" | jq -r '.[] |
      if .group=="cf" then "  \(.protocol) [CF] 内网:\(.listen_port) CF外网:\(.external_port) 源站:\(.origin_port) path:\(.path)"
      else "  \(.protocol) [直连] 内网:\(.listen_port) 外网:\(.external_port)" end'
    echo
    echo "  1. 修改单个协议端口"
    echo "  2. 修改所有 WS 路径"
    echo "  3. 重新生成 Reality 密钥"
    echo "  4. 重新生成直连认证密码"
    echo "  0. 返回"
    read -rp "请选择: " mc
    case "$mc" in
      0) return ;;
      1)
        read -rp "协议名（vless_ws/trojan_ws/vmess_ws/reality/hysteria2/tuic）: " p
        echo "$routes_json" | jq -e --arg p "$p" 'any(.[]; .protocol==$p)' >/dev/null || die "协议不存在"
        read -rp "新内网监听端口: " lp; require_port "$lp"
        local ep; read -rp "新外网端口: " ep; require_port "$ep"
        routes_json=$(echo "$routes_json" | jq --arg p "$p" --argjson lp "$((lp))" --argjson ep "$((ep))" \
          'map(if .protocol==$p then .listen_port=$lp|.external_port=$ep|if .group=="cf" then .origin_port=$lp else . end else . end)')
        ;;
      2)
        local np; read -rp "新的 WS 路径前缀: " np
        [[ -n "$np" ]] || die "不能为空"; [[ "$np" == /* ]] || np="/$np"
        routes_json=$(echo "$routes_json" | jq --arg p "$np" \
          'map(if .group=="cf" then .path=($p+"-"+(.protocol|if .=="vless_ws" then "vl" elif .=="trojan_ws" then "tr" else "vm" end)) else . end)')
        ;;
      3)
        echo "$routes_json" | jq -e 'any(.[]; .protocol=="reality")' >/dev/null || die "未部署 Reality"
        gen_reality_keypair
        local sk pk; sk=$(jq -r '.private_key' "$REALITY_KEY_PATH"); pk=$(jq -r '.public_key' "$REALITY_KEY_PATH")
        routes_json=$(echo "$routes_json" | jq --arg sk "$sk" --arg pk "$pk" 'map(if .protocol=="reality" then .reality_private_key=$sk|.reality_public_key=$pk else . end)')
        ;;
      4)
        local np
        read -rp "重新生成 Hysteria2/TUIC 密码？(y/N): " np
        [[ "${np,,}" =~ ^(y|yes)$ ]] || return
        routes_json=$(echo "$routes_json" | jq 'map(
          if .protocol=="hysteria2" or .protocol=="tuic" then .password="'"$(gen_secret)"'" else . end
        )')
        ;;
      *) die "无效选项" ;;
    esac

    gen_singbox_config "$routes_json"
    restart_singbox

    if [[ -n "$(echo "$state" | jq -r '.zone_id // ""')" ]] && load_cf_account; then
        apply_origin_rules "$(echo "$state" | jq -r '.zone_id')" "$(echo "$state" | jq -r '.domain')" \
          "$(echo "$routes_json" | jq '[.[]|select(.group=="cf")|{protocol,path,origin_port,external_port}]')" || true
    fi
    local host
    host=$(echo "$state" | jq -r '.domain // .public_ip')
    local links_json; links_json=$(gen_all_links "$host" "$routes_json")
    save_links_snapshot "$host" "$(echo "$state" | jq -r '.uuid')" "$links_json"
    save_state "$(echo "$state" | jq --argjson r "$routes_json" --argjson l "$links_json" '.routes=$r|.links=$l')"
    ok "配置已更新"
    print_links "$links_json"
}

# ── 5. 查看当前配置 ────────────────────────────────────
do_show_config() {
    local state; state=$(load_state 2>/dev/null || true)
    [[ -n "$state" ]] || die "未检测到部署"
    echo
    echo "CF 域名: $(echo "$state" | jq -r '.domain // "未配置"')"
    echo "公网 IP: $(echo "$state" | jq -r '.public_ip // "?"')"
    echo "UUID: $(echo "$state" | jq -r '.uuid // "?"')"
    echo
    echo "入站："
    echo "$state" | jq -r '.routes[] |
      if .group=="cf" then "  \(.protocol) [CF] 内网:\(.listen_port) CF外网:\(.external_port) 源站:\(.origin_port) path:\(.path)"
      else "  \(.protocol) [直连] 内网:\(.listen_port) 外网:\(.external_port)" end'
    echo
    echo -n "sing-box: "; svc_is_active && echo "运行中" || echo "未运行"
    echo "内存:"
    ps -o rss= -C sing-box 2>/dev/null | awk '{sum+=$1} END {if(sum) printf "  RSS: %.1f MB\n",sum/1024; else print "  无法获取"}'
    echo
    print_links "$(echo "$state" | jq '.links // {}')"
}

# ── 6. 更新外网端口 ────────────────────────────────────
do_update_ports() {
    local state; state=$(load_state 2>/dev/null || true)
    [[ -n "$state" ]] || die "未检测到部署"
    local routes_json; routes_json=$(echo "$state" | jq '.routes')
    echo "$routes_json" | jq -r '.[] | "\(.protocol)  内网:\(.listen_port)  外网:\(.external_port)"'
    local p ep
    for p in $(echo "$routes_json" | jq -r '.[].protocol'); do
        local old; old=$(echo "$routes_json" | jq -r --arg p "$p" '.[]|select(.protocol==$p)|.external_port')
        read -rp "${p} 新外网端口（当前=$old，回车不变）: " ep
        [[ -z "$ep" ]] && continue
        require_port "$ep"
        if [[ "$p" =~ ^(vless_ws|trojan_ws|vmess_ws)$ ]]; then
            [[ " $CF_EDGE_PORTS " == *" $ep "* ]] || die "CF 不支持外网端口 $ep"
        fi
        routes_json=$(echo "$routes_json" | jq --arg p "$p" --argjson ep "$((ep))" \
          'map(if .protocol==$p then .external_port=$ep else . end)')
    done
    gen_singbox_config "$routes_json"
    restart_singbox
    if [[ -n "$(echo "$state" | jq -r '.zone_id // ""')" ]] && load_cf_account; then
        apply_origin_rules "$(echo "$state" | jq -r '.zone_id')" "$(echo "$state" | jq -r '.domain')" \
          "$(echo "$routes_json" | jq '[.[]|select(.group=="cf")|{protocol,path,origin_port,external_port}]')" || true
    fi
    local host; host=$(echo "$state" | jq -r '.domain // .public_ip')
    local links_json; links_json=$(gen_all_links "$host" "$routes_json")
    save_links_snapshot "$host" "$(echo "$state" | jq -r '.uuid')" "$links_json"
    save_state "$(echo "$state" | jq --argjson r "$routes_json" --argjson l "$links_json" '.routes=$r|.links=$l')"
    ok "外网端口已更新"
    print_links "$links_json"
}

# ── 7. 重启 sing-box ───────────────────────────────────
do_restart() {
    restart_singbox
}

# ── 8. 检查连通配置 ────────────────────────────────────
do_switch_net_mode() {
    echo "六协议版本已取消全局“直连/NAT”切换。"
    echo "每个协议独立保存：group + listen_port + external_port。"
    echo "这样 CF WS 与 Reality/Hysteria2/TUIC 不会互相修改。"
}

# ── 快捷指令 ──────────────────────────────────────────
ensure_shortcut() {
    local target="/usr/local/bin/sb"
    [[ -f "$target" ]] && return
    cat > "$target" << 'SCEOF'
#!/bin/sh
exec bash <(curl -fsSL https://raw.githubusercontent.com/qiuxiaoyu001/singbox-cf-lite2/main/singbox_cf_lite.sh) "$@"
SCEOF
    chmod +x "$target"
}

# ── 主入口 ────────────────────────────────────────────
main() {
    [[ "$(id -u)" == "0" ]] || die "请使用 root 运行此脚本"
    detect_init
    install_deps
    need_cmd curl; need_cmd jq; need_cmd openssl
    ensure_shortcut

    local state current_domain="" 
    state=$(load_state 2>/dev/null || true)
    if [[ -n "$state" ]]; then
        current_domain=$(echo "$state" | jq -r '.domain // ""')
    fi

    echo
    echo "  sing-box-cf-lite — 六协议版 ($INIT_SYSTEM)"
    echo "  CF: VLESS+WS | Trojan+WS | VMess+WS"
    echo "  直连: VLESS+Reality | Hysteria2 | TUIC"
    [[ -n "$current_domain" ]] && echo "  当前 CF 域名: $current_domain"
    echo
    echo "  1. 安装/部署节点（逐协议选择）"
    echo "  2. 卸载"
    echo "  3. 查看订阅"
    echo "  4. 修改配置"
    echo "  5. 查看当前配置"
    echo "  6. 更新各协议外网端口"
    echo "  7. 重启 sing-box"
    echo "  8. 网络模式说明"
    echo
    read -rp "请选择 [1-8]: " choice
    case "$choice" in
        1) do_install ;;
        2) do_uninstall ;;
        3) do_show ;;
        4) do_modify ;;
        5) do_show_config ;;
        6) do_update_ports ;;
        7) do_restart ;;
        8) do_switch_net_mode ;;
        *) die "无效选项: $choice" ;;
    esac
}
main "$@"

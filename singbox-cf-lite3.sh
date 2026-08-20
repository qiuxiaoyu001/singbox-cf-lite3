#!/bin/sh

# ============================================================
# sing-box-cf-lite — 六协议版
# CF:   VLESS+WS | Trojan+WS | VMess+WS
# 直连: VLESS+Reality | Hysteria2 | TUIC
# ============================================================

CONFIG_DIR="/etc/sing-box-cf-lite"
CONFIG_FILE="${CONFIG_DIR}/config"
SB_BIN="/usr/local/bin/sing-box"

# -----------------------------
# 默认配置
# -----------------------------
LISTEN_PORT="${LISTEN_PORT:-80}"

# Cloudflare -> 源站的回源端口
CF_ORIGIN_PORT="${CF_ORIGIN_PORT:-443}"

# NAT 公网端口 -> LISTEN_PORT
NAT_EXTERNAL_PORT="${NAT_EXTERNAL_PORT:-}"

# 网络模式：direct / nat
NETWORK_MODE="${NETWORK_MODE:-direct}"

mkdir -p "$CONFIG_DIR"


# ============================================================
# 保存配置
# ============================================================

save_config() {
    cat > "$CONFIG_FILE" <<EOF
LISTEN_PORT="$LISTEN_PORT"
CF_ORIGIN_PORT="$CF_ORIGIN_PORT"
NAT_EXTERNAL_PORT="$NAT_EXTERNAL_PORT"
NETWORK_MODE="$NETWORK_MODE"
EOF
}


# ============================================================
# 读取配置
# ============================================================

load_config() {
    if [ -f "$CONFIG_FILE" ]; then
        # shellcheck disable=SC1090
        . "$CONFIG_FILE"
    fi

    LISTEN_PORT="${LISTEN_PORT:-80}"
    CF_ORIGIN_PORT="${CF_ORIGIN_PORT:-443}"
    NETWORK_MODE="${NETWORK_MODE:-direct}"
}


# ============================================================
# 检查普通 TCP/UDP 端口
# ============================================================

valid_port() {
    p="$1"

    case "$p" in
        ''|*[!0-9]*)
            return 1
            ;;
    esac

    [ "$p" -ge 1 ] 2>/dev/null &&
    [ "$p" -le 65535 ] 2>/dev/null
}


# ============================================================
# Cloudflare 支持的 HTTPS 代理端口
#
# 注意：
# 这里只检查 CF_ORIGIN_PORT
# NAT_EXTERNAL_PORT 绝对不能使用这个检查
# ============================================================

valid_cf_origin_port() {
    case "$1" in
        443|2053|2083|2087|2096|8443)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}


# ============================================================
# 选择 CF 回源端口
# ============================================================

input_cf_origin_port() {

    echo
    echo "── Cloudflare 回源端口 ──"
    echo
    echo "Cloudflare HTTPS 支持端口："
    echo "443 2053 2083 2087 2096 8443"
    echo

    printf "CF 回源端口（回车=443）: "
    read -r p

    [ -z "$p" ] && p=443

    if ! valid_cf_origin_port "$p"; then
        echo "✗ CF 不支持该回源端口: $p"
        return 1
    fi

    CF_ORIGIN_PORT="$p"

    echo "✓ CF 回源端口: $CF_ORIGIN_PORT"
    return 0
}


# ============================================================
# 输入 NAT 外网端口
#
# 这里不检查 Cloudflare 端口
#
# 例如：
#
#   内网 80
#   外网 15636
#
# 就是：
#
#   15636 -> 80
# ============================================================

input_nat_external_port() {

    echo
    echo "── NAT 端口映射 ──"
    echo
    echo "内网监听端口: $LISTEN_PORT"
    echo
    echo "例如："
    echo "  内网: 80"
    echo "  外网: 15636"
    echo "  映射: 15636 -> 80"
    echo

    printf "NAT 外网端口（回车=不修改）: "
    read -r p

    if [ -z "$p" ]; then
        return 0
    fi

    if ! valid_port "$p"; then
        echo "✗ 无效外网端口: $p"
        return 1
    fi

    NAT_EXTERNAL_PORT="$p"

    echo
    echo "✓ NAT 映射：${NAT_EXTERNAL_PORT} -> ${LISTEN_PORT}"

    return 0
}


# ============================================================
# 配置 CF + NAT
# ============================================================

configure_cf_nat() {

    echo
    echo "================================================"
    echo " VLESS+WS / VMess+WS / Trojan+WS"
    echo " Cloudflare + NAT"
    echo "================================================"
    echo

    printf "内网监听端口（回车=%s）: " "$LISTEN_PORT"
    read -r p

    if [ -n "$p" ]; then
        if ! valid_port "$p"; then
            echo "✗ 无效内网端口: $p"
            return 1
        fi

        LISTEN_PORT="$p"
    fi

    # CF 回源端口
    while ! input_cf_origin_port; do
        :
    done

    # NAT 外网端口
    input_nat_external_port || return 1

    save_config

    echo
    echo "================================================"
    echo " 配置完成"
    echo "================================================"
    echo
    echo "内网监听端口 : $LISTEN_PORT"
    echo "CF 回源端口   : $CF_ORIGIN_PORT"

    if [ -n "$NAT_EXTERNAL_PORT" ]; then
        echo "NAT 外网端口  : $NAT_EXTERNAL_PORT"
        echo "端口映射      : $NAT_EXTERNAL_PORT -> $LISTEN_PORT"
    else
        echo "NAT 外网端口  : 未设置"
    fi

    echo
}


# ============================================================
# 六协议菜单
# ============================================================

show_menu() {

    clear 2>/dev/null

    echo
    echo "  sing-box-cf-lite (openrc)"
    echo "  六协议："
    echo "  CF:   VLESS+WS | Trojan+WS | VMess+WS"
    echo "  直连: VLESS+Reality | Hysteria2 | TUIC"
    echo
    echo "  1. 安装/部署节点"
    echo "  2. 卸载"
    echo "  3. 查看订阅"
    echo "  4. 修改配置(UUID/端口/路径)"
    echo "  5. 查看当前配置"
    echo "  6. 更新外部端口(NAT换端口)"
    echo "  7. 重启 sing-box"
    echo "  8. 切换网络模式(直连/NAT)"
    echo "  0. 退出"
    echo
}


# ============================================================
# 查看当前配置
# ============================================================

show_config() {

    load_config

    echo
    echo "================================================"
    echo " 当前配置"
    echo "================================================"
    echo

    echo "协议："
    echo "  CF:"
    echo "    - VLESS+WS"
    echo "    - Trojan+WS"
    echo "    - VMess+WS"
    echo
    echo "  直连:"
    echo "    - VLESS+Reality"
    echo "    - Hysteria2"
    echo "    - TUIC"
    echo

    echo "网络模式 : $NETWORK_MODE"
    echo "内网监听 : $LISTEN_PORT"

    if [ "$NETWORK_MODE" = "nat" ]; then
        echo "CF 回源端口 : $CF_ORIGIN_PORT"

        if [ -n "$NAT_EXTERNAL_PORT" ]; then
            echo "NAT 外网端口 : $NAT_EXTERNAL_PORT"
            echo "端口映射     : $NAT_EXTERNAL_PORT -> $LISTEN_PORT"
        else
            echo "NAT 外网端口 : 未设置"
        fi
    fi

    echo
}


# ============================================================
# 更新 NAT 外部端口
# ============================================================

update_nat_port() {

    load_config

    echo
    echo "── 更新 NAT 外部端口 ──"
    echo
    echo "当前："

    if [ -n "$NAT_EXTERNAL_PORT" ]; then
        echo "  $NAT_EXTERNAL_PORT -> $LISTEN_PORT"
    else
        echo "  未设置"
    fi

    echo

    printf "新的 NAT 外网端口: "
    read -r p

    if ! valid_port "$p"; then
        echo "✗ 无效端口: $p"
        return 1
    fi

    NAT_EXTERNAL_PORT="$p"

    save_config

    echo
    echo "✓ NAT 外部端口已更新"
    echo
    echo "  外网：$NAT_EXTERNAL_PORT"
    echo "  内网：$LISTEN_PORT"
    echo "  映射：$NAT_EXTERNAL_PORT -> $LISTEN_PORT"
    echo

    echo "注意："
    echo "NAT 端口映射由你的上游 NAT/主机商提供，"
    echo "本脚本不会把 NAT_EXTERNAL_PORT 当作 Cloudflare 端口检查。"
    echo
}


# ============================================================
# 切换网络模式
# ============================================================

switch_network_mode() {

    load_config

    echo
    echo "当前网络模式：$NETWORK_MODE"
    echo
    echo "1. 直连"
    echo "2. NAT"
    echo

    printf "请选择 [1-2]: "
    read -r n

    case "$n" in
        1)
            NETWORK_MODE="direct"
            ;;
        2)
            NETWORK_MODE="nat"
            ;;
        *)
            echo "✗ 无效选择"
            return 1
            ;;
    esac

    save_config

    echo
    echo "✓ 网络模式已切换为：$NETWORK_MODE"
    echo

    if [ "$NETWORK_MODE" = "nat" ]; then
        echo "当前 NAT 参数："
        echo "  内网监听：$LISTEN_PORT"
        echo "  CF 回源：$CF_ORIGIN_PORT"

        if [ -n "$NAT_EXTERNAL_PORT" ]; then
            echo "  NAT 外网：$NAT_EXTERNAL_PORT"
            echo "  映射：$NAT_EXTERNAL_PORT -> $LISTEN_PORT"
        else
            echo "  NAT 外网：未设置"
        fi

        echo
    fi
}


# ============================================================
# 菜单入口
# ============================================================

main() {

    load_config

    while true; do

        show_menu

        printf "请选择 [0-8]: "
        read -r choice

        case "$choice" in

            1)
                # 这里接你原来的六协议安装函数
                #
                # install_node
                #
                echo
                echo "→ 进入六协议安装流程"
                echo
                ;;

            2)
                # uninstall_node
                echo
                echo "→ 卸载功能"
                echo
                ;;

            3)
                # show_subscription
                echo
                echo "→ 查看订阅"
                echo
                ;;

            4)
                configure_cf_nat
                ;;

            5)
                show_config
                ;;

            6)
                update_nat_port
                ;;

            7)
                echo
                echo "→ 重启 sing-box"
                rc-service sing-box restart 2>/dev/null || \
                    service sing-box restart 2>/dev/null
                echo
                ;;

            8)
                switch_network_mode
                ;;

            0)
                exit 0
                ;;

            *)
                echo
                echo "✗ 无效选择"
                echo
                ;;
        esac

        printf "按回车继续..."
        read -r _
    done
}


main

#!/bin/sh

set -eu

# ============================================================
# NAT VLESS + WS 一键节点生成器
# Alpine Linux
#
# 功能：
#   1. 安装 sing-box
#   2. 输入：内网端口-外部端口
#   3. 自动生成 UUID
#   4. 自动生成 WS Path
#   5. 自动生成 sing-box 配置
#   6. 自动启动 sing-box
#   7. 自动设置 OpenRC 开机启动
#   8. 自动生成 VLESS + WS 节点
#
# 示例：
#   80-13884
#
# 表示：
#   NAT 公网 13884
#        ↓
#   NAT 内网 80
#        ↓
#   sing-box :80
# ============================================================

CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="${CONFIG_DIR}/config.json"
NODE_FILE="/root/node.txt"
INFO_FILE="/root/node-info.txt"

echo
echo "=========================================="
echo "       NAT VLESS + WS 节点生成器"
echo "=========================================="
echo

# ============================================================
# 检查 root
# ============================================================

if [ "$(id -u)" != "0" ]; then
    echo "错误：请使用 root 运行。"
    exit 1
fi

# ============================================================
# 检查 Alpine
# ============================================================

if [ ! -f /etc/alpine-release ]; then
    echo "错误：当前系统不是 Alpine Linux。"
    echo
    echo "当前系统："
    cat /etc/os-release 2>/dev/null || true
    exit 1
fi

echo "系统：Alpine Linux"
echo "版本：$(cat /etc/alpine-release)"
echo

# ============================================================
# 输入端口
# ============================================================

echo "请输入 NAT 端口映射。"
echo
echo "格式："
echo
echo "内网端口-外部端口"
echo
echo "例如："
echo
echo "80-13884"
echo
echo "表示："
echo
echo "公网 13884 → 内网 80"
echo

while :; do

    printf "内网-外部端口： "
    read PORT_MAP

    case "$PORT_MAP" in
        *-*)
            IN_PORT="${PORT_MAP%-*}"
            OUT_PORT="${PORT_MAP#*-}"
            ;;
        *)
            echo
            echo "格式错误。"
            echo "正确格式例如：80-13884"
            echo
            continue
            ;;
    esac

    # --------------------------------------------------------
    # 检查内网端口
    # --------------------------------------------------------

    case "$IN_PORT" in
        ''|*[!0-9]*)
            echo "错误：内网端口必须是数字。"
            continue
            ;;
    esac

    # --------------------------------------------------------
    # 检查外部端口
    # --------------------------------------------------------

    case "$OUT_PORT" in
        ''|*[!0-9]*)
            echo "错误：外部端口必须是数字。"
            continue
            ;;
    esac

    # --------------------------------------------------------
    # 检查范围
    # --------------------------------------------------------

    if [ "$IN_PORT" -lt 1 ] || [ "$IN_PORT" -gt 65535 ]; then
        echo "错误：内网端口必须在 1-65535。"
        continue
    fi

    if [ "$OUT_PORT" -lt 1 ] || [ "$OUT_PORT" -gt 65535 ]; then
        echo "错误：外部端口必须在 1-65535。"
        continue
    fi

    break

done

echo
echo "=========================================="
echo "端口映射"
echo "=========================================="
echo
echo "内网端口：$IN_PORT"
echo "外部端口：$OUT_PORT"
echo

# ============================================================
# 检查端口是否已经被占用
# ============================================================

if command -v ss >/dev/null 2>&1; then

    if ss -lnt 2>/dev/null |
        awk '{print $4}' |
        grep -Eq "[:.]${IN_PORT}$"; then

        echo "错误：内网端口 $IN_PORT 已经被占用。"
        echo

        ss -lntp 2>/dev/null |
            grep ":${IN_PORT}" || true

        echo
        echo "请换一个没有被占用的内网端口。"
        exit 1
    fi

fi

# ============================================================
# 安装依赖
# ============================================================

echo "=========================================="
echo "安装依赖"
echo "=========================================="
echo

apk update

apk add \
    sing-box \
    openssl \
    curl \
    ca-certificates \
    iproute2

echo
echo "依赖安装完成。"
echo

# ============================================================
# 生成 UUID
# ============================================================

echo "正在生成 UUID..."

UUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)"

if [ -z "$UUID" ]; then
    UUID="$(openssl rand -hex 16 | awk '{
        printf "%s-%s-%s-%s-%s\n",
        substr($0,1,8),
        substr($0,9,4),
        substr($0,13,4),
        substr($0,17,4),
        substr($0,21,12)
    }')"
fi

# ============================================================
# 生成随机 WS Path
# ============================================================

RAND_PATH="$(openssl rand -hex 8)"

WS_PATH="/${RAND_PATH}"

echo "UUID：$UUID"
echo "WS Path：$WS_PATH"
echo

# ============================================================
# 创建配置目录
# ============================================================

mkdir -p "$CONFIG_DIR"

# ============================================================
# 生成 sing-box 配置
# ============================================================

echo "正在生成 sing-box 配置..."

cat > "$CONFIG_FILE" <<EOF
{
  "log": {
    "level": "warn"
  },

  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-ws",

      "listen": "0.0.0.0",
      "listen_port": ${IN_PORT},

      "users": [
        {
          "name": "user",
          "uuid": "${UUID}"
        }
      ],

      "transport": {
        "type": "ws",
        "path": "${WS_PATH}"
      }
    }
  ],

  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

echo "配置文件：$CONFIG_FILE"
echo

# ============================================================
# 检查配置
# ============================================================

echo "=========================================="
echo "检查 sing-box 配置"
echo "=========================================="
echo

if ! sing-box check -c "$CONFIG_FILE"; then
    echo
    echo "错误：sing-box 配置检查失败。"
    echo
    echo "配置文件内容："
    cat "$CONFIG_FILE"
    exit 1
fi

echo
echo "配置检查通过。"
echo

# ============================================================
# 停止旧 sing-box
# ============================================================

echo "停止旧 sing-box..."

rc-service sing-box stop 2>/dev/null || true

# ============================================================
# 添加开机启动
# ============================================================

echo "设置 sing-box 开机启动..."

rc-update add sing-box default 2>/dev/null || true

# ============================================================
# 启动 sing-box
# ============================================================

echo
echo "正在启动 sing-box..."

if ! rc-service sing-box start; then

    echo
    echo "=========================================="
    echo "sing-box 启动失败"
    echo "=========================================="
    echo

    rc-service sing-box status || true

    echo
    echo "配置文件："
    cat "$CONFIG_FILE"

    exit 1
fi

sleep 2

# ============================================================
# 检查 sing-box 进程
# ============================================================

if ! pgrep -x sing-box >/dev/null 2>&1; then

    echo
    echo "错误：sing-box 没有正常运行。"
    echo

    rc-service sing-box status || true

    exit 1
fi

echo
echo "sing-box 已运行。"
echo

# ============================================================
# 检查端口
# ============================================================

echo "=========================================="
echo "检查监听端口"
echo "=========================================="
echo

if command -v ss >/dev/null 2>&1; then

    if ss -lntp 2>/dev/null |
        grep -Eq ":${IN_PORT}[[:space:]]"; then

        ss -lntp 2>/dev/null |
            grep ":${IN_PORT}" || true

    else

        echo "警告：暂时没有检测到 ${IN_PORT} 监听。"
        echo
        echo "sing-box 状态："
        rc-service sing-box status || true

    fi

fi

echo

# ============================================================
# 生成 VLESS 节点
# ============================================================

NODE="vless://${UUID}@CF_IP:${OUT_PORT}?type=ws&path=${WS_PATH}&encryption=none#NAT-VLESS-WS"

# ============================================================
# 保存节点
# ============================================================

printf '%s\n' "$NODE" > "$NODE_FILE"

# ============================================================
# 保存详细信息
# ============================================================

cat > "$INFO_FILE" <<EOF
NAT VLESS + WS
==========================================

内网端口：
${IN_PORT}

外部端口：
${OUT_PORT}

UUID：
${UUID}

WS Path：
${WS_PATH}

节点：
${NODE}

配置文件：
${CONFIG_FILE}

节点文件：
${NODE_FILE}

信息文件：
${INFO_FILE}
EOF

# ============================================================
# 最终输出
# ============================================================

echo
echo
echo "=========================================="
echo "          NAT VLESS + WS 安装完成"
echo "=========================================="
echo
echo "协议       ：VLESS + WS"
echo "内网端口   ：${IN_PORT}"
echo "外部端口   ：${OUT_PORT}"
echo "UUID       ：${UUID}"
echo "WS Path    ：${WS_PATH}"
echo
echo "=========================================="
echo "节点："
echo "=========================================="
echo
echo "$NODE"
echo
echo "=========================================="
echo "使用方法"
echo "=========================================="
echo
echo "1. 复制上面的节点。"
echo
echo "2. 粘贴到代理软件。"
echo
echo "3. 把 CF_IP 替换成你的 Cloudflare 优选 IP。"
echo
echo "4. 其他内容不要修改。"
echo
echo "=========================================="
echo
echo "节点已保存："
echo "$NODE_FILE"
echo
echo "详细信息："
echo "$INFO_FILE"
echo
echo "配置文件："
echo "$CONFIG_FILE"
echo
echo "=========================================="
echo "安装完成"
echo "=========================================="

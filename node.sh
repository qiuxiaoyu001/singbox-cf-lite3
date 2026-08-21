cat > /root/install-node.sh <<'EOF'
#!/bin/sh

set -eu

# ============================================================
# NAT VLESS + WS 单协议版
# Alpine Linux
#
# 功能：
# 1. 安装 sing-box
# 2. 自动生成 UUID
# 3. 输入 内网端口-外部端口
# 4. 自动生成 VLESS + WS
# 5. 自动启动 sing-box
# 6. 自动设置 OpenRC 开机启动
#
# 示例：
#   内网-外部端口：80-13884
#
# 最终：
#   NAT 公网 13884
#        ↓
#   NAT 内网 80
#        ↓
#   sing-box :80
# ============================================================

CONFIG_DIR="/etc/sing-box"
CONFIG_FILE="${CONFIG_DIR}/config.json"
NODE_FILE="/root/node.txt"

echo
echo "=========================================="
echo "       NAT VLESS + WS 一键安装"
echo "=========================================="
echo

# ------------------------------------------------------------
# 检查 root
# ------------------------------------------------------------

if [ "$(id -u)" != "0" ]; then
    echo "错误：请使用 root 运行。"
    exit 1
fi

# ------------------------------------------------------------
# 检查 Alpine
# ------------------------------------------------------------

if [ ! -f /etc/alpine-release ]; then
    echo "错误：这个脚本目前针对 Alpine Linux。"
    exit 1
fi

echo "系统：Alpine Linux"
echo

# ------------------------------------------------------------
# 输入端口映射
# ------------------------------------------------------------

echo "请输入 NAT 端口映射。"
echo
echo "例如："
echo "80-13884"
echo
echo "表示："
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
            echo "格式错误，请使用：80-13884"
            echo
            continue
            ;;
    esac

    case "$IN_PORT" in
        ''|*[!0-9]*)
            echo "内网端口错误。"
            continue
            ;;
    esac

    case "$OUT_PORT" in
        ''|*[!0-9]*)
            echo "外部端口错误。"
            continue
            ;;
    esac

    if [ "$IN_PORT" -lt 1 ] || [ "$IN_PORT" -gt 65535 ]; then
        echo "内网端口必须是 1-65535。"
        continue
    fi

    if [ "$OUT_PORT" -lt 1 ] || [ "$OUT_PORT" -gt 65535 ]; then
        echo "外部端口必须是 1-65535。"
        continue
    fi

    break
done

echo
echo "内网端口：$IN_PORT"
echo "外部端口：$OUT_PORT"
echo

# ------------------------------------------------------------
# 检查内网端口是否已经被占用
# ------------------------------------------------------------

if command -v ss >/dev/null 2>&1; then

    if ss -lnt 2>/dev/null |
        awk '{print $4}' |
        grep -Eq "[:.]${IN_PORT}$"; then

        echo "错误：内网端口 $IN_PORT 已经被其他程序占用。"
        echo
        echo "当前监听："
        ss -lntp 2>/dev/null | grep ":${IN_PORT}" || true
        echo
        echo "请换一个没有被占用的内网端口。"
        exit 1
    fi

fi

# ------------------------------------------------------------
# 安装基础工具
# ------------------------------------------------------------

echo "正在安装依赖..."

apk update

apk add \
    sing-box \
    openssl \
    curl \
    ca-certificates \
    iproute2

echo

# ------------------------------------------------------------
# 生成 UUID
# ------------------------------------------------------------

UUID="$(cat /proc/sys/kernel/random/uuid 2>/dev/null || true)"

if [ -z "$UUID" ]; then
    UUID="$(openssl rand -hex 16 | sed 's/\(..\)/\1/g' | awk '{
        printf "%s-%s-%s-%s-%s\n",
        substr($0,1,8),
        substr($0,9,4),
        substr($0,13,4),
        substr($0,17,4),
        substr($0,21,12)
    }')"
fi

# ------------------------------------------------------------
# 生成随机 WS Path
# ------------------------------------------------------------

RAND_PATH="$(openssl rand -hex 8)"
WS_PATH="/${RAND_PATH}"

# ------------------------------------------------------------
# 创建配置目录
# ------------------------------------------------------------

mkdir -p "$CONFIG_DIR"

# ------------------------------------------------------------
# 写 sing-box 配置
# ------------------------------------------------------------

cat > "$CONFIG_FILE" <<JSON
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
JSON

# ------------------------------------------------------------
# 检查配置
# ------------------------------------------------------------

echo "正在检查 sing-box 配置..."

if ! sing-box check -c "$CONFIG_FILE"; then
    echo
    echo "配置检查失败。"
    echo "配置文件：$CONFIG_FILE"
    exit 1
fi

echo "配置检查通过。"
echo

# ------------------------------------------------------------
# 停止旧 sing-box
# ------------------------------------------------------------

rc-service sing-box stop 2>/dev/null || true

# ------------------------------------------------------------
# 设置开机启动
# ------------------------------------------------------------

rc-update add sing-box default 2>/dev/null || true

# ------------------------------------------------------------
# 启动 sing-box
# ------------------------------------------------------------

echo "正在启动 sing-box..."

if ! rc-service sing-box start; then
    echo
    echo "sing-box 启动失败。"
    echo
    echo "配置："
    cat "$CONFIG_FILE"
    echo
    exit 1
fi

sleep 2

# ------------------------------------------------------------
# 检查进程
# ------------------------------------------------------------

if ! pgrep -x sing-box >/dev/null 2>&1; then
    echo
    echo "错误：sing-box 没有正常运行。"
    echo
    rc-service sing-box status || true
    exit 1
fi

# ------------------------------------------------------------
# 检查监听端口
# ------------------------------------------------------------

echo
echo "检查监听端口..."

if command -v ss >/dev/null 2>&1; then
    ss -lntp 2>/dev/null | grep ":${IN_PORT}" || true
fi

# ------------------------------------------------------------
# 生成 VLESS 节点
# ------------------------------------------------------------

NODE="vless://${UUID}@CF_IP:${OUT_PORT}?type=ws&path=${WS_PATH}&encryption=none#NAT-VLESS-WS"

printf '%s\n' "$NODE" > "$NODE_FILE"

# ------------------------------------------------------------
# 保存信息
# ------------------------------------------------------------

cat > /root/node-info.txt <<INFO
NAT VLESS + WS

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

配置：
${CONFIG_FILE}
INFO

# ------------------------------------------------------------
# 完成
# ------------------------------------------------------------

echo
echo "=========================================="
echo "             安装完成"
echo "=========================================="
echo
echo "协议       ：VLESS + WS"
echo "内网端口   ：${IN_PORT}"
echo "外部端口   ：${OUT_PORT}"
echo "UUID       ：${UUID}"
echo "WS Path    ：${WS_PATH}"
echo
echo "节点："
echo
echo "$NODE"
echo
echo "=========================================="
echo
echo "使用方法："
echo
echo "把上面的节点复制到代理软件。"
echo
echo "然后把："
echo
echo "CF_IP"
echo
echo "替换成你自己的 Cloudflare 优选 IP。"
echo
echo "不要修改端口、UUID、WS Path。"
echo
echo "节点已保存："
echo "$NODE_FILE"
echo
echo "配置已保存："
echo "$CONFIG_FILE"
echo
echo "=========================================="

#!/usr/bin/env bash

# ============================================================
# NAT VLESS + WS 节点生成器
# 不需要本地 config.json
# 只需要输入：
#   内网端口-外部端口
#
# 例如：
#   80-15636
# ============================================================

set -u

clear 2>/dev/null || true

echo "=========================================="
echo "      NAT VLESS + WS 节点生成器"
echo "=========================================="
echo

# ------------------------------------------------------------
# GitHub 配置
# ------------------------------------------------------------

GITHUB_RAW="https://raw.githubusercontent.com/qiuxiaoyu001/singbox-cf-lite3/main"

# 远程配置文件
REMOTE_CONFIG="${GITHUB_RAW}/config.json"

# 本地临时配置
CONFIG_FILE="/tmp/singbox-node-config.json"

# ------------------------------------------------------------
# 下载 config.json
# ------------------------------------------------------------

echo "正在从 GitHub 获取配置..."

if ! curl -fsSL \
    --connect-timeout 10 \
    --max-time 20 \
    "$REMOTE_CONFIG" \
    -o "$CONFIG_FILE"
then

    echo
    echo "获取 config.json 失败。"
    echo
    echo "请确认 GitHub 仓库中存在："
    echo
    echo "config.json"
    echo
    echo "地址："
    echo "$REMOTE_CONFIG"
    exit 1
fi

# ------------------------------------------------------------
# 检查配置是否为空
# ------------------------------------------------------------

if [ ! -s "$CONFIG_FILE" ]; then
    echo
    echo "错误：获取到的 config.json 是空文件。"
    exit 1
fi

# ------------------------------------------------------------
# 输入端口
# ------------------------------------------------------------

echo
echo "格式：内网端口-外部端口"
echo "例如：80-15636"
echo

read -rp "内网-外部端口： " PORT_MAP

if [[ ! "$PORT_MAP" =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
    echo
    echo "格式错误！"
    echo
    echo "正确格式：80-15636"
    exit 1
fi

IN_PORT="${BASH_REMATCH[1]}"
OUT_PORT="${BASH_REMATCH[2]}"

# ------------------------------------------------------------
# 检查端口
# ------------------------------------------------------------

if [ "$IN_PORT" -lt 1 ] || [ "$IN_PORT" -gt 65535 ]; then
    echo
    echo "错误：内网端口必须是 1-65535。"
    exit 1
fi

if [ "$OUT_PORT" -lt 1 ] || [ "$OUT_PORT" -gt 65535 ]; then
    echo
    echo "错误：外部端口必须是 1-65535。"
    exit 1
fi

# ------------------------------------------------------------
# 自动读取 UUID
# ------------------------------------------------------------

UUID="$(
    grep -oE \
    '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' \
    "$CONFIG_FILE" |
    head -n 1
)"

if [ -z "$UUID" ]; then
    echo
    echo "错误：无法从 GitHub 配置中读取 UUID。"
    echo
    exit 1
fi

# ------------------------------------------------------------
# 自动读取 WS Path
# ------------------------------------------------------------

WS_PATH="$(
    grep -oE \
    '"path"[[:space:]]*:[[:space:]]*"[^"]+"' \
    "$CONFIG_FILE" |
    head -n 1 |
    sed -E 's/.*"path"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/'
)"

if [ -z "$WS_PATH" ]; then
    WS_PATH="/"
fi

# ------------------------------------------------------------
# 自动编码 WS Path
# ------------------------------------------------------------

ENCODED_PATH="$(
    printf '%s' "$WS_PATH" |
    sed \
        -e 's/%/%25/g' \
        -e 's/#/%23/g' \
        -e 's/?/%3F/g' \
        -e 's/ /%20/g'
)"

# ------------------------------------------------------------
# 生成 VLESS 节点
# ------------------------------------------------------------

NODE="vless://${UUID}@CF_IP:${OUT_PORT}?type=ws&path=${ENCODED_PATH}#VLESS-WS"

# ------------------------------------------------------------
# 生成新的 config.json
#
# 把原来的内网 port 自动替换成用户输入的 IN_PORT
# ------------------------------------------------------------

if command -v python3 >/dev/null 2>&1; then

    python3 - "$CONFIG_FILE" "$IN_PORT" <<'PY'
import json
import sys

filename = sys.argv[1]
port = int(sys.argv[2])

with open(filename, "r", encoding="utf-8") as f:
    data = json.load(f)

# 兼容旧版配置
if "inbounds" in data and data["inbounds"]:
    inbound = data["inbounds"][0]

    if "port" in inbound:
        inbound["port"] = port

    if "listen_port" in inbound:
        inbound["listen_port"] = port

with open(filename, "w", encoding="utf-8") as f:
    json.dump(
        data,
        f,
        ensure_ascii=False,
        indent=4
    )

    f.write("\n")
PY

else

    # 没有 python3 时，仅替换旧格式的 port
    sed -i \
        -E "0,/\"port\"[[:space:]]*:[[:space:]]*[0-9]+/s//\"port\": ${IN_PORT}/" \
        "$CONFIG_FILE" \
        2>/dev/null || true

fi

# ------------------------------------------------------------
# 输出
# ------------------------------------------------------------

echo
echo "=========================================="
echo "          节点生成成功"
echo "=========================================="
echo
echo "内网端口 ：$IN_PORT"
echo "外部端口 ：$OUT_PORT"
echo "UUID     ：$UUID"
echo "WS Path  ：$WS_PATH"
echo
echo "VLESS 节点："
echo
echo "$NODE"
echo
echo "=========================================="
echo
echo "使用方法："
echo
echo "1. 复制上面的 VLESS 节点"
echo
echo "2. 粘贴到代理软件"
echo
echo "3. 找到："
echo
echo "   CF_IP"
echo
echo "4. 把 CF_IP 替换成你自己优选的 Cloudflare IP"
echo
echo "5. 其他内容不要修改"
echo
echo "=========================================="
echo
echo "本次生成的配置已保存到："
echo "$CONFIG_FILE"
echo

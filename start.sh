#!/bin/sh
# VLESS-WS + 固定 Cloudflare Tunnel（支持 ARGO_AUTH token）
set -eu

PORT="${PORT:-8001}"
WS_PATH="${WS_PATH:-/ws}"
UUID="${UUID:-75d0371a-2afa-42d9-a42d-9c7f519e04f1}"
ARGO_AUTH="${ARGO_AUTH:-}"

# 确保 WS_PATH 以 / 开头
case "$WS_PATH" in
    /*) ;;
    *) WS_PATH="/$WS_PATH" ;;
esac

echo "=========================================="
echo "  VLESS-WS + Fixed Cloudflare Tunnel"
echo "=========================================="
echo "UUID:     ${UUID}"
echo "PORT:     ${PORT}"
echo "WS_PATH:  ${WS_PATH}"
if [ -n "$ARGO_AUTH" ]; then
    echo "TUNNEL:   fixed (token provided)"
else
    echo "TUNNEL:   quick (trycloudflare)"
fi
echo "=========================================="

mkdir -p /etc/xray

cat > /etc/xray/config.json <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${PORT},
      "protocol": "vless",
      "settings": {
        "users": [
          {
            "id": "${UUID}"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": {
          "path": "${WS_PATH}"
        }
      }
    }
  ],
  "outbounds": [
    {
      "protocol": "freedom",
      "tag": "direct"
    }
  ]
}
EOF

echo "Starting Xray on 0.0.0.0:${PORT} ..."
xray run -c /etc/xray/config.json &
XRAY_PID=$!

sleep 2

if [ -n "$ARGO_AUTH" ]; then
    echo "Starting cloudflared with fixed tunnel token ..."
    cloudflared tunnel --no-autoupdate --protocol quic run --token "$ARGO_AUTH" &
else
    echo "Starting cloudflared quick tunnel ..."
    rm -f /tmp/cloudflared.log
    cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${PORT}" > /tmp/cloudflared.log 2>&1 &
fi
CF_PID=$!

if [ -z "$ARGO_AUTH" ]; then
    i=0
    while [ "$i" -lt 60 ]; do
        TUNNEL_URL="$(grep -oE 'https://[A-Za-z0-9.-]+\.trycloudflare\.com' /tmp/cloudflared.log 2>/dev/null | head -n 1 || true)"
        if [ -n "$TUNNEL_URL" ]; then
            TUNNEL_HOST="$(echo "$TUNNEL_URL" | sed 's#https://##')"
            echo "Tunnel: ${TUNNEL_HOST}"
            ENCODED_PATH="$(echo "${WS_PATH}" | sed 's#/#%2F#g')"
            echo "VLESS: vless://${UUID}@${TUNNEL_HOST}:443?encryption=none&security=tls&sni=${TUNNEL_HOST}&type=ws&host=${TUNNEL_HOST}&path=${ENCODED_PATH}#OutPlane-CF"
            break
        fi
        sleep 1
        i=$((i + 1))
    done
fi

echo "Services started. Xray PID=${XRAY_PID} cloudflared PID=${CF_PID}"

while true; do
    if ! kill -0 "${XRAY_PID}" 2>/dev/null; then
        echo "Xray stopped, exiting."
        exit 1
    fi
    if ! kill -0 "${CF_PID}" 2>/dev/null; then
        echo "cloudflared stopped, exiting."
        exit 1
    fi
    sleep 30
done

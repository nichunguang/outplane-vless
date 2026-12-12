#!/bin/sh
# VLESS-WS + 固定 Cloudflare Tunnel
# 3000 端口起 HTTP 健康检查服务（满足平台要求），8001 端口跑 xray（隧道回源）
set -eu

HEALTH_PORT="${PORT:-3000}"
XRAY_PORT="${XRAY_PORT:-8001}"
WS_PATH="${WS_PATH:-/vless-argo}"
UUID="${UUID:-75d0371a-2afa-42d9-a42d-9c7f519e04f1}"
ARGO_AUTH="${ARGO_AUTH:-}"

case "$WS_PATH" in
    /*) ;;
    *) WS_PATH="/$WS_PATH" ;;
esac

echo "=========================================="
echo "  VLESS-WS + Fixed Cloudflare Tunnel"
echo "=========================================="
echo "Health port: ${HEALTH_PORT}"
echo "Xray port:   ${XRAY_PORT}"
echo "WS_PATH:     ${WS_PATH}"
echo "UUID:        ${UUID}"
if [ -n "$ARGO_AUTH" ]; then
    echo "Tunnel:      fixed (token)"
else
    echo "Tunnel:      quick (trycloudflare)"
fi
echo "=========================================="

# ---------- 1. 健康检查 HTTP 服务（平台要求 PORT 端口返回 HTTP） ----------
mkdir -p /tmp/ncwww
printf 'ok' > /tmp/ncwww/index.html
if command -v busybox >/dev/null 2>&1; then
    busybox httpd -p "$HEALTH_PORT" -h /tmp/ncwww
else
    ( while true; do
        printf 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok' | nc -l -p "$HEALTH_PORT" -q 1 2>/dev/null || sleep 1
      done ) &
fi
echo "Health server listening on :${HEALTH_PORT}"

# ---------- 2. xray（VLESS over WebSocket） ----------
mkdir -p /etc/xray
cat > /etc/xray/config.json <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "listen": "0.0.0.0",
      "port": ${XRAY_PORT},
      "protocol": "vless",
      "settings": {
        "users": [ { "id": "${UUID}" } ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "ws",
        "security": "none",
        "wsSettings": { "path": "${WS_PATH}" }
      }
    }
  ],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" } ]
}
EOF

echo "Starting xray on 0.0.0.0:${XRAY_PORT} ..."
xray run -c /etc/xray/config.json > /tmp/xray.log 2>&1 &
XRAY_PID=$!
sleep 2

if kill -0 "$XRAY_PID" 2>/dev/null; then
    echo "xray is running (pid ${XRAY_PID})"
else
    echo "xray FAILED to start. log:"
    cat /tmp/xray.log
fi

# ---------- 3. cloudflared ----------
if [ -n "$ARGO_AUTH" ]; then
    echo "Starting cloudflared with fixed tunnel token (quic) ..."
    cloudflared tunnel --no-autoupdate --protocol quic run --token "$ARGO_AUTH" > /tmp/cf.log 2>&1 &
else
    echo "Starting cloudflared quick tunnel ..."
    cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${XRAY_PORT}" > /tmp/cf.log 2>&1 &
fi
CF_PID=$!
sleep 3

if kill -0 "$CF_PID" 2>/dev/null; then
    echo "cloudflared is running (pid ${CF_PID})"
else
    echo "cloudflared FAILED to start. log:"
    cat /tmp/cf.log
fi

if [ -z "$ARGO_AUTH" ]; then
    i=0
    while [ "$i" -lt 60 ]; do
        TUNNEL_URL="$(grep -oE 'https://[A-Za-z0-9.-]+\.trycloudflare\.com' /tmp/cf.log 2>/dev/null | head -n 1 || true)"
        if [ -n "$TUNNEL_URL" ]; then
            TUNNEL_HOST="$(echo "$TUNNEL_URL" | sed 's#https://##')"
            ENCODED_PATH="$(echo "${WS_PATH}" | sed 's#/#%2F#g')"
            echo "VLESS: vless://${UUID}@${TUNNEL_HOST}:443?encryption=none&security=tls&sni=${TUNNEL_HOST}&type=ws&host=${TUNNEL_HOST}&path=${ENCODED_PATH}#CF"
            break
        fi
        sleep 1
        i=$((i + 1))
    done
fi

echo "All services started."

# ---------- 保活 ----------
while true; do
    if ! kill -0 "$XRAY_PID" 2>/dev/null; then
        echo "xray died, restarting..."
        xray run -c /etc/xray/config.json > /tmp/xray.log 2>&1 &
        XRAY_PID=$!
    fi
    if ! kill -0 "$CF_PID" 2>/dev/null; then
        echo "cloudflared died, restarting..."
        if [ -n "$ARGO_AUTH" ]; then
            cloudflared tunnel --no-autoupdate --protocol quic run --token "$ARGO_AUTH" > /tmp/cf.log 2>&1 &
        else
            cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${XRAY_PORT}" > /tmp/cf.log 2>&1 &
        fi
        CF_PID=$!
    fi
    sleep 20
done

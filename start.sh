#!/bin/sh
# VLESS-WS + 固定 Cloudflare Tunnel
# 健康检查：cloudflared 自带 metrics HTTP 服务监听 3000
# 业务：xray 监听 8001，cloudflared 用 token 连固定隧道（隧道 ingress 指向 127.0.0.1:8001）
# 不使用 set -e，避免单条命令失败导致脚本退出

XRAY_PORT="${XRAY_PORT:-8001}"
WS_PATH="${WS_PATH:-/vless-argo}"
UUID="${UUID:-75d0371a-2afa-42d9-a42d-9c7f519e04f1}"
ARGO_AUTH="${ARGO_AUTH:-}"
HEALTH_PORT="${PORT:-3000}"

echo "=========== BOOT ==========="
echo "HEALTH_PORT  : ${HEALTH_PORT}"
echo "XRAY_PORT    : ${XRAY_PORT}"
echo "WS_PATH      : ${WS_PATH}"
echo "UUID         : ${UUID}"
echo "ARGO_AUTH set: $([ -n "$ARGO_AUTH" ] && echo yes || echo no)"
echo "============================"

# ---------- 1. xray（VLESS over WebSocket） ----------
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

echo "starting xray on :${XRAY_PORT}"
xray run -c /etc/xray/config.json > /tmp/xray.log 2>&1 &
XRAY_PID=$!
sleep 2
if kill -0 "$XRAY_PID" 2>/dev/null; then
    echo "xray OK (pid $XRAY_PID)"
else
    echo "xray FAILED:"
    cat /tmp/xray.log
fi

# ---------- 2. cloudflared：metrics 监听健康端口 + 连固定隧道 ----------
if [ -n "$ARGO_AUTH" ]; then
    echo "starting cloudflared (quic), metrics on 0.0.0.0:${HEALTH_PORT}"
    cloudflared tunnel --no-autoupdate --protocol quic --metrics "0.0.0.0:${HEALTH_PORT}" run --token "$ARGO_AUTH" > /tmp/cf.log 2>&1 &
else
    echo "starting cloudflared quick tunnel, metrics on 0.0.0.0:${HEALTH_PORT}"
    cloudflared tunnel --no-autoupdate --metrics "0.0.0.0:${HEALTH_PORT}" --url "http://127.0.0.1:${XRAY_PORT}" > /tmp/cf.log 2>&1 &
fi
CF_PID=$!
sleep 5

if kill -0 "$CF_PID" 2>/dev/null; then
    echo "cloudflared OK (pid $CF_PID)"
else
    echo "cloudflared FAILED:"
    tail -20 /tmp/cf.log 2>/dev/null
fi

if command -v wget >/dev/null 2>&1; then
    echo "self-test /ready: $(wget -q -O - "http://127.0.0.1:${HEALTH_PORT}/ready" 2>&1 || echo FAIL)"
fi

echo "--- cloudflared log tail ---"
tail -12 /tmp/cf.log 2>/dev/null || echo "(no log)"
echo "=========== READY ==========="

# ---------- 3. 保活 ----------
while true; do
    if ! kill -0 "$XRAY_PID" 2>/dev/null; then
        echo "xray died, restarting"
        xray run -c /etc/xray/config.json >> /tmp/xray.log 2>&1 &
        XRAY_PID=$!
    fi
    if ! kill -0 "$CF_PID" 2>/dev/null; then
        echo "cloudflared died, restarting"
        if [ -n "$ARGO_AUTH" ]; then
            cloudflared tunnel --no-autoupdate --protocol quic --metrics "0.0.0.0:${HEALTH_PORT}" run --token "$ARGO_AUTH" >> /tmp/cf.log 2>&1 &
        else
            cloudflared tunnel --no-autoupdate --metrics "0.0.0.0:${HEALTH_PORT}" --url "http://127.0.0.1:${XRAY_PORT}" >> /tmp/cf.log 2>&1 &
        fi
        CF_PID=$!
    fi
    sleep 20
done

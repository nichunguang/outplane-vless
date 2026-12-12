#!/bin/sh
# VLESS-WS + 固定 Cloudflare Tunnel
# 健康检查：3000 + 8080 双端口（平台要求 HTTP 可达）
# 业务：xray 监听 8001，cloudflared 用 token 连固定隧道
# 注意：不使用 set -e，避免单条命令失败导致整个脚本退出

XRAY_PORT="${XRAY_PORT:-8001}"
WS_PATH="${WS_PATH:-/vless-argo}"
UUID="${UUID:-75d0371a-2afa-42d9-a42d-9c7f519e04f1}"
ARGO_AUTH="${ARGO_AUTH:-}"

echo "=========== BOOT ==========="
echo "PORT env     : ${PORT:-unset}"
echo "XRAY_PORT    : ${XRAY_PORT}"
echo "WS_PATH      : ${WS_PATH}"
echo "UUID         : ${UUID}"
echo "ARGO_AUTH set: $([ -n "$ARGO_AUTH" ] && echo yes || echo no)"
echo "busybox httpd: $(busybox --list 2>/dev/null | grep -cx httpd)"
echo "============================"

mkdir -p /tmp/ncwww
printf 'ok' > /tmp/ncwww/index.html

start_health() {
    p="$1"
    if busybox --list 2>/dev/null | grep -qx httpd; then
        busybox httpd -p "$p" -h /tmp/ncwww
        echo "health: busybox httpd on $p"
    else
        ( while true; do
            printf 'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok' \
              | nc -l -p "$p" -q 1 2>/dev/null || sleep 0.3
          done ) &
        echo "health: nc loop on $p"
    fi
}

start_health 3000
start_health 8080
sleep 1

if command -v wget >/dev/null 2>&1; then
    echo "self-test 3000: $(wget -q -O - http://127.0.0.1:3000/ 2>&1 || echo FAIL)"
    echo "self-test 8080: $(wget -q -O - http://127.0.0.1:8080/ 2>&1 || echo FAIL)"
fi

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

if [ -n "$ARGO_AUTH" ]; then
    echo "starting cloudflared fixed tunnel (quic)"
    cloudflared tunnel --no-autoupdate --protocol quic run --token "$ARGO_AUTH" > /tmp/cf.log 2>&1 &
else
    echo "starting cloudflared quick tunnel"
    cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${XRAY_PORT}" > /tmp/cf.log 2>&1 &
fi
CF_PID=$!
sleep 5
if kill -0 "$CF_PID" 2>/dev/null; then
    echo "cloudflared OK (pid $CF_PID)"
else
    echo "cloudflared FAILED:"
    tail -20 /tmp/cf.log 2>/dev/null
fi

echo "--- cloudflared log tail ---"
tail -15 /tmp/cf.log 2>/dev/null || echo "(no log)"
echo "=========== READY ==========="

while true; do
    if ! kill -0 "$XRAY_PID" 2>/dev/null; then
        echo "xray died, restarting"
        xray run -c /etc/xray/config.json >> /tmp/xray.log 2>&1 &
        XRAY_PID=$!
    fi
    if ! kill -0 "$CF_PID" 2>/dev/null; then
        echo "cloudflared died, restarting"
        if [ -n "$ARGO_AUTH" ]; then
            cloudflared tunnel --no-autoupdate --protocol quic run --token "$ARGO_AUTH" >> /tmp/cf.log 2>&1 &
        else
            cloudflared tunnel --no-autoupdate --url "http://127.0.0.1:${XRAY_PORT}" >> /tmp/cf.log 2>&1 &
        fi
        CF_PID=$!
    fi
    sleep 20
done

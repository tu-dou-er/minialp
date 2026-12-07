#!/bin/bash
set -Eeuo pipefail

: "${TUNNEL_TOKEN:?Set TUNNEL_TOKEN in Hostless environment variables}"
: "${DOMAIN:?Set DOMAIN, for example node.example.com}"
: "${UUID:?Set UUID to a valid UUID}"

PORT="${PORT:-8000}"
XRAY_PORT="${XRAY_PORT:-10000}"
WS_PATH="${WS_PATH:-/ws}"

# Validate inputs before creating runtime configuration.
python3 - "$DOMAIN" "$UUID" "$WS_PATH" "$PORT" "$XRAY_PORT" <<'PY'
import ipaddress, re, sys, uuid
domain, uid, path, port, xport = sys.argv[1:]
try:
    uuid.UUID(uid)
except Exception:
    raise SystemExit("ERROR: UUID is not valid")
if not re.fullmatch(r"[A-Za-z0-9.-]+", domain) or "." not in domain:
    raise SystemExit("ERROR: DOMAIN must be a hostname such as node.example.com")
if not re.fullmatch(r"/[A-Za-z0-9._~/-]*", path):
    raise SystemExit("ERROR: WS_PATH must start with / and contain no query/fragment/space")
for name, value in (("PORT", port), ("XRAY_PORT", xport)):
    if not value.isdigit() or not (1 <= int(value) <= 65535):
        raise SystemExit(f"ERROR: {name} must be a valid TCP port")
PY

mkdir -p /tmp/hostless-argo/nginx /tmp/hostless-argo/nginx-client-body \
         /tmp/hostless-argo/nginx-proxy /tmp/hostless-argo/nginx-fastcgi \
         /tmp/hostless-argo/nginx-uwsgi /tmp/hostless-argo/nginx-scgi
chmod 700 /tmp/hostless-argo

export DOMAIN UUID WS_PATH PORT XRAY_PORT

# Xray listens only on loopback; nginx routes the WebSocket path to it.
python3 - <<'PY'
import json, os
cfg = {
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "listen": "127.0.0.1",
    "port": int(os.environ["XRAY_PORT"]),
    "protocol": "vless",
    "settings": {
      "clients": [{"id": os.environ["UUID"], "email": "hostless-argo"}],
      "decryption": "none"
    },
    "streamSettings": {
      "network": "ws",
      "wsSettings": {"path": os.environ["WS_PATH"]}
    }
  }],
  "outbounds": [{"protocol": "freedom", "tag": "direct"}]
}
with open("/tmp/hostless-argo/xray.json", "w") as f:
    json.dump(cfg, f)
PY

# Nginx is the single public HTTP origin for the Tunnel.
cat > /tmp/hostless-argo/nginx.conf <<'NGINX'
worker_processes 1;
pid /tmp/hostless-argo/nginx.pid;
error_log stderr warn;

events { worker_connections 512; }

http {
    access_log /dev/stdout;
    client_body_temp_path /tmp/hostless-argo/nginx-client-body;
    proxy_temp_path       /tmp/hostless-argo/nginx-proxy;
    fastcgi_temp_path     /tmp/hostless-argo/nginx-fastcgi;
    uwsgi_temp_path       /tmp/hostless-argo/nginx-uwsgi;
    scgi_temp_path        /tmp/hostless-argo/nginx-scgi;

    server {
        listen 0.0.0.0:__PORT__;
        server_name _;

        location = __WS_PATH__ {
            proxy_pass http://127.0.0.1:__XRAY_PORT__;
            proxy_http_version 1.1;
            proxy_set_header Upgrade $http_upgrade;
            proxy_set_header Connection "upgrade";
            proxy_set_header Host $host;
            proxy_read_timeout 3600s;
        }

        location / {
            proxy_pass http://127.0.0.1:8001;
            proxy_http_version 1.1;
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        }
    }
}
NGINX
python3 - <<'PY'
from pathlib import Path
import os
p = Path("/tmp/hostless-argo/nginx.conf")
s = p.read_text()
s = s.replace("__PORT__", os.environ["PORT"])
s = s.replace("__XRAY_PORT__", os.environ["XRAY_PORT"])
s = s.replace("__WS_PATH__", os.environ["WS_PATH"])
p.write_text(s)
PY

# Start local blog + private subscription endpoint.
python3 /app/app.py &
APP_PID=$!

/usr/local/bin/xray run -config /tmp/hostless-argo/xray.json &
XRAY_PID=$!

nginx -c /tmp/hostless-argo/nginx.conf -g 'daemon off;' &
NGINX_PID=$!

cloudflared tunnel --no-autoupdate run --token "$TUNNEL_TOKEN" &
CF_PID=$!

cleanup() {
  kill "$CF_PID" "$NGINX_PID" "$XRAY_PID" "$APP_PID" 2>/dev/null || true
  wait || true
}
trap cleanup EXIT INT TERM

# If any essential process exits, terminate the container so the platform can restart it.
wait -n "$APP_PID" "$XRAY_PID" "$NGINX_PID" "$CF_PID"
status=$?
echo "An essential process exited (status=$status); stopping container."
exit "$status"

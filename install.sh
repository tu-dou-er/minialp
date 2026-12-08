#!/usr/bin/env bash
set -Eeuo pipefail

# Youku Alwaysdata Edition
APP_VERSION="2.0.0"
RAW_BASE="https://raw.githubusercontent.com/tu-dou-er/minialp/main"

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  echo "请使用网站所属的普通用户运行，不要使用 root 或 sudo。" >&2
  exit 1
fi

for cmd in bash python3 curl tar; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "缺少必要命令：$cmd" >&2; exit 1; }
done
PYTHON="$(command -v python3)"
ROOT="${HOME%/}"
WWW="$ROOT/www"
BIN="$ROOT/bin"
CONFIG="$ROOT/config"
DATA="$ROOT/data"
LOGS="$ROOT/logs"
RUN="$ROOT/run"
SCRIPTS="$ROOT/scripts"

# 每次运行先检查 GitHub 上是否有更新的安装脚本。
# 新脚本通过内部标记执行，避免重复检查。
if [[ "${YOUKU_INSTALL_INTERNAL:-0}" != "1" ]]; then
  CHECK_TMP="$(mktemp -d)"
  trap 'rm -rf "$CHECK_TMP"' EXIT
  if curl -fsSL --retry 2 "$RAW_BASE/install.sh" -o "$CHECK_TMP/latest-install.sh"; then
    REMOTE_VERSION="$(sed -n 's/^APP_VERSION="\([^"]*\)"/\1/p' "$CHECK_TMP/latest-install.sh" | head -n 1)"
    if [[ -n "$REMOTE_VERSION" && "$REMOTE_VERSION" != "$APP_VERSION" ]]; then
      echo "发现 GitHub 新版本：$REMOTE_VERSION，正在切换到新安装脚本……"
      YOUKU_INSTALL_INTERNAL=1 bash "$CHECK_TMP/latest-install.sh"
      exit $?
    fi
  else
    echo "提示：暂时无法检查 GitHub 更新，将继续使用当前安装脚本。"
  fi
  rm -rf "$CHECK_TMP"
  trap - EXIT
fi

mkdir -p "$WWW/templates" "$WWW/static" "$BIN" "$CONFIG" "$DATA" "$LOGS" "$RUN" "$SCRIPTS"
chmod 700 "$CONFIG" "$DATA" "$LOGS" "$RUN"

VERSION_FILE="$DATA/version"
if [[ -s "$VERSION_FILE" ]] && [[ "$(cat "$VERSION_FILE" 2>/dev/null || true)" == "$APP_VERSION" ]]; then
  echo "Youku Alwaysdata 已安装，当前版本 $APP_VERSION，无需重复安装。"
  echo "如需查看状态：bash ~/scripts/manager.sh status"
  exit 0
fi

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) CF_ARCH="amd64"; XRAY_ASSET="Xray-linux-64.zip" ;;
  aarch64|arm64) CF_ARCH="arm64"; XRAY_ASSET="Xray-linux-arm64-v8a.zip" ;;
  armv7l|armv7*) CF_ARCH="arm"; XRAY_ASSET="Xray-linux-arm32-v7a.zip" ;;
  *) echo "暂不支持的 CPU 架构：$ARCH" >&2; exit 1 ;;
esac

TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

echo "[1/5] 下载 cloudflared ($CF_ARCH)..."
curl -fL --retry 3 "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" -o "$TMP/cloudflared"
chmod 700 "$TMP/cloudflared"

echo "[2/5] 下载 Xray ($XRAY_ASSET)..."
curl -fL --retry 3 "https://github.com/XTLS/Xray-core/releases/latest/download/${XRAY_ASSET}" -o "$TMP/xray.zip"
"$PYTHON" - "$TMP/xray.zip" "$TMP/xray" <<'PY'
import sys, zipfile, os
src, dst = sys.argv[1:]
with zipfile.ZipFile(src) as z:
    names = [n for n in z.namelist() if n.rsplit("/", 1)[-1] == "xray"]
    if not names:
        raise SystemExit("Xray 压缩包中没有找到 xray 可执行文件")
    with z.open(names[0]) as r, open(dst, "wb") as w:
        while True:
            chunk = r.read(1024 * 1024)
            if not chunk:
                break
            w.write(chunk)
os.chmod(dst, 0o700)
PY

echo "[3/5] 安装程序文件（保留原有账号、Token、UUID 和配置）..."
install -m 700 "$TMP/cloudflared" "$BIN/cloudflared"
install -m 700 "$TMP/xray" "$BIN/xray"

cat > "$SCRIPTS/manager.sh" <<'MANAGER'
#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="${HOME%/}"
BIN="$ROOT/bin"; CONFIG="$ROOT/config"; DATA="$ROOT/data"; LOGS="$ROOT/logs"; RUN="$ROOT/run"
XRAY_PID="$RUN/xray.pid"; CF_PID="$RUN/cloudflared.pid"
SETTINGS="$DATA/settings.json"; TOKEN_FILE="$CONFIG/cloudflared.token"; XRAY_CONFIG="$CONFIG/xray.json"

read_pid() { [[ -s "$1" ]] && cat "$1" 2>/dev/null || true; }
pid_alive() { local p="${1:-}"; [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null; }
is_running() { local p; p="$(read_pid "$1")"; pid_alive "$p"; }

stop_one() {
  local pf="$1" p
  p="$(read_pid "$pf")"
  if pid_alive "$p"; then
    kill "$p" 2>/dev/null || true
    for _ in {1..30}; do
      pid_alive "$p" || break
      sleep 0.2
    done
    if pid_alive "$p"; then kill -9 "$p" 2>/dev/null || true; fi
  fi
  rm -f "$pf"
}

write_xray_config() {
  [[ -s "$SETTINGS" ]] || { echo "尚未完成配置"; return 1; }
  python3 - "$SETTINGS" "$XRAY_CONFIG" <<'PY'
import json, sys, os
src, dst = sys.argv[1:]
with open(src, encoding="utf-8") as f:
    s = json.load(f)
cfg = {
  "log": {"loglevel": "warning"},
  "inbounds": [{
    "listen": "127.0.0.1",
    "port": int(s["local_port"]),
    "protocol": "vless",
    "settings": {"clients": [{"id": s["uuid"]}], "decryption": "none"},
    "streamSettings": {"network": "ws", "wsSettings": {"path": s["ws_path"]}}
  }],
  "outbounds": [{"protocol": "freedom", "tag": "direct"}]
}
tmp = dst + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
os.chmod(tmp, 0o600)
os.replace(tmp, dst)
PY
  chmod 600 "$XRAY_CONFIG"
}

start_xray() {
  [[ -s "$SETTINGS" ]] || { echo "尚未完成配置"; return 1; }
  if is_running "$XRAY_PID"; then echo "Xray 已运行"; return 0; fi
  write_xray_config
  nohup "$BIN/xray" run -config "$XRAY_CONFIG" >>"$LOGS/xray.log" 2>&1 </dev/null &
  echo $! > "$XRAY_PID"
  sleep 1
  if ! is_running "$XRAY_PID"; then
    rm -f "$XRAY_PID"
    echo "Xray 启动失败，请查看 ~/logs/xray.log" >&2
    return 1
  fi
  echo "Xray 已启动"
}

start_cf() {
  [[ -s "$TOKEN_FILE" ]] || { echo "尚未填写 Cloudflare Tunnel Token"; return 1; }
  if is_running "$CF_PID"; then echo "cloudflared 已运行"; return 0; fi
  # 不使用 --no-autoupdate：当前 cloudflared 版本会因该参数位置触发解析错误。
  nohup "$BIN/cloudflared" tunnel run --token "$(cat "$TOKEN_FILE")" >>"$LOGS/cloudflared.log" 2>&1 </dev/null &
  echo $! > "$CF_PID"
  sleep 2
  if ! is_running "$CF_PID"; then
    rm -f "$CF_PID"
    echo "cloudflared 启动失败，请查看 ~/logs/cloudflared.log" >&2
    return 1
  fi
  echo "cloudflared 已启动；连接状态请查看日志或 Cloudflare 后台"
}

case "${1:-status}" in
  start)
    start_xray
    start_cf
    ;;
  stop)
    stop_one "$CF_PID"
    stop_one "$XRAY_PID"
    echo "已停止 Xray 和 cloudflared"
    ;;
  restart)
    stop_one "$CF_PID"
    stop_one "$XRAY_PID"
    start_xray
    start_cf
    ;;
  status)
    printf "Xray："; is_running "$XRAY_PID" && echo "运行中" || echo "未运行"
    printf "cloudflared："; is_running "$CF_PID" && echo "运行中" || echo "未运行"
    [[ -s "$SETTINGS" ]] && echo "参数配置：已完成" || echo "参数配置：未完成"
    [[ -s "$TOKEN_FILE" ]] && echo "Tunnel Token：已保存" || echo "Tunnel Token：未设置"
    ;;
  logs)
    n="${2:-60}"
    [[ "$n" =~ ^[0-9]+$ ]] || n=60
    echo "===== cloudflared ====="
    tail -n "$n" "$LOGS/cloudflared.log" 2>/dev/null || true
    echo "===== Xray ====="
    tail -n "$n" "$LOGS/xray.log" 2>/dev/null || true
    ;;
  *)
    echo "用法：manager.sh {start|stop|restart|status|logs}"
    exit 2
    ;;
esac
MANAGER
chmod 700 "$SCRIPTS/manager.sh"

cat > "$WWW/wsgi.py" <<'WSGI'
import os, sys
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)
from www.app import application
WSGI

cat > "$WWW/__init__.py" <<'PY'
# WSGI package
PY

cat > "$WWW/app.py" <<'APP'
import os, re, json, uuid, hmac, hashlib, base64, time, subprocess, html, secrets, urllib.parse, ipaddress
from http.cookies import SimpleCookie

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(ROOT, "data")
CONFIG = os.path.join(ROOT, "config")
LOGS = os.path.join(ROOT, "logs")
MANAGER = os.path.join(ROOT, "scripts", "manager.sh")
ADMIN_FILE = os.path.join(DATA, "admin.json")
SETTINGS_FILE = os.path.join(DATA, "settings.json")
TOKEN_FILE = os.path.join(CONFIG, "cloudflared.token")
SECRET_FILE = os.path.join(DATA, "cookie.secret")
os.makedirs(DATA, exist_ok=True)
os.makedirs(CONFIG, exist_ok=True)

if not os.path.exists(SECRET_FILE):
    fd = os.open(SECRET_FILE, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(secrets.token_hex(32))
SECRET = open(SECRET_FILE, encoding="utf-8").read().strip().encode()

def load(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return default

def settings():
    s = load(SETTINGS_FILE, {}) or {}
    # 兼容旧版：旧字段 domain 同时作为隧道域名和节点地址。
    if "tunnel_domain" not in s and s.get("domain"):
        s["tunnel_domain"] = s["domain"]
    if "node_address" not in s and s.get("domain"):
        s["node_address"] = s["domain"]
    s.setdefault("local_port", 12345)
    return s

def save_json(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)

def run_manager(*args, timeout=35):
    try:
        p = subprocess.run([MANAGER, *map(str, args)], cwd=ROOT,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, timeout=timeout)
        return p.stdout[-14000:]
    except Exception as e:
        return "执行失败：" + str(e)

def esc(v):
    return html.escape(str(v), quote=True)

def page(title, body):
    return """<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="light">
<title>"""+esc(title)+"""</title>
<style>
:root{--ink:#182230;--muted:#687586;--line:#e6eaf0;--paper:#f5f7fb;--blue:#315efb;--blue2:#244bd0;--green:#16845b;--red:#c0394b}
*{box-sizing:border-box}body{margin:0;background:var(--paper);color:var(--ink);font:15px/1.65 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
a{color:var(--blue);text-decoration:none}a:hover{text-decoration:underline}
.wrap{max-width:1040px;margin:0 auto;padding:34px 20px 60px}
.top{display:flex;justify-content:space-between;align-items:center;gap:16px;margin-bottom:42px}
.brand{font-weight:750;font-size:20px;letter-spacing:-.4px}.brand span{color:var(--blue)}
.nav{color:var(--muted);font-size:13px}
.hero{padding:52px 0 38px;max-width:760px}.eyebrow{font-size:12px;letter-spacing:2px;color:var(--blue);font-weight:700;text-transform:uppercase}
h1{font-size:clamp(34px,6vw,54px);line-height:1.12;letter-spacing:-1.8px;margin:14px 0 18px}
.lead{font-size:18px;color:var(--muted);max-width:680px}
.grid{display:grid;grid-template-columns:repeat(3,1fr);gap:16px;margin-top:24px}
.card{background:#fff;border:1px solid var(--line);border-radius:16px;padding:22px;box-shadow:0 6px 24px rgba(26,43,71,.035)}
.card h2,.card h3{margin:0 0 8px;font-size:17px}.muted{color:var(--muted)}
.article{margin-top:18px}.article p{margin:8px 0;color:var(--muted)}
.footer{margin-top:54px;padding-top:20px;border-top:1px solid var(--line);color:var(--muted);font-size:12px}
.panel-head{display:flex;justify-content:space-between;align-items:center;gap:15px;margin:20px 0 26px}
h1.panel-title{font-size:32px;margin:0;letter-spacing:-.8px}
.btn{display:inline-flex;align-items:center;justify-content:center;border:0;border-radius:10px;padding:10px 16px;background:var(--blue);color:white;font:inherit;font-weight:650;cursor:pointer}
.btn:hover{background:var(--blue2);text-decoration:none}.btn.secondary{background:#eef2ff;color:#284bd0}.btn.ghost{background:#f1f3f6;color:#394657}.btn.danger{background:#fff0f1;color:var(--red)}
.btnrow{display:flex;gap:9px;flex-wrap:wrap;margin-top:14px}
.statgrid{display:grid;grid-template-columns:repeat(3,1fr);gap:14px}
.stat{background:#fff;border:1px solid var(--line);border-radius:14px;padding:17px}.stat b{display:block;font-size:20px}.stat small{color:var(--muted)}
.tag{display:inline-block;border-radius:30px;padding:3px 9px;font-size:12px;background:#edf8f3;color:var(--green)}
.tag.off{background:#fff4e8;color:#a35b14}
label{display:block;font-size:13px;font-weight:650;margin:12px 0 5px}
input{width:100%;padding:12px 13px;border:1px solid #d8dee8;border-radius:10px;background:white;font:inherit;outline:none}
input:focus{border-color:var(--blue);box-shadow:0 0 0 3px #315efb18}
.hint{font-size:12px;color:var(--muted);margin-top:5px}
pre{white-space:pre-wrap;overflow-wrap:anywhere;background:#111827;color:#e5edf8;padding:16px;border-radius:12px;font:12px/1.6 ui-monospace,monospace;max-height:440px;overflow:auto}
.modal{display:none;position:fixed;inset:0;background:#10182888;z-index:5;padding:18px;overflow:auto}
.modal.show{display:flex;align-items:flex-start;justify-content:center}
.modalbox{background:#fff;border-radius:18px;padding:24px;width:min(100%,580px);margin:5vh auto;box-shadow:0 20px 80px #0003}
.modalhead{display:flex;justify-content:space-between;align-items:center;gap:10px}
.close{border:0;background:#f1f3f6;border-radius:9px;padding:7px 11px;cursor:pointer;font-size:18px}
.notice{background:#eef3ff;border:1px solid #dce5ff;border-radius:12px;padding:13px 15px;margin:14px 0;color:#30466f}
@media(max-width:720px){.grid,.statgrid{grid-template-columns:1fr}.wrap{padding:22px 16px 45px}.hero{padding:30px 0}.panel-head{align-items:flex-start;flex-direction:column}.btn{padding:10px 13px}}
</style></head><body><main class="wrap">"""+body+"""</main></body></html>"""

def parse_form(environ):
    try:
        n = min(int(environ.get("CONTENT_LENGTH") or 0), 30000)
    except Exception:
        n = 0
    raw = environ["wsgi.input"].read(n).decode("utf-8", "replace")
    return {k: v[-1] for k, v in urllib.parse.parse_qs(raw, keep_blank_values=True).items()}

def password_ok(pw):
    a = load(ADMIN_FILE, {})
    if not a:
        return False
    salt = bytes.fromhex(a["salt"])
    got = hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, 260000).hex()
    return hmac.compare_digest(got, a["hash"])

def make_cookie():
    payload = str(int(time.time() + 43200)).encode()
    sig = hmac.new(SECRET, payload, hashlib.sha256).digest()
    return base64.urlsafe_b64encode(payload + b"." + sig).decode().rstrip("=")

def valid_cookie(environ):
    c = SimpleCookie()
    try:
        c.load(environ.get("HTTP_COOKIE", ""))
        raw = c["youku_session"].value.encode()
        raw += b"=" * ((4 - len(raw) % 4) % 4)
        decoded = base64.urlsafe_b64decode(raw)
        payload, sig = decoded.split(b".", 1)
        return int(payload) > int(time.time()) and hmac.compare_digest(
            sig, hmac.new(SECRET, payload, hashlib.sha256).digest())
    except Exception:
        return False

def valid_host(value, allow_ip=True):
    value = value.strip().lower()
    if not value or len(value) > 253 or "://" in value or "/" in value or "@" in value:
        return False
    if allow_ip:
        try:
            ipaddress.ip_address(value)
            return True
        except ValueError:
            pass
    if ":" in value:
        return False
    return bool(re.fullmatch(r"(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)(?:\.(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?))+", value))

def response(start_response, body, status="200 OK", headers=None, content_type="text/html; charset=utf-8"):
    data = body.encode("utf-8")
    hs = [("Content-Type", content_type), ("Content-Length", str(len(data))),
          ("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff"),
          ("X-Frame-Options", "DENY"), ("Referrer-Policy", "no-referrer"),
          ("Content-Security-Policy", "default-src 'self' 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'")]
    if headers:
        hs.extend(headers)
    start_response(status, hs)
    return [data]

def blog():
    body = """<header class="top"><div class="brand">Youku<span>.</span></div><div class="nav">生活 · 技术 · 随笔</div></header>
<section class="hero"><div class="eyebrow">PERSONAL JOURNAL</div>
<h1>记录日常，分享发现。</h1>
<p class="lead">这里是一处安静的个人博客，记录生活中的小事、技术学习和一些值得收藏的想法。</p></section>
<section class="grid">
<article class="card"><div class="eyebrow">随笔 · 01</div><h2>把日子过得简单一点</h2><p class="muted">不必追赶所有事情，认真做好眼前的小事，也是一种不错的生活方式。</p></article>
<article class="card"><div class="eyebrow">技术 · 02</div><h2>关于持续学习</h2><p class="muted">把复杂的问题拆成小步骤，记录过程，下一次就能走得更稳一些。</p></article>
<article class="card"><div class="eyebrow">记录 · 03</div><h2>留一点时间给自己</h2><p class="muted">阅读、整理、散步，偶尔停下来，也能发现新的灵感。</p></article>
</section><footer class="footer">© Youku · Personal notes</footer>"""
    return body

def admin_page(environ, start_response):
    method = environ.get("REQUEST_METHOD", "GET")
    path = environ.get("PATH_INFO", "/")
    if not load(ADMIN_FILE):
        if method == "POST":
            f = parse_form(environ)
            pw = f.get("password", "")
            if len(pw) < 12:
                return response(start_response, page("初始化", '<div class="card"><h2>密码至少需要 12 位</h2><a href="/youku">返回</a></div>'), "400 Bad Request")
            salt = secrets.token_bytes(16)
            digest = hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, 260000).hex()
            save_json(ADMIN_FILE, {"salt": salt.hex(), "hash": digest})
            return response(start_response, page("初始化完成", '<div class="card"><h2>管理员密码已设置</h2><p>请返回管理入口登录。</p><a class="btn" href="/youku">前往登录</a></div>'))
        body = '<div class="card" style="max-width:480px;margin:8vh auto"><div class="eyebrow">SECURE SETUP</div><h1 class="panel-title">首次设置</h1><p class="muted">请设置管理员密码，至少 12 位。</p><form method="post"><label>管理员密码</label><input type="password" name="password" minlength="12" autocomplete="new-password" required><div class="btnrow"><button class="btn">保存密码</button></div></form></div>'
        return response(start_response, page("首次设置管理员", body))

    if not valid_cookie(environ):
        if method == "POST":
            f = parse_form(environ)
            if password_ok(f.get("password", "")):
                cookie = make_cookie()
                return response(start_response, page("登录成功", '<div class="card"><h2>登录成功</h2><a class="btn" href="/youku">进入管理面板</a></div>'),
                    headers=[("Set-Cookie", "youku_session="+cookie+"; Path=/youku; HttpOnly; Secure; SameSite=Strict; Max-Age=43200")])
            body = '<div class="card" style="max-width:440px;margin:8vh auto"><h1 class="panel-title">管理登录</h1><p class="muted">请输入管理员密码。</p><form method="post"><label>管理员密码</label><input type="password" name="password" autocomplete="current-password" required><div class="btnrow"><button class="btn">登录</button></div></form></div>'
            return response(start_response, page("管理登录", body), "401 Unauthorized")
        body = '<div class="card" style="max-width:440px;margin:8vh auto"><div class="eyebrow">PRIVATE AREA</div><h1 class="panel-title">管理登录</h1><p class="muted">此区域需要管理员身份验证。</p><form method="post"><label>管理员密码</label><input type="password" name="password" autocomplete="current-password" required><div class="btnrow"><button class="btn">登录</button></div></form></div>'
        return response(start_response, page("管理登录", body))

    if path == "/youku/logout":
        return response(start_response, page("已退出", '<div class="card"><h2>已安全退出</h2><a class="btn" href="/youku">重新登录</a></div>'),
            headers=[("Set-Cookie", "youku_session=; Path=/youku; Max-Age=0; HttpOnly; Secure; SameSite=Strict")])

    s = settings()
    notice = ""
    if method == "POST":
        f = parse_form(environ)
        action = f.get("action", "")
        if action == "save":
            try:
                tunnel_domain = f.get("tunnel_domain", "").strip().lower()
                node_address = f.get("node_address", "").strip().lower()
                token = f.get("token", "").strip()
                port = int(f.get("local_port", "12345").strip())
                if not valid_host(tunnel_domain, allow_ip=False):
                    raise ValueError("隧道域名格式不正确，请填写纯域名，不带 https://")
                if not valid_host(node_address, allow_ip=True):
                    raise ValueError("优选域名/IP 格式不正确，请填写纯域名或 IP，不带协议和端口")
                if not 1024 <= port <= 65535:
                    raise ValueError("本地服务端口必须在 1024 到 65535 之间")
                if not os.path.exists(TOKEN_FILE) and not token:
                    raise ValueError("首次配置必须填写 Cloudflare Tunnel Token")
                if token:
                    fd = os.open(TOKEN_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                    with os.fdopen(fd, "w") as tf:
                        tf.write(token)
                old = s
                node_uuid = old.get("uuid") or str(uuid.uuid4())
                ws_path = old.get("ws_path") or ("/ws-" + secrets.token_hex(5))
                new_settings = {
                    "tunnel_domain": tunnel_domain,
                    "node_address": node_address,
                    "local_port": port,
                    "uuid": node_uuid,
                    "ws_path": ws_path,
                    "domain": tunnel_domain
                }
                save_json(SETTINGS_FILE, new_settings)
                notice = run_manager("restart")
                notice += "\n配置已保存。请确认 Cloudflare Tunnel 的 Public Hostname 指向 http://127.0.0.1:"+str(port)
            except Exception as e:
                notice = "保存失败：" + str(e)
        elif action in ("start", "stop", "restart"):
            notice = run_manager(action)
        elif action == "logs":
            notice = run_manager("logs", "80")
        s = settings()

    configured = bool(s.get("tunnel_domain") and s.get("node_address") and os.path.exists(TOKEN_FILE))
    # 每次进入管理面板都检查当前配置和进程状态；不会擅自重启用户手动停止的服务。
    status_text = run_manager("status")

    xray_up = "Xray：运行中" in status_text
    cf_up = "cloudflared：运行中" in status_text
    cfg_tag = '<span class="tag">已配置</span>' if configured else '<span class="tag off">尚未配置</span>'
    xray_tag = '<span class="tag">运行中</span>' if xray_up else '<span class="tag off">未运行</span>'
    cf_tag = '<span class="tag">进程运行中</span>' if cf_up else '<span class="tag off">未运行</span>'

    if configured:
        details = '<div class="card"><div style="display:flex;justify-content:space-between;gap:12px;align-items:center"><h3>配置管理</h3>'+cfg_tag+'</div><p><b>隧道域名：</b>'+esc(s["tunnel_domain"])+'</p><p><b>优选地址：</b>'+esc(s["node_address"])+'</p><p><b>本地端口：</b>'+esc(s["local_port"])+'</p><p><b>Token：</b>已安全保存（不显示内容）</p><p><b>节点路径：</b>已自动生成并保存</p><div class="notice">请在 Cloudflare Zero Trust → Tunnel → Public Hostname 中，将 hostname 设为上面的隧道域名，Service 设为 <code>http://127.0.0.1:'+esc(s["local_port"])+'</code>。若更改域名或端口，必须同步修改 Cloudflare 后台。</div><button class="btn secondary" type="button" onclick="openConfig()">修改配置</button></div>'
    else:
        details = '<div class="card"><div style="display:flex;justify-content:space-between;gap:12px;align-items:center"><h3>配置管理</h3>'+cfg_tag+'</div><p class="muted">尚未完成隧道配置。点击下方按钮，一次填写全部参数。</p><button class="btn" type="button" onclick="openConfig()">开始配置</button></div>'

    modal = '<div class="modal '+('show' if not configured else '')+'" id="configModal"><div class="modalbox"><div class="modalhead"><div><div class="eyebrow">TUNNEL SETTINGS</div><h2 style="margin:5px 0">隧道配置</h2></div><button class="close" type="button" onclick="closeConfig()">×</button></div><p class="muted">一次填写域名、Token、端口和优选地址。WebSocket 路径由脚本自动生成，无需填写。</p><form method="post"><input type="hidden" name="action" value="save">'
    modal += '<label>Cloudflare 隧道域名</label><input name="tunnel_domain" value="'+esc(s.get("tunnel_domain",""))+'" placeholder="例如：cc.example.com" required>'
    modal += '<label>Cloudflare Tunnel Token</label><input type="password" name="token" placeholder="'+("留空表示保持现有 Token" if os.path.exists(TOKEN_FILE) else "粘贴 Tunnel Token")+'" '+('' if os.path.exists(TOKEN_FILE) else 'required')+' autocomplete="new-password"><div class="hint">Token 只保存到 VPS 私有目录，不会在网页中回显。</div>'
    modal += '<label>本地服务端口</label><input name="local_port" type="number" min="1024" max="65535" value="'+esc(s.get("local_port",12345))+'" required>'
    modal += '<label>优选域名或 IP（节点连接地址）</label><input name="node_address" value="'+esc(s.get("node_address",s.get("tunnel_domain","")))+'" placeholder="例如：优选域名或 IP" required><div class="hint">节点地址使用此项；TLS SNI/Host 仍使用上面的隧道域名。</div>'
    modal += '<div class="btnrow"><button class="btn">保存并应用配置</button><button class="btn ghost" type="button" onclick="closeConfig()">取消</button></div></form></div></div>'
    controls = '<div class="card"><h3>服务管理</h3><p class="muted">Xray 与 cloudflared 在 VPS 普通用户权限下运行。进程运行中不等于 Cloudflare 已完成连接，最终以 cloudflared 日志中的 Registered tunnel connection 为准。</p><div class="btnrow"><form method="post"><button class="btn" name="action" value="start">启动</button> <button class="btn ghost" name="action" value="restart">重启</button> <button class="btn danger" name="action" value="stop">停止</button> <button class="btn secondary" name="action" value="logs">查看日志</button></form></div></div>'
    notice_html = '<div class="card"><h3>操作结果</h3><pre>'+esc(notice or "暂无新操作。")+'</pre></div>' if notice else ""
    body = '<header class="top"><div class="brand">Youku<span>.</span> 管理中心</div><a class="nav" href="/youku/logout">退出登录</a></header>'
    body += '<div class="panel-head"><div><div class="eyebrow">CONTROL PANEL</div><h1 class="panel-title">运行概览</h1><div class="muted">隧道与节点服务管理</div></div></div>'
    body += '<section class="statgrid"><div class="stat"><small>配置状态</small><b>'+cfg_tag+'</b></div><div class="stat"><small>Xray 服务</small><b>'+xray_tag+'</b></div><div class="stat"><small>cloudflared</small><b>'+cf_tag+'</b></div></section>'
    body += '<section style="margin-top:16px">'+details+controls+notice_html+'</section>'
    body += modal
    body += """<script>
function openConfig(){document.getElementById('configModal').classList.add('show')}
function closeConfig(){document.getElementById('configModal').classList.remove('show')}
document.getElementById('configModal').addEventListener('click',function(e){if(e.target===this)closeConfig()})
</script>"""
    return response(start_response, page("Youku 管理中心", body))

def application(environ, start_response):
    path = environ.get("PATH_INFO", "/")
    if path == "/":
        return response(start_response, page("Youku · Blog", blog()))
    if path == "/health":
        return response(start_response, "OK", content_type="text/plain; charset=utf-8")
    if path == "/youku" or path.startswith("/youku/"):
        return admin_page(environ, start_response)
    s = settings()
    if s.get("uuid") and path.strip("/") == s["uuid"]:
        node = s.get("node_address") or s.get("tunnel_domain") or s.get("domain")
        tunnel = s.get("tunnel_domain") or s.get("domain") or node
        try:
            ipaddress.ip_address(node)
            uri_host = "[" + node + "]" if ":" in node else node
        except ValueError:
            uri_host = node
        link = ("vless://"+s["uuid"]+"@"+uri_host+":443?encryption=none&security=tls&sni="+
                urllib.parse.quote(tunnel, safe="")+"&type=ws&host="+
                urllib.parse.quote(tunnel, safe="")+"&path="+
                urllib.parse.quote(s["ws_path"], safe="")+
                "#Youku-Argo")
        return response(start_response, base64.b64encode(link.encode()).decode(),
            content_type="text/plain; charset=utf-8")
    return response(start_response, "Not Found", "404 Not Found", content_type="text/plain; charset=utf-8")
APP

echo "[4/5] 写入部署说明并检查语法..."
cat > "$ROOT/README-部署说明.txt" <<'TXT'
Youku Alwaysdata Edition 2.0.0

Alwaysdata Web 面板：
- Type: Python WSGI
- Application path: /home/你的用户名/www/wsgi.py
- Working directory: /home/你的用户名/
- 如果面板要求 WSGI module/object：www.wsgi:application

配置说明：
- /：普通博客首页，不展示管理入口、Token 或节点信息。
- /youku：管理员登录后的管理面板。
- 首次访问 /youku 设置至少 12 位管理员密码。
- 管理面板一次填写：Cloudflare 隧道域名、Tunnel Token、本地服务端口、优选域名/IP。
- WebSocket 路径自动随机生成并保存在 VPS，不需要手动填写。
- 节点订阅： https://网站域名/UUID（UUID 仅保存在 VPS 配置中）。

Cloudflare：
- Tunnel Public Hostname 的 hostname 填隧道域名。
- Service 选择 HTTP，URL 填 http://127.0.0.1:12345（或面板里配置的端口）。
- 这是 Cloudflare Tunnel 的源站目标，不是优选节点地址。
- 修改本地端口后，也要在 Cloudflare Zero Trust 的 Public Hostname 中同步修改 Service URL。

命令行管理（普通用户执行）：
  bash ~/scripts/manager.sh status
  bash ~/scripts/manager.sh start
  bash ~/scripts/manager.sh stop
  bash ~/scripts/manager.sh restart
  bash ~/scripts/manager.sh logs

升级：
- 将新版本 install.sh 上传到 GitHub 仓库 main 根目录。
- VPS 再次下载并运行 install.sh。
- 版本相同则跳过；版本不同时升级程序文件。
- data、config 中的管理员密码、Token、UUID、节点路径和现有设置会保留。
TXT
chmod 600 "$ROOT/README-部署说明.txt"

bash -n "$SCRIPTS/manager.sh"
"$PYTHON" -m py_compile "$WWW/app.py" "$WWW/wsgi.py"
rm -rf "$WWW/__pycache__"
echo "$APP_VERSION" > "$VERSION_FILE"
chmod 600 "$VERSION_FILE"

echo "[5/5] 安装完成。"
echo "项目目录：$ROOT"
echo "WSGI 入口：$WWW/wsgi.py"
echo "管理脚本：$SCRIPTS/manager.sh"
echo "版本：$APP_VERSION"
echo
echo "Alwaysdata Web 面板请设置："
echo "  Type: Python WSGI"
echo "  Application path: $WWW/wsgi.py"
echo "  Working directory: $ROOT/"
echo "  WSGI module/object（如需要）: www.wsgi:application"
echo
echo "原有 data/config 配置已保留。访问 /youku 登录后检查配置。"

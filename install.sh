#!/usr/bin/env bash
set -Eeuo pipefail

# Youku Alwaysdata in-place web panel update (2.0.1)
# Updates ONLY www/app.py; preserves all service binaries and user configuration.

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  echo "请使用网站所属的普通用户运行，不要使用 root 或 sudo。" >&2
  exit 1
fi

ROOT="${HOME%/}"
WWW="$ROOT/www"
DATA="$ROOT/data"
CONFIG="$ROOT/config"
SCRIPTS="$ROOT/scripts"
TARGET="$WWW/app.py"

for f in "$TARGET" "$WWW/wsgi.py" "$SCRIPTS/manager.sh" "$DATA/settings.json" "$CONFIG/cloudflared.token"; do
  if [[ ! -f "$f" ]]; then
    echo "缺少现有项目文件：$f" >&2
    echo "为避免误覆盖其他项目，本更新脚本已停止，没有修改任何文件。" >&2
    exit 1
  fi
done

PYTHON="$(command -v python3)"
TMP_DIR="$(mktemp -d "$ROOT/.youku-update.XXXXXX")"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

APP_TMP="$TMP_DIR/app.py"
cat > "$APP_TMP" <<'YOUKU_APP_20261209_201'
import os
import re
import json
import uuid
import hmac
import hashlib
import base64
import time
import subprocess
import html
import secrets
import urllib.parse
import ipaddress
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
    with os.fdopen(fd, "w", encoding="utf-8") as f:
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
        p = subprocess.run(
            [MANAGER, *map(str, args)],
            cwd=ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout
        )
        return p.returncode, p.stdout[-14000:]
    except Exception as e:
        return 1, type(e).__name__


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
.top{display:flex;justify-content:space-between;align-items:center;gap:16px;margin-bottom:35px}
.brand{font-weight:750;font-size:20px;letter-spacing:-.4px}.brand span{color:var(--blue)}
.nav{color:var(--muted);font-size:13px}
.hero{padding:52px 0 38px;max-width:760px}.eyebrow{font-size:12px;letter-spacing:2px;color:var(--blue);font-weight:700;text-transform:uppercase}
h1{font-size:clamp(34px,6vw,54px);line-height:1.12;letter-spacing:-1.8px;margin:14px 0 18px}
.lead{font-size:18px;color:var(--muted);max-width:680px}
.grid{display:grid;grid-template-columns:repeat(3,1fr);gap:16px;margin-top:24px}
.card{background:#fff;border:1px solid var(--line);border-radius:16px;padding:22px;box-shadow:0 6px 24px rgba(26,43,71,.035);margin-bottom:14px}
.card h2,.card h3{margin:0 0 8px;font-size:17px}.muted{color:var(--muted)}
.article{margin-top:18px}.article p{margin:8px 0;color:var(--muted)}
.footer{margin-top:54px;padding-top:20px;border-top:1px solid var(--line);color:var(--muted);font-size:12px}
.panel-head{display:flex;justify-content:space-between;align-items:center;gap:15px;margin:20px 0 26px}
h1.panel-title{font-size:32px;margin:0;letter-spacing:-.8px}
.btn{display:inline-flex;align-items:center;justify-content:center;border:0;border-radius:10px;padding:10px 16px;background:var(--blue);color:white;font:inherit;font-weight:650;cursor:pointer}
.btn:hover{background:var(--blue2);text-decoration:none}.btn.secondary{background:#eef2ff;color:#284bd0}.btn.ghost{background:#f1f3f6;color:#394657}.btn.danger{background:#fff0f1;color:var(--red)}
.btnrow{display:flex;gap:9px;flex-wrap:wrap;margin-top:14px}
.statgrid{display:grid;grid-template-columns:repeat(3,1fr);gap:14px}
.stat{background:#fff;border:1px solid var(--line);border-radius:14px;padding:17px;min-height:105px}
.stat small{display:block;color:var(--muted);margin-bottom:7px}.stat b{display:block;font-size:18px}
.tag{display:inline-block;border-radius:30px;padding:3px 11px;font-size:13px;background:#edf8f3;color:var(--green);font-weight:650}
.tag.off{background:#fff4e8;color:#a35b14}
label{display:block;font-size:13px;font-weight:650;margin:12px 0 5px}
input{width:100%;padding:12px 13px;border:1px solid #d8dee8;border-radius:10px;background:white;font:inherit;outline:none}
input:focus{border-color:var(--blue);box-shadow:0 0 0 3px #315efb18}
.hint{font-size:12px;color:var(--muted);margin-top:5px}
pre{white-space:pre-wrap;overflow-wrap:anywhere;background:#f7f9fc;color:#394657;padding:14px;border-radius:12px;font:13px/1.6 ui-monospace,monospace}
.modal{display:none;position:fixed;inset:0;background:#10182888;z-index:5;padding:18px;overflow:auto}
.modal.show{display:flex;align-items:center;justify-content:center}
.modalbox{background:#fff;border-radius:18px;padding:24px;width:min(100%,580px);margin:auto;box-shadow:0 20px 80px #0003}
.modalhead{display:flex;justify-content:space-between;align-items:center;gap:10px}
.close{border:0;background:#f1f3f6;border-radius:9px;padding:7px 11px;cursor:pointer;font-size:18px}
.notice{background:#eef3ff;border:1px solid #dce5ff;border-radius:12px;padding:13px 15px;margin:14px 0;color:#30466f}
.diag-list{display:grid;gap:10px}.diag-item{display:flex;justify-content:space-between;gap:12px;border-bottom:1px solid var(--line);padding:8px 0}.diag-item:last-child{border:0}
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
    try:
        salt = bytes.fromhex(a["salt"])
        got = hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, 260000).hex()
        return hmac.compare_digest(got, a["hash"])
    except Exception:
        return False


def edit_cookie_value():
    expires = str(int(time.time()) + 300).encode()
    sig = hmac.new(SECRET, b"config-edit:" + expires, hashlib.sha256).digest()
    return base64.urlsafe_b64encode(expires + b"." + sig).decode().rstrip("=")


def valid_edit_cookie(environ):
    c = SimpleCookie()
    try:
        c.load(environ.get("HTTP_COOKIE", ""))
        raw = c["youku_edit"].value.encode()
        raw += b"=" * ((4 - len(raw) % 4) % 4)
        decoded = base64.urlsafe_b64decode(raw)
        expires, sig = decoded.split(b".", 1)
        expected = hmac.new(SECRET, b"config-edit:" + expires, hashlib.sha256).digest()
        return int(expires) > int(time.time()) and hmac.compare_digest(sig, expected)
    except Exception:
        return False


def origin_allowed(environ):
    """只接受来自当前站点的管理表单提交，降低跨站伪造请求风险。"""
    host = (environ.get("HTTP_HOST") or "").lower().split("@")[-1]
    origin = environ.get("HTTP_ORIGIN", "")
    referer = environ.get("HTTP_REFERER", "")
    source = origin or referer
    if not host or not source:
        return False
    try:
        parsed = urllib.parse.urlsplit(source)
        source_host = (parsed.netloc or "").lower()
        return parsed.scheme == "https" and source_host == host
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
    label = r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)"
    return bool(re.fullmatch(r"(?=.{1,253}$)" + label + r"(?:\." + label + r")+", value))


def response(start_response, body, status="200 OK", headers=None, content_type="text/html; charset=utf-8"):
    data = body.encode("utf-8")
    hs = [
        ("Content-Type", content_type),
        ("Content-Length", str(len(data))),
        ("Cache-Control", "no-store"),
        ("X-Content-Type-Options", "nosniff"),
        ("X-Frame-Options", "DENY"),
        ("Referrer-Policy", "no-referrer"),
        ("Content-Security-Policy", "default-src 'self' 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'")
    ]
    if headers:
        hs.extend(headers)
    start_response(status, hs)
    return [data]


def blog():
    return """<header class="top"><div class="brand">Youku<span>.</span></div><div class="nav">生活 · 技术 · 随笔</div></header>
<section class="hero"><div class="eyebrow">PERSONAL JOURNAL</div>
<h1>记录日常，分享发现。</h1>
<p class="lead">这里是一处安静的个人博客，记录生活中的小事、技术学习和一些值得收藏的想法。</p></section>
<section class="grid">
<article class="card"><div class="eyebrow">随笔 · 01</div><h2>把日子过得简单一点</h2><p class="muted">不必追赶所有事情，认真做好眼前的小事，也是一种不错的生活方式。</p></article>
<article class="card"><div class="eyebrow">技术 · 02</div><h2>关于持续学习</h2><p class="muted">把复杂的问题拆成小步骤，记录过程，下一次就能走得更稳一些。</p></article>
<article class="card"><div class="eyebrow">记录 · 03</div><h2>留一点时间给自己</h2><p class="muted">阅读、整理、散步，偶尔停下来，也能发现新的灵感。</p></article>
</section><footer class="footer">© Youku · Personal notes</footer>"""


def diagnostic(s):
    """按需执行一次短检查；不启动任何常驻监控程序。"""
    rc, status = run_manager("status", timeout=15)
    xray_up = "Xray：运行中" in status
    cf_up = "cloudflared：运行中" in status

    port = int(s.get("local_port", 12345))
    listening = False
    try:
        p = subprocess.run(
            ["ss", "-lnt"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            text=True, timeout=5
        )
        for line in p.stdout.splitlines():
            fields = line.split()
            if len(fields) >= 4 and fields[0] == "LISTEN":
                local = fields[3]
                if local.endswith(":" + str(port)):
                    listening = True
                    break
    except Exception:
        pass

    registered = 0
    log_time = "暂无成功连接记录"
    log_path = os.path.join(LOGS, "cloudflared.log")
    try:
        with open(log_path, "r", encoding="utf-8", errors="replace") as f:
            lines = f.readlines()[-1500:]
        matches = [line for line in lines if "Registered tunnel connection" in line]
        registered = len(matches)
        if matches:
            # 只抽取时间字段，绝不把原始日志输出到网页。
            m = re.search(r"\btime=([0-9T:.+\-Z]+)", matches[-1])
            log_time = m.group(1) if m else "存在成功连接记录"
    except Exception:
        pass

    return [
        ("Xray 进程", "运行中" if xray_up else "未运行", xray_up),
        ("cloudflared 进程", "运行中" if cf_up else "未运行", cf_up),
        ("本地监听端口", "监听正常" if listening else "未检测到监听", listening),
        ("Cloudflare 隧道注册记录", f"有记录（最近：{log_time}）" if registered else "未找到成功注册记录", registered > 0),
    ]


def admin_setup_page(environ, start_response):
    body = """<div class="card" style="max-width:480px;margin:8vh auto">
<div class="eyebrow">SECURE SETUP</div><h1 class="panel-title">首次设置</h1>
<p class="muted">请设置管理员密码，至少 12 位。此密码仅用于修改配置。</p>
<form method="post"><input type="hidden" name="action" value="setup">
<label>管理员密码</label><input type="password" name="password" minlength="12" autocomplete="new-password" required>
<div class="btnrow"><button class="btn">保存密码</button></div></form></div>"""
    if environ.get("REQUEST_METHOD") == "POST":
        if not origin_allowed(environ):
            return response(start_response, page("请求被拒绝", '<div class="card">请求来源校验失败，请刷新页面后重试。</div>'), "403 Forbidden")
        f = parse_form(environ)
        pw = f.get("password", "")
        if len(pw) < 12:
            return response(start_response, page("首次设置", '<div class="card">密码至少需要 12 位，请返回重试。</div>'), "400 Bad Request")
        salt = secrets.token_bytes(16)
        digest = hashlib.pbkdf2_hmac("sha256", pw.encode(), salt, 260000).hex()
        save_json(ADMIN_FILE, {"salt": salt.hex(), "hash": digest})
        return response(start_response, page("设置完成", '<div class="card"><h2>管理员密码已设置</h2><p>现在可以进入管理面板。</p><a class="btn" href="/youku">进入管理面板</a></div>'))
    return response(start_response, page("首次设置管理员", body))


def admin_page(environ, start_response):
    method = environ.get("REQUEST_METHOD", "GET")
    path = environ.get("PATH_INFO", "/")
    if not load(ADMIN_FILE):
        return admin_setup_page(environ, start_response)

    s = settings()
    notice = ""
    edit_authorized = valid_edit_cookie(environ)
    action = ""

    if method == "POST":
        if not origin_allowed(environ):
            return response(start_response, page("请求被拒绝", '<div class="card">请求来源校验失败，请从管理面板重新操作。</div>'), "403 Forbidden")
        f = parse_form(environ)
        action = f.get("action", "")

        if action == "authorize_config":
            if password_ok(f.get("password", "")):
                edit_authorized = True
                notice = "身份验证通过。"
                headers = [("Set-Cookie", "youku_edit=" + edit_cookie_value() + "; Path=/youku; HttpOnly; Secure; SameSite=Strict; Max-Age=300")]
            else:
                notice = "管理员密码不正确，请重试。"
                headers = []
        else:
            headers = []

        if action in ("start", "stop", "restart"):
            rc, _ = run_manager(action)
            notice = {"start": "启动命令已执行，请查看下方状态。", "stop": "停止命令已执行，请查看下方状态。", "restart": "重启命令已执行，请查看下方状态。"}[action]
            if rc != 0:
                notice += " 如状态未变化，请检查服务器端服务日志。"

        elif action == "diagnose" or action == "logs":
            # “查看日志”入口改为安全诊断摘要，不直接展示原始日志。
            results = diagnostic(s)
            notice = "本次按需诊断已完成。"
            diag_rows = ""
            for label, value, ok in results:
                tag = '<span class="tag">正常</span>' if ok else '<span class="tag off">需检查</span>'
                diag_rows += '<div class="diag-item"><span>'+esc(label)+'</span><span>'+tag+' '+esc(value)+'</span></div>'
            notice += "\n" + diag_rows

        elif action == "save":
            if not valid_edit_cookie(environ):
                return response(start_response, page("需要验证", '<div class="card">配置编辑授权已过期，请重新验证管理员密码。</div><a class="btn" href="/youku">返回面板</a>'), "403 Forbidden")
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
                    with os.fdopen(fd, "w", encoding="utf-8") as tf:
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
                rc, _ = run_manager("restart")
                notice = "配置已保存，服务重启命令已执行。请确认 Cloudflare Public Hostname 的 Service 指向 http://127.0.0.1:" + str(port) + "。"
                if rc != 0:
                    notice += " 服务启动可能未成功，请查看状态或运行诊断。"
                headers = [("Set-Cookie", "youku_edit=; Path=/youku; HttpOnly; Secure; SameSite=Strict; Max-Age=0")]
                s = settings()
                edit_authorized = False
            except Exception as e:
                notice = "保存失败：" + str(e)
                headers = []
        else:
            headers = locals().get("headers", [])

    rc, status_text = run_manager("status", timeout=15)
    xray_up = "Xray：运行中" in status_text
    cf_up = "cloudflared：运行中" in status_text
    configured = bool(s.get("tunnel_domain") and s.get("node_address") and os.path.exists(TOKEN_FILE))
    cfg_tag = '<span class="tag">已配置</span>' if configured else '<span class="tag off">尚未配置</span>'
    xray_tag = '<span class="tag">运行中</span>' if xray_up else '<span class="tag off">已停止</span>'
    cf_tag = '<span class="tag">运行中</span>' if cf_up else '<span class="tag off">已停止</span>'

    # 默认页面不包含任何域名、节点地址、端口、UUID、WS 路径或 Token。
    config_card = '<div class="stat"><small>配置状态</small><div style="display:flex;align-items:center;justify-content:space-between;gap:10px">'+cfg_tag
    if configured:
        config_card += '<button class="btn secondary" type="button" onclick="openPassword()">修改配置</button>'
    else:
        config_card += '<button class="btn" type="button" onclick="openPassword()">开始配置</button>'
    config_card += '</div></div>'

    controls = """<div class="card" style="margin-top:16px">
<h3>服务管理</h3><p class="muted">服务由 VPS 普通用户权限运行。进程运行中不代表隧道已连接，可使用本地诊断检查链路状态。</p>
<div class="btnrow">
<form method="post" style="display:flex;gap:9px;flex-wrap:wrap">
<button class="btn" name="action" value="start">启动</button>
<button class="btn ghost" name="action" value="restart">重启</button>
<button class="btn danger" name="action" value="stop">停止</button>
<button class="btn secondary" name="action" value="diagnose">本地诊断</button>
</form></div></div>"""

    notice_html = ""
    if notice:
        # 诊断结果中允许的标签由程序生成；其他消息全部转义。
        if action in ("diagnose", "logs"):
            notice_html = '<div class="card"><h3>诊断结果</h3><div class="diag-list">'+notice.split("\n", 1)[1]+'</div></div>'
        else:
            notice_html = '<div class="notice">'+esc(notice)+'</div>'

    password_error = notice if action == "authorize_config" and not edit_authorized else ""
    password_modal = '<div class="modal '+('show' if action == "authorize_config" and not edit_authorized else '')+'" id="passwordModal"><div class="modalbox"><div class="modalhead"><h2 style="margin:0">验证管理员密码</h2><button class="close" type="button" onclick="closePassword()">×</button></div><p class="muted">验证通过后才能查看和修改配置。</p>'
    if password_error:
        password_modal += '<div class="notice">'+esc(password_error)+'</div>'
    password_modal += '<form method="post"><input type="hidden" name="action" value="authorize_config"><label>管理员密码</label><input type="password" name="password" autocomplete="current-password" required autofocus><div class="btnrow"><button class="btn">验证并继续</button><button class="btn ghost" type="button" onclick="closePassword()">取消</button></div></form></div></div>'

    config_modal = ""
    if edit_authorized:
        config_modal = '<div class="modal show" id="configModal"><div class="modalbox"><div class="modalhead"><div><div class="eyebrow">TUNNEL SETTINGS</div><h2 style="margin:5px 0">修改配置</h2></div><button class="close" type="button" onclick="closeConfig()">×</button></div>'
        config_modal += '<p class="muted">配置内容仅在密码验证后显示。Token 不会回显，留空表示保持现有 Token。</p><form method="post"><input type="hidden" name="action" value="save">'
        config_modal += '<label>Cloudflare 隧道域名</label><input name="tunnel_domain" value="'+esc(s.get("tunnel_domain",""))+'" placeholder="例如：cc.example.com" required>'
        config_modal += '<label>Cloudflare Tunnel Token</label><input type="password" name="token" placeholder="留空表示保持现有 Token" autocomplete="new-password"><div class="hint">Token 只保存在 VPS 私有目录，不会在网页中回显。</div>'
        config_modal += '<label>本地服务端口</label><input name="local_port" type="number" min="1024" max="65535" value="'+esc(s.get("local_port",12345))+'" required>'
        config_modal += '<label>优选域名或 IP（节点连接地址）</label><input name="node_address" value="'+esc(s.get("node_address",s.get("tunnel_domain","")))+'" required><div class="hint">节点地址使用此项；TLS SNI/Host 仍使用隧道域名。</div>'
        config_modal += '<div class="btnrow"><button class="btn">保存并应用配置</button><button class="btn ghost" type="button" onclick="closeConfig()">取消</button></div></form></div></div>'

    body = '<header class="top"><div class="brand">Youku<span>.</span> 管理中心</div><div class="nav">服务控制</div></header>'
    body += '<div class="panel-head"><div><div class="eyebrow">CONTROL PANEL</div><h1 class="panel-title">运行概览</h1><div class="muted">隧道与节点服务管理</div></div></div>'
    body += '<section class="statgrid">'+config_card+'<div class="stat"><small>Xray 服务</small><b>'+xray_tag+'</b></div><div class="stat"><small>cloudflared</small><b>'+cf_tag+'</b></div></section>'
    body += controls + notice_html + password_modal + config_modal
    body += """<script>
function openPassword(){document.getElementById('passwordModal').classList.add('show')}
function closePassword(){document.getElementById('passwordModal').classList.remove('show')}
function closeConfig(){var m=document.getElementById('configModal');if(m)m.classList.remove('show')}
document.querySelectorAll('.modal').forEach(function(m){m.addEventListener('click',function(e){if(e.target===this){this.classList.remove('show')}})})
</script>"""
    extra_headers = locals().get("headers", [])
    return response(start_response, page("Youku 管理中心", body), headers=extra_headers)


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
        link = (
            "vless://" + s["uuid"] + "@" + uri_host +
            ":443?encryption=none&security=tls&sni=" +
            urllib.parse.quote(tunnel, safe="") +
            "&type=ws&host=" + urllib.parse.quote(tunnel, safe="") +
            "&path=" + urllib.parse.quote(s["ws_path"], safe="") +
            "#Youku-Argo"
        )
        return response(
            start_response,
            base64.b64encode(link.encode()).decode(),
            content_type="text/plain; charset=utf-8"
        )
    return response(start_response, "Not Found", "404 Not Found", content_type="text/plain; charset=utf-8")

YOUKU_APP_20261209_201

YOUKU_APP_20261209_201

"$PYTHON" - "$APP_TMP" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
compile(p.read_text(encoding="utf-8"), str(p), "exec")
print("新网页程序语法检查通过。")
PY

STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP="$WWW/app.py.backup-$STAMP"
cp -p "$TARGET" "$BACKUP"

INSTALL_TMP="$WWW/.app.py.new.$$"
cp "$APP_TMP" "$INSTALL_TMP"
chmod 600 "$INSTALL_TMP"
mv -f "$INSTALL_TMP" "$TARGET"

"$PYTHON" - "$TARGET" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
compile(p.read_text(encoding="utf-8"), str(p), "exec")
print("安装后的网页程序检查通过。")
PY

echo
echo "Youku 管理面板网页已更新到 2.0.1。"
echo "备份文件：$BACKUP"
echo "没有修改配置、Token、管理员密码、UUID、WS 路径或后台服务进程。"
echo "如网页仍显示旧页面，请在 Alwaysdata 网站管理页重启/重新加载 WSGI 网站。"

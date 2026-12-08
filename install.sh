#!/usr/bin/env bash
set -Eeuo pipefail

# Youku Argo: unprivileged installer for a Python WSGI site + cloudflared + Xray.
# Run as the hosting account user (never with sudo).

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
  echo "请不要用 root 或 sudo 运行。请切换到网站所属的普通用户再执行。" >&2
  exit 1
fi

ROOT="${HOME%/}"
WWW="$ROOT/www"
BIN="$ROOT/bin"
CONFIG="$ROOT/config"
DATA="$ROOT/data"
LOGS="$ROOT/logs"
RUN="$ROOT/run"
SCRIPTS="$ROOT/scripts"

for c in python3 curl tar; do
  command -v "$c" >/dev/null 2>&1 || { echo "缺少命令：$c。请先确认主机提供该命令。" >&2; exit 1; }
done

PYTHON="$(command -v python3)"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) CF_ARCH="amd64"; XRAY_ASSET="Xray-linux-64.zip" ;;
  aarch64|arm64) CF_ARCH="arm64"; XRAY_ASSET="Xray-linux-arm64-v8a.zip" ;;
  armv7l|armv7*) CF_ARCH="arm"; XRAY_ASSET="Xray-linux-arm32-v7a.zip" ;;
  *) echo "暂不支持的 CPU 架构：$ARCH" >&2; exit 1 ;;
esac

mkdir -p "$WWW/templates" "$WWW/static" "$BIN" "$CONFIG" "$DATA" "$LOGS" "$RUN" "$SCRIPTS"
chmod 700 "$CONFIG" "$DATA" "$LOGS" "$RUN"

TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

echo "[1/6] 下载 cloudflared ($CF_ARCH)..."
curl -fL --retry 3 "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" -o "$BIN/cloudflared"
chmod 700 "$BIN/cloudflared"

echo "[2/6] 下载 Xray ($XRAY_ASSET)..."
curl -fL --retry 3 "https://github.com/XTLS/Xray-core/releases/latest/download/${XRAY_ASSET}" -o "$TMP/xray.zip"
"$PYTHON" - "$TMP/xray.zip" "$BIN/xray" <<'PY'
import sys, zipfile, os
src, dst = sys.argv[1:]
with zipfile.ZipFile(src) as z:
    names = [n for n in z.namelist() if n.rsplit('/', 1)[-1] == 'xray']
    if not names:
        raise SystemExit('Xray 压缩包中没有找到 xray 可执行文件')
    with z.open(names[0]) as r, open(dst, 'wb') as w:
        w.write(r.read())
os.chmod(dst, 0o700)
PY

cat > "$SCRIPTS/manager.sh" <<'MANAGER'
#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="${HOME%/}"
PYTHON="$(command -v python3)"
BIN="$ROOT/bin"; CONFIG="$ROOT/config"; DATA="$ROOT/data"; LOGS="$ROOT/logs"; RUN="$ROOT/run"
XRAY_PID="$RUN/xray.pid"; CF_PID="$RUN/cloudflared.pid"
SETTINGS="$DATA/settings.json"; TOKEN_FILE="$CONFIG/cloudflared.token"; XRAY_CONFIG="$CONFIG/xray.json"

read_pid() { [[ -s "$1" ]] && cat "$1" || true; }
is_running() { local p="$(read_pid "$1")"; [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; }
stop_one() {
  local pf="$1" p="$(read_pid "$1")"
  if [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; then
    kill "$p" 2>/dev/null || true
    for _ in {1..20}; do kill -0 "$p" 2>/dev/null || break; sleep 0.25; done
    kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null || true
  fi
  rm -f "$pf"
}
write_xray_config() {
  "$PYTHON" - "$SETTINGS" "$XRAY_CONFIG" <<'PY'
import json,sys
src,dst=sys.argv[1:]
s=json.load(open(src,encoding='utf-8'))
cfg={"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":int(s.get("local_port",10000)),"protocol":"vless","settings":{"clients":[{"id":s["uuid"]}],"decryption":"none"},"streamSettings":{"network":"ws","wsSettings":{"path":s["ws_path"]}}}],"outbounds":[{"protocol":"freedom","tag":"direct"}]}
with open(dst,'w',encoding='utf-8') as f: json.dump(cfg,f,ensure_ascii=False,indent=2)
PY
  chmod 600 "$XRAY_CONFIG"
}
start_xray() {
  [[ -s "$SETTINGS" ]] || { echo "尚未完成配置" >&2; return 1; }
  is_running "$XRAY_PID" && { echo "Xray 已运行"; return 0; }
  write_xray_config
  nohup "$BIN/xray" run -config "$XRAY_CONFIG" >>"$LOGS/xray.log" 2>&1 </dev/null &
  echo $! > "$XRAY_PID"; sleep 1
  is_running "$XRAY_PID" || { rm -f "$XRAY_PID"; echo "Xray 启动失败，请查看 logs/xray.log" >&2; return 1; }
  echo "Xray 已启动"
}
start_cf() {
  [[ -s "$TOKEN_FILE" ]] || { echo "尚未填写 Cloudflare Tunnel Token" >&2; return 1; }
  is_running "$CF_PID" && { echo "cloudflared 已运行"; return 0; }
  nohup "$BIN/cloudflared" tunnel run --no-autoupdate --token "$(cat "$TOKEN_FILE")" >>"$LOGS/cloudflared.log" 2>&1 </dev/null &
  echo $! > "$CF_PID"; sleep 2
  is_running "$CF_PID" || { rm -f "$CF_PID"; echo "cloudflared 启动失败，请查看 logs/cloudflared.log" >&2; return 1; }
  echo "cloudflared 已启动（连接状态请看日志/Cloudflare 后台）"
}
case "${1:-status}" in
  configure)
    "$PYTHON" - "$DATA/settings.json" "$CONFIG/cloudflared.token" "$2" "$3" "$4" "$5" <<'PY'
import json,sys,os,re
settings,token_file,domain,uid,path,port=sys.argv[1:]
if not re.fullmatch(r'[0-9a-fA-F-]{36}',uid): raise SystemExit('UUID 格式不正确')
if not path.startswith('/') or any(x in path for x in [' ','?','#']): raise SystemExit('WS 路径必须以 / 开头，且不能包含空格、?、#')
if not domain or '/' in domain: raise SystemExit('节点域名格式不正确')
s={'domain':domain.lower(),'uuid':uid,'ws_path':path,'local_port':int(port)}
with open(settings,'w') as f: json.dump(s,f,indent=2)
os.chmod(settings,0o600)
PY
    ;;
  set-token)
    umask 077; printf '%s' "$2" > "$TOKEN_FILE"; chmod 600 "$TOKEN_FILE" ;;
  start) start_xray; start_cf ;;
  stop) stop_one "$CF_PID"; stop_one "$XRAY_PID"; echo "已停止项目进程" ;;
  restart) stop_one "$CF_PID"; stop_one "$XRAY_PID"; start_xray; start_cf ;;
  status)
    printf 'Xray: '; is_running "$XRAY_PID" && echo RUNNING || echo STOPPED
    printf 'cloudflared: '; is_running "$CF_PID" && echo RUNNING || echo STOPPED
    [[ -s "$SETTINGS" ]] && echo '配置: 已完成' || echo '配置: 未完成'
    [[ -s "$TOKEN_FILE" ]] && echo 'Tunnel Token: 已保存' || echo 'Tunnel Token: 未设置'
    ;;
  logs) tail -n "${2:-80}" "$LOGS/xray.log" "$LOGS/cloudflared.log" 2>/dev/null || true ;;
  *) echo "用法: manager.sh {configure|set-token|start|stop|restart|status|logs}"; exit 2 ;;
esac
MANAGER
chmod 700 "$SCRIPTS/manager.sh"

cat > "$WWW/wsgi.py" <<'WSGI'
import os, sys
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path: sys.path.insert(0, ROOT)
from www.app import application
WSGI

cat > "$WWW/app.py" <<'APP'
import os, json, uuid, hmac, hashlib, base64, time, subprocess, html, secrets, urllib.parse
from http.cookies import SimpleCookie

ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA=os.path.join(ROOT,'data'); CONFIG=os.path.join(ROOT,'config'); LOGS=os.path.join(ROOT,'logs')
MANAGER=os.path.join(ROOT,'scripts','manager.sh')
ADMIN_FILE=os.path.join(DATA,'admin.json'); SETTINGS=os.path.join(DATA,'settings.json'); TOKEN_FILE=os.path.join(CONFIG,'cloudflared.token')
SECRET_FILE=os.path.join(DATA,'cookie.secret')
os.makedirs(DATA,exist_ok=True)
if not os.path.exists(SECRET_FILE):
    with open(SECRET_FILE,'w') as f: f.write(secrets.token_hex(32))
    os.chmod(SECRET_FILE,0o600)
SECRET=open(SECRET_FILE).read().strip().encode()

def load(path,default=None):
    try:
        with open(path,encoding='utf-8') as f: return json.load(f)
    except Exception: return default

def run_manager(*args):
    try:
        p=subprocess.run([MANAGER,*map(str,args)],cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=20)
        return p.stdout[-12000:]
    except Exception as e: return '执行失败：'+str(e)

def response(start_response, body, status='200 OK', headers=None):
    data=body.encode('utf-8')
    hs=[('Content-Type','text/html; charset=utf-8'),('Content-Length',str(len(data))),('Cache-Control','no-store')]
    if headers: hs.extend(headers)
    start_response(status,hs); return [data]

def page(title,body):
    return '<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>'+html.escape(title)+'</title><style>body{font:16px system-ui;max-width:850px;margin:35px auto;padding:0 16px;color:#222}input{box-sizing:border-box;width:100%;padding:11px;margin:6px 0 14px;border:1px solid #bbb;border-radius:7px}button{padding:10px 18px;border:0;border-radius:7px;background:#2459a6;color:white;cursor:pointer}a{color:#2459a6}.card{border:1px solid #ddd;border-radius:10px;padding:18px;margin:14px 0}small,.muted{color:#666}pre{white-space:pre-wrap;overflow-wrap:anywhere;background:#f4f4f4;padding:12px;border-radius:8px}</style><body><h2>'+html.escape(title)+'</h2>'+body+'</body></html>'

def parse_form(environ):
    try: n=int(environ.get('CONTENT_LENGTH') or 0)
    except: n=0
    raw=environ['wsgi.input'].read(min(n,20000)).decode('utf-8','replace')
    return {k:v[-1] for k,v in urllib.parse.parse_qs(raw,keep_blank_values=True).items()}

def password_ok(pw):
    a=load(ADMIN_FILE,{})
    if not a: return False
    salt=bytes.fromhex(a['salt']); got=hashlib.pbkdf2_hmac('sha256',pw.encode(),salt,240000).hex()
    return hmac.compare_digest(got,a['hash'])

def make_cookie():
    payload=str(int(time.time()+43200)).encode(); sig=hmac.new(SECRET,payload,hashlib.sha256).digest()
    return base64.urlsafe_b64encode(payload+b'.'+sig).decode().rstrip('=')

def valid_cookie(environ):
    c=SimpleCookie(); c.load(environ.get('HTTP_COOKIE',''))
    try:
        raw=c['youku_session'].value.encode(); raw+=b'='*((4-len(raw)%4)%4); decoded=base64.urlsafe_b64decode(raw); payload,sig=decoded.split(b'.',1)
        return int(payload)>int(time.time()) and hmac.compare_digest(sig,hmac.new(SECRET,payload,hashlib.sha256).digest())
    except: return False

def application(environ,start_response):
    path=environ.get('PATH_INFO','/'); method=environ.get('REQUEST_METHOD','GET')
    if path=='/':
        return response(start_response,page('Youku · 健康检查','<div class="card"><h3>网站运行正常</h3><p>Web 服务已响应。</p><p class="muted">管理入口：<a href="/youku">/youku</a></p></div>'))
    if path=='/health': return response(start_response,'OK','200 OK',[('Content-Type','text/plain; charset=utf-8')])
    if path.startswith('/youku'):
        if not load(ADMIN_FILE):
            if method=='POST':
                f=parse_form(environ); pw=f.get('password','')
                if len(pw)<12: return response(start_response,page('初始化','<p>密码至少 12 位。</p><a href="/youku">返回</a>'),'400 Bad Request')
                salt=secrets.token_bytes(16); digest=hashlib.pbkdf2_hmac('sha256',pw.encode(),salt,240000).hex()
                with open(ADMIN_FILE,'w') as x: json.dump({'salt':salt.hex(),'hash':digest},x)
                os.chmod(ADMIN_FILE,0o600)
                return response(start_response,page('初始化完成','<p>管理员密码已设置，请登录。</p><a href="/youku">继续</a>'))
            return response(start_response,page('首次设置管理员密码','<form method="post"><label>设置管理员密码（至少 12 位）</label><input type="password" name="password" required minlength="12"><button>保存密码</button></form>'))
        if not valid_cookie(environ):
            if method=='POST':
                f=parse_form(environ)
                if password_ok(f.get('password','')):
                    return response(start_response,page('登录成功','<p>登录成功。</p><a href="/youku">进入管理面板</a>'),'200 OK',[('Set-Cookie','youku_session='+make_cookie()+'; Path=/youku; HttpOnly; Secure; SameSite=Strict; Max-Age=43200')])
                return response(start_response,page('登录','<p>密码不正确。</p><form method="post"><input type="password" name="password" required><button>登录</button></form>'),'401 Unauthorized')
            return response(start_response,page('Youku 管理登录','<form method="post"><label>管理员密码</label><input type="password" name="password" required><button>登录</button></form>'))
        if path=='/youku/logout': return response(start_response,page('已退出','<a href="/youku">重新登录</a>'),'200 OK',[('Set-Cookie','youku_session=; Path=/youku; Max-Age=0; HttpOnly; Secure; SameSite=Strict')])
        settings=load(SETTINGS,{}) or {}; status=html.escape(run_manager('status'))
        notice=''
        if method=='POST':
            f=parse_form(environ); action=f.get('action','')
            if action=='save':
                try:
                    token=f.get('token','').strip(); domain=f.get('domain','').strip(); uid=f.get('uuid','').strip(); ws=f.get('ws_path','/ws').strip(); port=f.get('local_port','10000').strip()
                    if not token: raise ValueError('请填写 Tunnel Token')
                    if not domain or '/' in domain: raise ValueError('节点域名格式不正确')
                    uuid.UUID(uid); portn=int(port)
                    if not (1024<=portn<=65535): raise ValueError('本地端口必须在 1024-65535')
                    if not ws.startswith('/') or any(c in ws for c in ' ?#'): raise ValueError('WS 路径格式不正确')
                    with open(TOKEN_FILE,'w') as x: x.write(token)
                    os.chmod(TOKEN_FILE,0o600)
                    notice=run_manager('configure',domain,uid,ws,portn)
                    notice+='\n配置已保存。请在 Cloudflare Tunnel 的 Public Hostname 中将 '+domain+' 指向 http://localhost:'+str(portn)+'。'
                except Exception as e: notice='保存失败：'+str(e)
            elif action in ('start','stop','restart'): notice=run_manager(action)
            elif action=='logs': notice=run_manager('logs','100')
            settings=load(SETTINGS,{}) or {}; status=html.escape(run_manager('status'))
        setup_needed=not settings or not os.path.exists(TOKEN_FILE)
        form='<div class="card"><h3>固定隧道配置</h3><p class="muted">首次填写 Token、节点域名、UUID 和 WS 路径。Token 仅保存到 VPS 私有目录，不会回显。</p><form method="post"><input type="hidden" name="action" value="save"><label>Cloudflare Tunnel Token</label><input type="password" name="token" placeholder="粘贴 Tunnel Token" '+('required' if setup_needed else '')+'><label>节点域名（Cloudflare Public Hostname）</label><input name="domain" value="'+html.escape(settings.get('domain',''))+'" placeholder="node.example.com" required><label>UUID</label><input name="uuid" value="'+html.escape(settings.get('uuid',''))+'" placeholder="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx" required><label>WebSocket 路径</label><input name="ws_path" value="'+html.escape(settings.get('ws_path','/ws'))+'" required><label>Xray 本地端口</label><input name="local_port" value="'+str(settings.get('local_port',10000))+'" required><button>保存配置</button></form></div>'
        controls='<div class="card"><h3>进程管理</h3><form method="post"><button name="action" value="start">启动</button> <button name="action" value="stop">停止</button> <button name="action" value="restart">重启</button> <button name="action" value="logs">查看日志</button></form><pre>'+status+'</pre></div>'
        extra='<div class="card"><h3>操作结果 / 日志</h3><pre>'+html.escape(notice or '暂无新操作')+'</pre></div>'
        tip='<div class="card"><b>重要：Cloudflare 端还需设置一次。</b><p>在 Tunnel 的 Public Hostname 中添加上面的节点域名，Service 选择 <code>http://localhost:'+str(settings.get('local_port',10000))+'</code>。WS 路径与这里填写的路径一致。Cloudflare Tunnel 连接状态以 Cloudflare 后台和 cloudflared 日志为准。</p></div>'
        return response(start_response,page('Youku 管理面板',form+controls+tip+extra+'<p><a href="/youku/logout">退出登录</a></p>'))
    # Subscription endpoint: exact configured UUID path only.
    settings=load(SETTINGS,{}) or {}
    if settings and path.strip('/')==settings.get('uuid'):
        link='vless://'+settings['uuid']+'@'+settings['domain']+':443?encryption=none&security=tls&sni='+settings['domain']+'&type=ws&host='+settings['domain']+'&path='+urllib.parse.quote(settings['ws_path'],safe='')+'#Youku-Argo'
        return response(start_response,base64.b64encode(link.encode()).decode(),'200 OK',[('Content-Type','text/plain; charset=utf-8')])
    return response(start_response,'Not Found','404 Not Found',[('Content-Type','text/plain; charset=utf-8')])
APP

cat > "$WWW/__init__.py" <<'PY'
# WSGI package
PY

# Generate a strong initial admin password; user is asked to set their own on first /youku visit.
cat > "$ROOT/README-部署说明.txt" <<'TXT'
Youku Argo 初版部署说明

1. 在 VPS 的 Web 面板创建 Python WSGI 网站：
   Type: Python WSGI
   Application path: /home/你的用户名/www/
   Working directory: /home/你的用户名/
   WSGI 入口文件：www/wsgi.py（若面板要求模块/对象，使用 www.wsgi:application）

2. 浏览器访问网站根路径，看到健康检查页面后，访问 /youku。
3. 首次进入设置至少 12 位管理员密码。
4. 在 /youku 填入 Cloudflare Tunnel Token、节点域名、UUID、WS 路径并保存。
5. 在 Cloudflare Zero Trust 的 Tunnel -> Public Hostname 添加节点域名，Service 指向 http://localhost:10000（端口以页面配置为准）。
6. 回到 /youku 点击启动。

命令行管理（普通用户执行）：
  ~/scripts/manager.sh status
  ~/scripts/manager.sh start
  ~/scripts/manager.sh stop
  ~/scripts/manager.sh restart
  ~/scripts/manager.sh logs

注意：这是初版脚本。它不修改系统服务、不配置 DNS、不创建 Cloudflare Public Hostname，也不保证免费主机商会让 WSGI 进程长期存活。管理页面和 Xray 必须由同一普通用户运行，且主机允许该用户启动后台子进程。请先小范围测试。
TXT

chmod 600 "$ROOT/README-部署说明.txt"

cat > "$ROOT/youku-wsgi.ini.example" <<'INI'
# 如果面板要求 WSGI 模块和对象，填写：
# www.wsgi:application
INI

# Validate generated Python files and manager syntax.
bash -n "$SCRIPTS/manager.sh"
"$PYTHON" -m py_compile "$WWW/app.py" "$WWW/wsgi.py"
rm -rf "$WWW/__pycache__"

cat <<EOF2

[6/6] 安装完成。
项目目录：$ROOT
网站目录：$WWW
WSGI 入口：$WWW/wsgi.py
管理脚本：$SCRIPTS/manager.sh

下一步：在 VPS Web 面板选择 Python WSGI：
  Application path: $WWW/
  Working directory: $ROOT/

如果面板要求 WSGI 模块/对象，请填写：www.wsgi:application
然后访问网站首页，再访问 /youku 完成管理员密码和隧道配置。

注意：Cloudflare Tunnel 的 Public Hostname 需要在 Cloudflare 后台单独配置，指向 http://localhost:10000（或你在面板中填写的本地端口）。
EOF2

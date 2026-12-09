#!/usr/bin/env bash
set -Eeuo pipefail
# Youku Alwaysdata full installer v3.0.2
# Safe to rerun: valid binaries and existing credentials/settings are preserved.
APP_VERSION=3.0.2
ROOT="${HOME%/}"; WWW="$ROOT/www"; BIN="$ROOT/bin"; CONFIG="$ROOT/config"
DATA="$ROOT/data"; LOGS="$ROOT/logs"; SCRIPTS="$ROOT/scripts"
TMP=""; cleanup(){ [[ -n "$TMP" && -d "$TMP" ]] && rm -rf "$TMP"; }; trap cleanup EXIT
say(){ printf '\n========== %s ==========\n' "$*"; }
ok(){ printf '  [正常/跳过] %s\n' "$*"; }
new(){ printf '  [安装/创建] %s\n' "$*"; }
warn(){ printf '  [提示] %s\n' "$*" >&2; }
die(){ echo "[错误] $*" >&2; exit 1; }
[[ "$(id -u)" != 0 ]] || die '请使用 Alwaysdata 普通用户运行，不要使用 root/sudo。'
command -v python3 >/dev/null || die '缺少 python3'
command -v curl >/dev/null || die '缺少 curl'
PYTHON="$(command -v python3)"
case "$(uname -m)" in x86_64|amd64) XA=64; CA=amd64;; aarch64|arm64) XA=arm64-v8a; CA=arm64;; *) die "不支持的架构：$(uname -m)";; esac
say "Youku 完整项目安装 $APP_VERSION"
for d in "$WWW" "$BIN" "$CONFIG" "$DATA" "$LOGS" "$SCRIPTS"; do
  if [[ -d "$d" ]]; then ok "目录 ${d##*/}"; else mkdir -p "$d"; new "目录 ${d##*/}"; fi
done
TMP="$(mktemp -d "$ROOT/.youku-install.XXXXXX")"; chmod 700 "$TMP"

say '1/8 检测 Xray'
if [[ -x "$BIN/xray" ]] && "$BIN/xray" version >/dev/null 2>&1; then ok 'Xray 已安装'; else
  new '下载 Xray'; curl -fL --retry 3 "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XA}.zip" -o "$TMP/xray.zip"
  "$PYTHON" - "$TMP/xray.zip" "$TMP/xray" <<'PY'
import sys,zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
 n=next((x for x in z.namelist() if x=='xray' or x.endswith('/xray')),None)
 if not n: raise SystemExit('压缩包内没有 xray')
 open(sys.argv[2],'wb').write(z.read(n))
PY
  install -m 700 "$TMP/xray" "$BIN/xray"; "$BIN/xray" version >/dev/null 2>&1 || die 'Xray 自检失败'
fi

say '2/8 检测 cloudflared'
if [[ -x "$BIN/cloudflared" ]] && "$BIN/cloudflared" --version >/dev/null 2>&1; then ok 'cloudflared 已安装'; else
  new '下载 cloudflared'; curl -fL --retry 3 "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CA}" -o "$TMP/cloudflared"
  install -m 700 "$TMP/cloudflared" "$BIN/cloudflared"; "$BIN/cloudflared" --version >/dev/null 2>&1 || die 'cloudflared 自检失败'
fi

say '3/8 检查服务配置'
if [[ -s "$CONFIG/cloudflared.token" ]]; then chmod 600 "$CONFIG/cloudflared.token"; ok 'Tunnel Token 已存在，保留'; else
  warn '尚无 Tunnel Token。可现在输入，也可稍后从 /youku 管理面板配置。'
  read -r -s -p 'Cloudflare Tunnel Token（留空稍后配置）: ' TOKEN || true; echo
  if [[ -n "${TOKEN:-}" ]]; then printf '%s' "$TOKEN" > "$CONFIG/cloudflared.token"; chmod 600 "$CONFIG/cloudflared.token"; new '保存 Token'; else : > "$CONFIG/cloudflared.token"; chmod 600 "$CONFIG/cloudflared.token"; fi
  unset TOKEN
fi
if [[ -s "$DATA/settings.json" ]] && "$PYTHON" - "$DATA/settings.json" <<'PY'
import json,sys
x=json.load(open(sys.argv[1])); assert isinstance(x,dict)
PY
then ok 'settings.json 有效，保留现有设置'; else
  [[ ! -e "$DATA/settings.json" ]] || cp -p "$DATA/settings.json" "$DATA/settings.json.invalid.$(date +%s)"
  new '创建初始节点设置'
  "$PYTHON" - "$DATA/settings.json" <<'PY'
import json,sys,uuid,secrets,os
json.dump({'uuid':str(uuid.uuid4()),'ws_path':'/ws-'+secrets.token_hex(5),'local_port':12345,'tunnel_domain':'','node_address':'','domain':''},open(sys.argv[1],'w'),indent=2)
os.chmod(sys.argv[1],0o600)
PY
fi
if [[ ! -s "$DATA/cookie.secret" ]]; then "$PYTHON" - "$DATA/cookie.secret" <<'PY'
import secrets,sys,os
open(sys.argv[1],'w').write(secrets.token_hex(32)); os.chmod(sys.argv[1],0o600)
PY
new '创建 Cookie 安全密钥'; else ok 'Cookie 安全密钥存在'; fi

say '4/8 安装服务管理脚本'
cat > "$SCRIPTS/manager.sh" <<'MANAGER'
#!/usr/bin/env bash
set -u
R="${HOME%/}"; B="$R/bin"; C="$R/config"; D="$R/data"; L="$R/logs"; mkdir -p "$L"
running(){ pgrep -u "$(id -u)" -x "$1" >/dev/null 2>&1; }
stop_one(){ pkill -TERM -u "$(id -u)" -x "$1" 2>/dev/null || true; sleep 1; pkill -KILL -u "$(id -u)" -x "$1" 2>/dev/null || true; }
write_config(){ python3 - "$D/settings.json" "$C/xray.json" <<'PY'
import json,sys,os
s=json.load(open(sys.argv[1])); uid=s.get('uuid'); port=int(s.get('local_port',12345)); path=s.get('ws_path','/ws')
if not uid: raise SystemExit('UUID 未设置')
c={'log':{'loglevel':'warning','access':'none','error':'none'},'stats':{},'api':{'tag':'api','services':['StatsService']},'policy':{'levels':{'0':{'statsUserUplink':True,'statsUserDownlink':True}}},'inbounds':[{'listen':'127.0.0.1','port':port,'protocol':'vless','settings':{'clients':[{'id':uid,'email':'youku-client'}],'decryption':'none'},'streamSettings':{'network':'ws','security':'none','wsSettings':{'path':path}}},{'listen':'127.0.0.1','port':10085,'protocol':'dokodemo-door','settings':{'address':'127.0.0.1'},'tag':'api-in'}],'outbounds':[{'protocol':'freedom'}],'routing':{'rules':[{'type':'field','inboundTag':['api-in'],'outboundTag':'api'}]}}
json.dump(c,open(sys.argv[2],'w'),indent=2); os.chmod(sys.argv[2],0o600)
PY
}
start_xray(){ [[ -x "$B/xray" ]] || { echo 'Xray binary missing'; return 1; }; write_config || return 1; "$B/xray" run -test -config "$C/xray.json" >/dev/null 2>&1 || { echo 'Xray config invalid'; return 1; }; if running xray; then echo 'Xray already running'; return 0; fi; nohup "$B/xray" run -config "$C/xray.json" >>"$L/xray.log" 2>&1 </dev/null & sleep 1; running xray && echo 'Xray started' || return 1; }
start_cf(){ [[ -s "$C/cloudflared.token" ]] || { echo 'Tunnel Token missing'; return 1; }; if running cloudflared; then echo 'cloudflared already running'; return 0; fi; nohup "$B/cloudflared" tunnel run --token "$(cat "$C/cloudflared.token")" >>"$L/cloudflared.log" 2>&1 </dev/null & sleep 2; running cloudflared && echo 'cloudflared started' || return 1; }
status(){ running xray && echo 'Xray：运行中' || echo 'Xray：未运行'; running cloudflared && echo 'cloudflared：运行中' || echo 'cloudflared：未运行'; [[ -s "$C/cloudflared.token" ]] && echo 'Tunnel Token：已保存' || echo 'Tunnel Token：未配置'; }
case "${1:-status}" in start) start_xray; start_cf;; stop) stop_one cloudflared; stop_one xray; echo '服务已停止';; restart) stop_one cloudflared; stop_one xray; start_xray; start_cf;; status) status;; *) echo '用法: manager.sh {start|stop|restart|status}'; exit 2;; esac
MANAGER
chmod 700 "$SCRIPTS/manager.sh"

say '5/8 部署网页程序'
cat > "$WWW/app.py" <<'APP'
import os,re,json,uuid,hmac,hashlib,base64,time,subprocess,html,secrets,urllib.parse,ipaddress,socket
from http.cookies import SimpleCookie
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__))); DATA=ROOT+'/data'; CONFIG=ROOT+'/config'; LOGS=ROOT+'/logs'; MANAGER=ROOT+'/scripts/manager.sh'
ADMIN=DATA+'/admin.json'; SETTINGS=DATA+'/settings.json'; TOKEN=CONFIG+'/cloudflared.token'; SECRETFILE=DATA+'/cookie.secret'; PIDFILE=DATA+'/monitor.pid'; LEASE=DATA+'/monitor.lease'; STATE=DATA+'/monitor-state.json'
os.makedirs(DATA,exist_ok=True); SECRET=open(SECRETFILE).read().strip().encode()
def load(p,d=None):
 try: return json.load(open(p,encoding='utf-8'))
 except Exception: return d
def save(p,d):
 t=p+'.tmp'; json.dump(d,open(t,'w',encoding='utf-8'),ensure_ascii=False,indent=2); os.chmod(t,0o600); os.replace(t,p)
def settings():
 s=load(SETTINGS,{}) or {}; s.setdefault('local_port',12345); s.setdefault('tunnel_domain',s.get('domain','')); s.setdefault('node_address',s.get('domain','')); return s
def esc(x): return html.escape(str(x),quote=True)
def run(*a,timeout=25):
 try:
  p=subprocess.run([MANAGER,*a],cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout); return p.returncode,p.stdout
 except Exception as e: return 1,type(e).__name__
def pwok(pw):
 try:
  a=load(ADMIN,{}); v=hashlib.pbkdf2_hmac('sha256',pw.encode(),bytes.fromhex(a['salt']),260000).hex(); return hmac.compare_digest(v,a['hash'])
 except Exception: return False
def edit_cookie():
 e=str(int(time.time())+300).encode(); sig=hmac.new(SECRET,b'edit:'+e,hashlib.sha256).digest(); return base64.urlsafe_b64encode(e+b'.'+sig).decode().rstrip('=')
def authorized(env):
 try:
  c=SimpleCookie(); c.load(env.get('HTTP_COOKIE','')); x=c['youku_edit'].value.encode(); x+=b'='*((4-len(x)%4)%4); e,s=base64.urlsafe_b64decode(x).split(b'.',1); return int(e)>time.time() and hmac.compare_digest(s,hmac.new(SECRET,b'edit:'+e,hashlib.sha256).digest())
 except Exception: return False
def origin_ok(env):
 try:
  h=(env.get('HTTP_HOST') or '').lower(); u=urllib.parse.urlsplit(env.get('HTTP_ORIGIN') or env.get('HTTP_REFERER') or ''); return bool(h and u.scheme=='https' and u.netloc.lower()==h)
 except Exception: return False
def form(env):
 try: n=min(int(env.get('CONTENT_LENGTH') or 0),40000)
 except Exception: n=0
 return {k:v[-1] for k,v in urllib.parse.parse_qs(env['wsgi.input'].read(n).decode('utf8','replace'),keep_blank_values=True).items()}
def response(start,body,status='200 OK',headers=None,ctype='text/html; charset=utf-8'):
 b=body.encode(); h=[('Content-Type',ctype),('Content-Length',str(len(b))),('Cache-Control','no-store'),('X-Content-Type-Options','nosniff'),('X-Frame-Options','DENY'),('Referrer-Policy','no-referrer'),('Content-Security-Policy',"default-src 'self' 'unsafe-inline'; connect-src 'self'; form-action 'self'; frame-ancestors 'none'")]; h.extend(headers or []); start(status,h); return [b]
CSS='''<style>:root{--ink:#182230;--muted:#687586;--line:#e6eaf0;--paper:#f5f7fb;--blue:#315efb;--green:#16845b}*{box-sizing:border-box}body{margin:0;background:var(--paper);color:var(--ink);font:15px/1.6 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}.wrap{max-width:1000px;margin:auto;padding:28px 16px 55px}.top{display:flex;justify-content:space-between;gap:15px;margin-bottom:30px}.brand{font-size:20px;font-weight:750}.brand span,.eyebrow{color:var(--blue)}.hero{padding:40px 0 28px;max-width:750px}h1{font-size:clamp(32px,6vw,50px);line-height:1.15;margin:12px 0}.muted,small,.hint{color:var(--muted)}.grid,.stats{display:grid;grid-template-columns:repeat(3,1fr);gap:14px}.card,.stat{background:white;border:1px solid var(--line);border-radius:14px;padding:18px;margin-bottom:14px}.stat{min-height:96px}.stat b{display:block;margin-top:7px;font-size:18px}.config-row{display:flex;align-items:center;justify-content:space-between;gap:12px;margin-top:12px}.config-row .btn{margin-left:auto;white-space:nowrap;flex-shrink:0}.btn{border:0;border-radius:9px;padding:10px 15px;background:var(--blue);color:white;font:inherit;font-weight:650;cursor:pointer}.secondary{background:#edf1ff;color:#284bd0}.ghost{background:#f1f3f6;color:#394657}.danger{background:#fff0f1;color:#b42336}.btnrow{display:flex;gap:9px;flex-wrap:wrap;margin-top:12px}.tag{display:inline-block;border-radius:20px;padding:3px 10px;background:#eaf7f0;color:var(--green);font-size:13px}.off{background:#fff3e7;color:#a35b14}label{display:block;margin:12px 0 5px;font-weight:650}input{width:100%;padding:11px;border:1px solid #d8dee8;border-radius:9px;font:inherit}.modal{display:none;position:fixed;inset:0;background:#10182888;z-index:5;padding:16px;overflow:auto}.modal.show{display:flex;align-items:center;justify-content:center}.modalbox{background:white;border-radius:16px;padding:22px;width:min(100%,560px);margin:auto}.modalhead{display:flex;justify-content:space-between;align-items:center}.chain{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px;margin:12px 0 16px}.node{background:white;border:1px solid var(--line);border-radius:11px;padding:12px 13px;min-height:66px;display:flex;align-items:flex-start;justify-content:space-between;gap:8px;font-size:14px}.node b{font-weight:700;line-height:1.35}.pulse{display:inline-block;flex:0 0 9px;width:9px;height:9px;border-radius:50%;background:#aeb8c5;margin:2px 0 0;box-shadow:0 0 0 3px #aeb8c522}.pulse.on{background:#16a36b;box-shadow:0 0 0 3px #16a36b20}.pulse.bad{background:#aeb8c5;box-shadow:0 0 0 3px #aeb8c522}.arrow{display:none}.metric{display:grid;grid-template-columns:1fr 1fr;gap:12px}.notice{padding:12px;background:#eef3ff;border-radius:9px;margin:12px 0}@media(max-width:700px){.grid,.stats,.metric{grid-template-columns:1fr}.chain{grid-template-columns:repeat(2,minmax(0,1fr))}.wrap{padding:20px 13px}}@media(max-width:360px){.chain{grid-template-columns:1fr}.node{min-height:52px}}</style>'''
def page(title,body): return '<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>'+esc(title)+'</title>'+CSS+'</head><body><main class="wrap">'+body+'</main></body></html>'
def blog(): return '<header class="top"><div class="brand">Youku<span>.</span></div><div class="muted">生活 · 技术 · 随笔</div></header><section class="hero"><div class="eyebrow">PERSONAL JOURNAL</div><h1>记录日常，分享发现。</h1><p class="muted">这里是一处安静的个人博客，记录生活中的小事、技术学习和一些值得收藏的想法。</p></section><section class="grid"><article class="card"><small>随笔 · 01</small><h3>把日子过得简单一点</h3><p class="muted">认真做好眼前的小事。</p></article><article class="card"><small>技术 · 02</small><h3>关于持续学习</h3><p class="muted">把复杂的问题拆成小步骤。</p></article><article class="card"><small>记录 · 03</small><h3>留一点时间给自己</h3><p class="muted">阅读、整理、散步。</p></article></section>'
def proc(name):
 try: return subprocess.run(['pgrep','-u',str(os.getuid()),'-x',name],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=2).returncode==0
 except Exception: return False
def tunnel_log():
 try:
  lines=open(LOGS+'/cloudflared.log',errors='replace').readlines()[-1000:]; ok=any('Registered tunnel connection' in x for x in lines); return {'ok':ok,'detail':'已发现连接注册记录' if ok else '尚无成功注册记录'}
 except Exception: return {'ok':False,'detail':'暂无日志记录'}
def traffic():
 try:
  p=subprocess.run([ROOT+'/bin/xray','api','statsquery','--server=127.0.0.1:10085'],capture_output=True,text=True,timeout=4); d=json.loads(p.stdout or '{}'); up=down=0
  if p.returncode==0:
   for x in d.get('stat',[]):
    n=x.get('name','');
    if 'youku-client' in n and n.endswith('uplink'): up+=int(x.get('value',0))
    if 'youku-client' in n and n.endswith('downlink'): down+=int(x.get('value',0))
   return {'available':True,'up':up,'down':down}
 except Exception: pass
 return {'available':False,'up':0,'down':0}
def snapshot(previous=None,deep=True):
 s=settings(); x=proc('xray'); c=proc('cloudflared'); port=int(s.get('local_port',12345))
 try: z=socket.create_connection(('127.0.0.1',port),timeout=1); z.close(); listening=True
 except Exception: listening=False
 previous=previous or {}
 tun=tunnel_log() if deep else previous.get('tunnel',{'ok':False,'detail':'等待 60 秒检测'})
 traf=traffic() if deep and x else (previous.get('traffic',{'available':False,'up':0,'down':0}) if x else {'available':False,'up':0,'down':0})
 return {'time':int(time.time()),'xray':x,'cloudflared':c,'listening':listening,'tunnel':tun,'traffic':traf,'all_off':not x and not c}
def monitor_worker():
 # Only spawned by a visible panel request. Local state 30s; tunnel/stats 60s.
 off_since=None; previous=None; tick=0
 while True:
  now=time.time()
  try:
   if now-os.path.getmtime(LEASE)>60: break
  except Exception: break
  previous=snapshot(previous,deep=(tick%2==0)); save(STATE,previous); tick+=1
  if previous['all_off']:
   if off_since is None: off_since=now
   if now-off_since>=60: break
  else: off_since=None
  time.sleep(30)
 try: os.unlink(PIDFILE)
 except Exception: pass
def monitor_request():
 open(LEASE,'w').write(str(time.time())); pid=0
 try: pid=int(open(PIDFILE).read())
 except Exception: pass
 alive=False
 if pid:
  try: os.kill(pid,0); alive=True
  except Exception: pass
 if not alive:
  out=open(LOGS+'/monitor.log','a'); p=subprocess.Popen([ROOT+'/bin/python-monitor'],cwd=ROOT,stdin=subprocess.DEVNULL,stdout=out,stderr=subprocess.STDOUT,start_new_session=True,close_fds=True); open(PIDFILE,'w').write(str(p.pid))
 return load(STATE) or snapshot()
def setup(env,start):
 if env.get('REQUEST_METHOD')=='POST':
  if not origin_ok(env): return response(start,page('请求被拒绝','<div class="card">来源校验失败，请刷新重试。</div>'),'403 Forbidden')
  pw=form(env).get('password','')
  if len(pw)<12: return response(start,page('首次设置','<div class="card">密码至少 12 位。</div>'),'400 Bad Request')
  salt=secrets.token_bytes(16); save(ADMIN,{'salt':salt.hex(),'hash':hashlib.pbkdf2_hmac('sha256',pw.encode(),salt,260000).hex()})
  return response(start,page('设置完成','<div class="card">管理员密码已设置。<a href="/youku">返回面板</a></div>'))
 return response(start,page('首次设置','<div class="card"><h2>首次设置管理员密码</h2><p class="muted">至少 12 位，仅用于修改配置。</p><form method="post"><label>管理员密码</label><input type="password" name="password" minlength="12" required><div class="btnrow"><button class="btn">保存密码</button></div></form></div>'))
def admin(env,start):
 if not load(ADMIN): return setup(env,start)
 path=env.get('PATH_INFO',''); method=env.get('REQUEST_METHOD','GET'); action=''; notice=''; headers=[]; s=settings(); auth=authorized(env)
 if path=='/youku/api/monitor':
  if method!='GET': return response(start,'{}','405 Method Not Allowed',ctype='application/json')
  return response(start,json.dumps(monitor_request()),ctype='application/json')
 if path=='/youku/api/stop-monitor':
  try: os.unlink(LEASE)
  except Exception: pass
  return response(start,'{"ok":true}',ctype='application/json')
 if method=='POST':
  if not origin_ok(env): return response(start,page('请求被拒绝','<div class="card">来源校验失败。</div>'),'403 Forbidden')
  f=form(env); action=f.get('action','')
  if action=='authorize':
   if pwok(f.get('password','')): auth=True; headers=[('Set-Cookie','youku_edit='+edit_cookie()+'; Path=/youku; HttpOnly; Secure; SameSite=Strict; Max-Age=300')]
   else: notice='管理员密码不正确。'
  elif action in ('start','stop','restart'):
   rc,_=run(action); notice='操作已提交。' if not rc else '命令执行异常，请检查服务状态。'
  elif action=='save':
   if not authorized(env): return response(start,page('需要验证','<div class="card">编辑授权过期，请重新验证。</div>'),'403 Forbidden')
   try:
    domain=f.get('tunnel_domain','').strip().lower(); node=f.get('node_address','').strip().lower(); token=f.get('token','').strip(); port=int(f.get('local_port','12345'))
    def hostok(v,allow_ip):
     if not v or len(v)>253 or '://' in v or '/' in v or '@' in v or ':' in v: return False
     try: ipaddress.ip_address(v); return allow_ip
     except ValueError: return bool(re.fullmatch(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}',v))
    if not hostok(domain,False) or not hostok(node,True) or not 1024<=port<=65535: raise ValueError('域名、节点地址或端口格式不正确。')
    if token:
     fd=os.open(TOKEN,os.O_WRONLY|os.O_CREAT|os.O_TRUNC,0o600)
     with os.fdopen(fd,'w') as tf: tf.write(token)
    if not os.path.exists(TOKEN) or not os.path.getsize(TOKEN): raise ValueError('请填写 Tunnel Token。')
    save(SETTINGS,{'tunnel_domain':domain,'node_address':node,'domain':domain,'local_port':port,'uuid':s.get('uuid') or str(uuid.uuid4()),'ws_path':s.get('ws_path') or '/ws-'+secrets.token_hex(5)})
    run('restart'); notice='配置已保存，服务重启命令已执行。'; headers=[('Set-Cookie','youku_edit=; Path=/youku; HttpOnly; Secure; SameSite=Strict; Max-Age=0')]; auth=False; s=settings()
   except Exception as e: notice='保存失败：'+str(e)
 status=run('status',timeout=12)[1]; x='Xray：运行中' in status; c='cloudflared：运行中' in status
 configured=bool(s.get('tunnel_domain') and s.get('node_address') and os.path.exists(TOKEN) and os.path.getsize(TOKEN))
 def tag(v): return '<span class="tag">'+v+'</span>' if v else '<span class="tag off">已停止/未配置</span>'
 cfg=tag('已配置') if configured else '<span class="tag off">未配置</span>'
 body='<header class="top"><div class="brand">Youku<span>.</span> 管理中心</div><div class="muted">服务控制</div></header><div class="eyebrow">CONTROL PANEL</div><h1>运行概览</h1><section class="stats"><div class="stat"><small>配置状态</small><div class="config-row">'+cfg+'<button class="btn secondary" onclick="openPw()" type="button">修改配置</button></div></div><div class="stat"><small>Xray 服务</small><b>'+ (tag('运行中') if x else tag('已停止'))+'</b></div><div class="stat"><small>cloudflared</small><b>'+(tag('运行中') if c else tag('已停止'))+'</b></div></section>'
 body+='<div class="card"><h3>服务管理</h3><form method="post" class="btnrow"><button class="btn" name="action" value="start">启动</button><button class="btn ghost" name="action" value="restart">重启</button><button class="btn danger" name="action" value="stop">停止</button></form></div>'
 body+='<div class="card"><h3>本机隧道链路</h3><p class="muted">按需检测 · 本机状态 30 秒 · 空闲 60 秒自动退出</p><div class="chain"><div class="node"><b>本机 Xray</b><i class="pulse" id="p1" title="等待检测" aria-label="等待检测"></i></div><div class="node"><b>本地监听</b><i class="pulse" id="p2" title="等待检测" aria-label="等待检测"></i></div><div class="node"><b>cloudflared</b><i class="pulse" id="p3" title="等待检测" aria-label="等待检测"></i></div><div class="node"><b>隧道连接注册</b><i class="pulse" id="p4" title="等待检测" aria-label="等待检测"></i></div></div><div class="metric"><div class="stat"><small>上行累计流量</small><b id="up">--</b></div><div class="stat"><small>下行累计流量</small><b id="down">--</b></div></div><p class="hint" id="hint">流量读取 Xray StatsService；不可用时明确显示，不伪造数据。</p><div class="btnrow"><button class="btn" type="button" onclick="startMon()" id="monbtn">开始链路检测</button><button class="btn ghost" type="button" onclick="stopMon()">停止检测</button></div><p class="hint" id="updated">尚未检测</p></div>'
 if notice: body+='<div class="notice">'+esc(notice)+'</div>'
 modal='<div class="modal '+('show' if action=='authorize' and not auth else '')+'" id="pwmodal"><div class="modalbox"><div class="modalhead"><h3>验证管理员密码</h3><button type="button" onclick="closePw()">×</button></div>'
 if notice and action=='authorize': modal+='<div class="notice">'+esc(notice)+'</div>'
 modal+='<form method="post"><input type="hidden" name="action" value="authorize"><label>管理员密码</label><input type="password" name="password" required autofocus><div class="btnrow"><button class="btn">验证并继续</button><button class="btn ghost" type="button" onclick="closePw()">取消</button></div></form></div></div>'
 if auth:
  modal+='<div class="modal show" id="cfgmodal"><div class="modalbox"><div class="modalhead"><h3>修改配置</h3><button type="button" onclick="closeCfg()">×</button></div><p class="muted">Token 不会回显；留空保持现有 Token。</p><form method="post"><input type="hidden" name="action" value="save"><label>Cloudflare 隧道域名</label><input name="tunnel_domain" value="'+esc(s.get('tunnel_domain',''))+'" required><label>Cloudflare Tunnel Token</label><input type="password" name="token" placeholder="留空保持原 Token"><label>本地服务端口</label><input type="number" name="local_port" min="1024" max="65535" value="'+esc(s.get('local_port',12345))+'" required><label>优选域名或 IP（节点连接地址）</label><input name="node_address" value="'+esc(s.get('node_address',''))+'" required><div class="btnrow"><button class="btn">保存并应用</button><button type="button" class="btn ghost" onclick="closeCfg()">取消</button></div></form></div></div>'
 body+=modal+'''<script>
let active=false,timer=null;function openPw(){document.getElementById('pwmodal').classList.add('show')}function closePw(){document.getElementById('pwmodal').classList.remove('show')}function closeCfg(){let x=document.getElementById('cfgmodal');if(x)x.classList.remove('show')}
function mark(i,ok,t){let p=document.getElementById('p'+i);p.className='pulse '+(ok?'on':'bad');p.title=ok?'正常：'+t:'异常：'+t;p.setAttribute('aria-label',p.title)}function fmt(n){n=Number(n||0);let u=['B','KB','MB','GB','TB'],i=0;while(n>=1024&&i<4){n/=1024;i++}return n.toFixed(2)+' '+u[i]}
async function poll(){if(!active||document.hidden)return;try{let d=await(await fetch('/youku/api/monitor',{cache:'no-store'})).json();mark(1,d.xray,d.xray?'运行中':'未运行');mark(2,d.listening,d.listening?'监听正常':'未监听');mark(3,d.cloudflared,d.cloudflared?'运行中':'未运行');mark(4,d.tunnel.ok,d.tunnel.detail);document.getElementById('up').textContent=d.traffic.available?fmt(d.traffic.up):'暂不可用';document.getElementById('down').textContent=d.traffic.available?fmt(d.traffic.down):'暂不可用';document.getElementById('hint').textContent=d.traffic.available?'Xray 统计接口累计值，不是实时速率。':'Xray 流量统计接口暂不可用，链路状态仍可检测。';document.getElementById('updated').textContent='最近检测：'+new Date(d.time*1000).toLocaleString();if(d.all_off){document.getElementById('updated').textContent+='；服务均已停止，检测任务将在 60 秒内退出';stopMon()}}catch(e){document.getElementById('updated').textContent='检测请求失败'}}
function startMon(){if(active)return;active=true;poll();timer=setInterval(poll,30000);document.getElementById('monbtn').textContent='检测运行中'}function stopMon(){active=false;if(timer)clearInterval(timer);timer=null;fetch('/youku/api/stop-monitor').catch(()=>{});document.getElementById('monbtn').textContent='开始链路检测'}document.addEventListener('visibilitychange',()=>{if(document.hidden&&active)stopMon()});window.addEventListener('pagehide',()=>{if(active)navigator.sendBeacon('/youku/api/stop-monitor')});
</script>'''
 return response(start,page('Youku 管理中心',body),headers=headers)
def application(env,start):
 path=env.get('PATH_INFO','/')
 if path=='/': return response(start,page('Youku · Blog',blog()))
 if path=='/health': return response(start,'OK',ctype='text/plain; charset=utf-8')
 if path=='/youku' or path.startswith('/youku/'): return admin(env,start)
 s=settings()
 if s.get('uuid') and path.strip('/')==s['uuid']:
  node=s.get('node_address') or s.get('tunnel_domain') or s.get('domain'); tunnel=s.get('tunnel_domain') or s.get('domain') or node
  try: ipaddress.ip_address(node); host='['+node+']' if ':' in node else node
  except ValueError: host=node
  link='vless://'+s['uuid']+'@'+host+':443?encryption=none&security=tls&sni='+urllib.parse.quote(tunnel,safe='')+'&type=ws&host='+urllib.parse.quote(tunnel,safe='')+'&path='+urllib.parse.quote(s.get('ws_path','/ws'),safe='')+'#Youku-Argo'
  return response(start,base64.b64encode(link.encode()).decode(),ctype='text/plain; charset=utf-8')
 return response(start,'Not Found','404 Not Found',ctype='text/plain; charset=utf-8')
import base64
APP
cat > "$WWW/wsgi.py" <<'WSGI'
import os,sys
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path: sys.path.insert(0,ROOT)
from app import application
WSGI
cat > "$BIN/python-monitor" <<'MON'
#!/usr/bin/env bash
ROOT="${HOME%/}"
exec python3 -c 'import sys; sys.path.insert(0,sys.argv[1]+"/www"); import app; app.monitor_worker()' "$ROOT"
MON
chmod 700 "$BIN/python-monitor"; chmod 600 "$WWW/app.py" "$WWW/wsgi.py"
"$PYTHON" - "$WWW/app.py" "$WWW/wsgi.py" <<'PY'
import pathlib,sys
for f in sys.argv[1:]: compile(pathlib.Path(f).read_text(),f,'exec')
print('  Python 文件语法检查通过')
PY

say '6/8 安装检测任务入口'
# A monitor helper is created above. It is launched only by the panel and exits after 60s idle.
if [[ -f "$BIN/python-monitor" ]]; then ok '按需检测程序已部署'; fi

say '7/8 检查 WSGI 和配置文件'
[[ -f "$WWW/app.py" && -f "$WWW/wsgi.py" ]] || die '网页文件缺失'
[[ -s "$DATA/settings.json" ]] || die 'settings.json 缺失'
[[ -x "$SCRIPTS/manager.sh" ]] || die 'manager.sh 缺失'
bash -n "$SCRIPTS/manager.sh" || die 'manager.sh 语法检查失败'
ok 'WSGI、manager.sh 与 settings.json 检查通过'

say '8/8 完成'
cat <<'DONE'
Youku 完整项目已部署。

Alwaysdata 网站设置：
  Application path：/home/你的用户名/www/wsgi.py
  Working directory：/home/你的用户名/

页面：
  博客首页：/
  管理面板：/youku
  健康检查：/health
  节点订阅：/<UUID>

首次使用：
  1. 打开 /youku，首次设置管理员密码（至少 12 位）。
  2. 点击“修改配置”，填写隧道域名、Token、优选地址和本地端口。
  3. Cloudflare Public Hostname 的 Service 指向 http://127.0.0.1:12345
  4. 在管理面板点击“启动”。

手动命令：
  bash ~/scripts/manager.sh status
  bash ~/scripts/manager.sh start
  bash ~/scripts/manager.sh stop
  bash ~/scripts/manager.sh restart

链路检测：
  仅点击“开始链路检测”后才启动后台检测任务。
  本机进程/监听每 30 秒检查；隧道注册与 Xray 流量统计每 60 秒检查。
  网页停止检测或离开页面后，60 秒无请求自动退出；Xray 和 cloudflared 都停止后，60 秒退出。
  流量统计来自 Xray StatsService，不可用时显示“暂不可用”，不会伪造数值。

安全与兼容说明：
  已存在且有效的 Xray/cloudflared 二进制、Token、UUID、WS 路径和管理员密码会保留。
  服务配置文件在首次启动 Xray 时按 settings.json 生成。
  本脚本不会自动修改 Cloudflare 控制台的 Public Hostname，也不会安装计划任务。
DONE

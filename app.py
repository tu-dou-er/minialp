#!/usr/bin/env python3
import base64
import ipaddress
import os
import re
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote

DOMAIN = os.environ["DOMAIN"].strip().lower()
NODE_ADDRESS = os.environ.get("NODE_ADDRESS", "").strip() or DOMAIN
USER_UUID = str(uuid.UUID(os.environ["UUID"]))

def format_node_address(value):
    """Validate a hostname/IP and format IPv6 literals for a URI authority."""
    value = value.strip()
    if not value or any(ch in value for ch in "/?#@"):
        raise ValueError("NODE_ADDRESS must be a hostname or IP only (no scheme, path, or port)")
    try:
        address = ipaddress.ip_address(value)
        return f"[{address.compressed}]" if address.version == 6 else address.compressed
    except ValueError:
        hostname = value.rstrip(".")
        if len(hostname) > 253 or not re.fullmatch(
            r"(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)(?:\.(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?))*",
            hostname
        ):
            raise ValueError("NODE_ADDRESS must be a valid hostname or IP address")
        return hostname.lower()

NODE_AUTHORITY = format_node_address(NODE_ADDRESS)
WS_PATH = os.environ.get("WS_PATH", "/ws")
PORT = int(os.environ.get("PORT", "8000"))

BLOG = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>随记 · 技术与日常</title>
<style>
:root{color-scheme:light}*{box-sizing:border-box}
body{margin:0;background:#f5f6f8;color:#252a34;font:16px/1.75 system-ui,-apple-system,"Segoe UI",sans-serif}
header{background:#fff;border-bottom:1px solid #e8eaf0}
.wrap{max-width:850px;margin:auto;padding:24px}
.brand{font-size:23px;font-weight:700;letter-spacing:.03em}
nav{color:#778094;font-size:14px;margin-top:5px}
main{padding-top:42px}
article,.about{background:#fff;border:1px solid #e8eaf0;border-radius:14px;padding:26px;margin-bottom:18px}
.date{color:#8992a3;font-size:13px}
h1{font-size:27px;line-height:1.3;margin:8px 0 12px}
h2{font-size:19px;margin:0 0 8px}
p{margin:8px 0;color:#525b6b}
footer{text-align:center;color:#929aaa;font-size:13px;padding:20px}
</style>
</head>
<body>
<header><div class="wrap"><div class="brand">随记 · Notes</div>
<nav>记录技术、阅读与日常生活</nav></div></header>
<main class="wrap">
<article><div class="date">2026 · 12 · 07　 /　 随笔</div>
<h1>把日常整理成自己的节奏</h1>
<p>生活里有许多值得记录的小事。保持好奇，持续学习，也给自己留一点慢下来的时间。</p></article>
<article><div class="date">2026 · 11 · 28　 /　 技术札记</div>
<h2>关于持续学习</h2>
<p>把复杂的问题拆成小步骤，先理解原理，再动手验证。每一次小小的进展，都会成为下一次探索的起点。</p></article>
<section class="about"><h2>关于本站</h2>
<p>这是一个个人记录页面，用来整理阅读、技术和生活中的想法。</p></section>
</main><footer>© 2026 · Notes</footer>
</body></html>"""

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/health":
            body = b'{"status":"ok"}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        if path == "/" or path == "/favicon.ico":
            body = BLOG.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        # UUID path is the only subscription endpoint. No subscription link is shown on the blog.
        if path == "/" + USER_UUID:
            node = (
                f"vless://{USER_UUID}@{NODE_AUTHORITY}:443"
                f"?encryption=none&security=tls&sni={DOMAIN}"
                f"&type=ws&host={DOMAIN}&path={quote(WS_PATH, safe='')}"
                f"#Hostless-Argo"
            )
            body = base64.b64encode(node.encode("utf-8"))
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Cache-Control", "no-store, no-cache, must-revalidate")
            self.send_header("Pragma", "no-cache")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        self.send_error(404)

    def log_message(self, fmt, *args):
        # Do not log request paths: subscription URLs contain a secret.
        print("http request", self.address_string(), self.log_date_time_string())

ThreadingHTTPServer(("127.0.0.1", 8001), Handler).serve_forever()

#!/usr/bin/env python3
"""Tiny HTTP service for platform health checks and basic runtime visibility."""
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import os
import platform
import socket
from datetime import datetime, timezone

PORT = int(os.environ.get("PORT", "8080"))

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path in ("/health", "/healthz"):
            body = {"status": "ok", "service": "alpine-minimal", "time": datetime.now(timezone.utc).isoformat()}
            payload = json.dumps(body).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        if self.path == "/":
            body = {
                "name": "Hostless Alpine Minimal",
                "status": "running",
                "hostname": socket.gethostname(),
                "system": platform.system(),
                "release": platform.release(),
                "python": platform.python_version(),
                "health": "/health",
                "note": "This is a container environment, not a full virtual machine."
            }
            payload = (json.dumps(body, indent=2) + "\n").encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        self.send_error(404)

    def log_message(self, fmt, *args):
        print("%s - %s" % (self.log_date_time_string(), fmt % args), flush=True)

if __name__ == "__main__":
    HTTPServer(("0.0.0.0", PORT), Handler).serve_forever()

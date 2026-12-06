#!/usr/bin/env python3
"""Mock Virtual Office server for Agents Widget screenshots.
Generic agent names only — no real project/person names.
Serves the compact contract on port 18999."""
import json, time
from http.server import HTTPServer, BaseHTTPRequestHandler

SEATS = [
    {"name": "code-reviewer", "team": "core", "color": "#3fb0ff",
     "online": True, "thinking": False, "unreadDM": 0},
    {"name": "test-runner", "team": "core", "color": "#4ade80",
     "online": True, "thinking": True, "unreadDM": 0},
    {"name": "refactorer", "team": "core", "color": "#8e95ff",
     "online": True, "thinking": False, "unreadDM": 3},
    {"name": "docs-writer", "team": "docs", "color": "#ffb224",
     "online": True, "thinking": False, "unreadDM": 1},
    {"name": "web-scout", "team": "docs", "color": "#e8895f",
     "online": False, "thinking": False, "unreadDM": 0},
    {"name": "data-analyst", "team": "docs", "color": "#6b6b7b",
     "online": True, "thinking": False, "unreadDM": 0},
]

class H(BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"seats": SEATS, "ts": time.time()}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass

print("mock office on :18999")
HTTPServer(("127.0.0.1", 18999), H).serve_forever()

# Server-side compact endpoint — reference implementation

The widget consumes `GET /api/state?compact=1`. If your agent monitoring service already exposes a full-state endpoint, adding a compact branch is all it takes (Python or any language).

Reference implementation (Python `BaseHTTPRequestHandler`, projected from a full snapshot):

```python
if self.path.startswith("/api/state") and "compact=1" in self.path:
    base = <your full snapshot>   # {"seats": [...], "speeches": [...], "now": ...}
    seats_c = []
    for s in base.get("seats", []):
        seats_c.append({k: s.get(k) for k in
            ("name", "team", "color", "online", "thinking")})
    # unread messages = speeches aggregated per seat (counts only, never text)
    name_of = {profile: cfg["name"] for profile, cfg in PROFILE_CONFIG.items()}
    for sc in seats_c:
        sc["unreadDM"] = 0
    for sp in base.get("speeches", []) or []:
        n = name_of.get(sp.get("profile"))
        for sc in seats_c:
            if sc["name"] == n:
                sc["unreadDM"] += 1
    body = json.dumps({"seats": seats_c, "ts": base.get("now")}).encode()
    self.send_response(200)
    self.send_header("Content-Type", "application/json; charset=utf-8")
    self.end_headers()
    self.wfile.write(body)
    return
```

Key points:

1. **Project status fields only — never pass message text through.** Message content (issue numbers, session ids, internal codenames) should live only in server memory/logs; the compact surface has no leak surface by construction
2. A single response should stay under 2KB (measured: 2021 bytes for 18 seats)
3. Recommended polling interval is 2s; the server may add a 1.5s snapshot cache

# Server 端 compact 接口参考实现

widget 消费 `GET /api/state?compact=1`。如果你的 agent 监控服务已有全量状态接口，加一个 compact 分支即可（Python/任意语言同理）。

参考实现（Python `BaseHTTPRequestHandler`，从全量快照投影）：

```python
if self.path.startswith("/api/state") and "compact=1" in self.path:
    base = <你的全量快照>   # {"seats": [...], "speeches": [...], "now": ...}
    seats_c = []
    for s in base.get("seats", []):
        seats_c.append({k: s.get(k) for k in
            ("name", "team", "color", "online", "thinking")})
    # 未读消息 = speeches 按席位聚合计数(只计数,不带文本)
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

要点：

1. **只投影状态字段，绝不透传消息文本**——消息内容（含 issue 号、会话 id、内部代号）只应存在于服务端内存/日志，compact 面天然无泄露面
2. 单响应应 < 2KB（18 席位实测 2021 bytes）
3. 轮询频率建议 2s，服务端可加 1.5s 快照缓存

# Agents Widget

macOS 菜单栏 App：一眼看清本机运行的**各种** AI agent——谁在线、谁在思考、谁给你发了消息、谁在睡觉。

**多 agent 支持（v0.3）**——内置四个数据源，面板里可开关：

| 数据源 | 机制 | 状态语义 |
|---|---|---|
| **Claude Code** | 读 `~/.claude/sessions/*.json`（每会话一文件） | pid 存活 = 在线；`status=busy` = 思考中 |
| **Codex** | 扫 `~/.codex/sessions/**/rollout-*.jsonl`（近 3 天） | 文件 2 分钟内有写入 = 思考中（mtime 近似，诚实标注） |
| **Hermes** | 读 `~/.hermes/profiles/*/state.db`（SQLite 只读，mtime>5min 的库跳过） | 最近 30 分钟有活动或持有租约 = 在线；`session_turn_leases` 有效租约 = 思考中；detail 显示活动描述 |
| **Virtual Office** | HTTP `/api/state?compact=1`（异步源，适配自建监控服务） | 服务端定义四态 |

所有本地源**只读**，HTTP 契约不携带消息内容（计数零泄露面）。想接入其他 agent：实现 `Provider` 协议一个 `snapshot()` 函数即可（见 `App/Providers.swift`）。

## 功能

- **菜单栏四态图标**：💤 全员离线 / 🟢 在线发呆 / 💭 有人思考中（脉动动画）/ 📨 有未读消息（角标计数）
- **状态变迁通知**：agent 状态变化推送 macOS 通知——新消息（默认开）/ 开始思考 / 思考结束 / 上下线（后三者默认关，面板内可开）
- **通知节流聚合**（v0.6）：5 秒窗口内的事件合并成一条（`💭 3 人开始工作: eva, planner, qa`）；DM 永远单发；启动后 30 秒静默期防止首轮快照重放成通知雨。背景实测：13 个高活跃 agent 每小时 1400+ 消息，逐条通知不可用
- **面板内设置**（v0.2）：数据源 URL、通知开关全部在面板里改，不用再敲 `defaults write`
- **点击展开席位面板**：按团队分组（可折叠，状态记忆），组内排序 思考中 > 未读 > 发呆 > 离线；每席位显示 颜色 · 名字 · 状态 · 未读计数 · detail 行
- **"在干嘛"直读**（v0.5）：hermes detail 行显示会话的实时活动描述——`terminal command running (355s elapsed)` / `receiving stream response` / `context compression in progress`，来自 sessions 表 `last_activity_description`
- **点击直达**（v0.5）：VO 行 → 浏览器开完整版；hermes 行 → Terminal 打开该会话的工作目录；claude-code 行 → Terminal 执行 `claude --resume <sessionId>`（首次点击需授权控制 Terminal）
- **只看活动**（v0.4，默认开）：过滤掉发呆和离线的 agent——本机 37 个 hermes profile 只有约 6 个真实活动时，避免僵尸行淹没视野
- **僵尸治理**（v0.4）：hermes 源的在线判定从"有 open session"收紧为"最近 30 分钟有活动或持有 turn 租约"
- **开机自启**（v0.2）：打包为 .app 后面板内一键 SMAppService 注册
- **断线提示**：数据源不可达时头部显示 ⚠️ 错误
- 零第三方依赖，纯 Swift + SwiftUI（macOS 14+）

## 截图

*(TODO: 首个 release 附菜单栏截图)*

## 安装

### 打包为 .app（推荐——通知和开机自启都需要 bundle）

```bash
git clone https://github.com/wezchow/agents-widget.git
cd agents-widget
./scripts/build-app.sh        # 产出 build/AgentsWidget.app (ad-hoc 签名)
cp -R build/AgentsWidget.app ~/Applications/
open ~/Applications/AgentsWidget.app
```

首次启动会请求通知权限。要求：macOS 14+，Xcode Command Line Tools（`xcode-select --install`）。

### 直接从源码跑（无通知/自启，适合开发）

```bash
swift build -c release
.build/release/AgentsWidget
```

## 配置

面板内「设置」区可直接修改（v0.2 起），或用 defaults：

```bash
defaults write com.wezchow.agents-widget endpoint "http://127.0.0.1:8787/api/state?compact=1"
defaults write com.wezchow.agents-widget officeURL "http://127.0.0.1:8787"
# 通知开关
defaults write com.wezchow.agents-widget notifyDM -bool true          # 新消息(默认开)
defaults write com.wezchow.agents-widget notifyThinkingStart -bool false  # 开始思考(默认关)
defaults write com.wezchow.agents-widget notifyThinkingEnd -bool false    # 思考结束(默认关)
defaults write com.wezchow.agents-widget notifyPresence -bool false       # 上下线(默认关)
```

## 数据源契约

widget 消费一个轻量 JSON 接口（`GET /api/state?compact=1`，建议 2s 轮询）：

```json
{
  "seats": [
    {
      "name": "verify",
      "team": "core",
      "color": "#3fb0ff",
      "online": true,
      "thinking": false,
      "unreadDM": 0
    }
  ],
  "ts": 1795767562.8
}
```

| 字段 | 类型 | 语义 |
|------|------|------|
| `name` | string | 席位短名（唯一） |
| `team` | string | 团队分组 |
| `color` | hex string | 席位主色 |
| `online` | bool | 该席位 agent 进程是否存活 |
| `thinking` | bool | 是否正在推理（最近 assistant 活动窗口内） |
| `unreadDM` | int | 时间窗口内未读消息数 |

**设计原则：接口只携带状态计数，不携带任何消息内容**——widget 侧天然无内容泄露面。完整内容请到配套的 Web 端查看。

## Virtual Office 对接

widget 默认对接同作者的 Virtual Office 服务（一个把本地 AI agent 组织画成 2.5D/3D 办公室的可视化服务）。如果服务端未启用 compact 接口，在 `server.py` 的 `/api/state` 处理器加一个分支：把现有快照的 `seats` 投影为上表字段、把 `speeches` 按 profile 聚合成 `unreadDM` 计数即可——参考本项目 `server/` 目录下的参考实现片段。

## 项目结构

```
AgentsWidget/
└── App/
    └── AgentsWidgetApp.swift   # 全部源码: Model + Poller + Views + App
Package.swift                    # SPM 清单,零依赖
server/
└── compact-endpoint.patch.md    # 服务端 compact 接口参考实现
```

## 已踩的坑（SPM + MenuBarExtra）

- **Timer 会停摆**：SPM executable 形态跑 `MenuBarExtra` 时，`Timer.publish().autoconnect().sink`（Combine）和 `Timer + RunLoop.main`（Foundation）都在第一跳后停止分发。轮询一律用**递归链式调度**：请求回调尾部 `DispatchQueue.main.asyncAfter` 调度下一轮，不依赖 RunLoop 持续运转（对照实验：同上下文单次 URLSession 请求正常）。
- **Codable 严格解码静默失败**：接口多一个/少一个字段 decode 就抛错，UI 表现是"全部离线"且无报错。调试期务必在 catch 里 print，生产期对非关键字段用 `decodeIfPresent`。
- **stdout 重定向到文件时 Swift print 全缓冲**：诊断日志看文件可能滞后，网络层验证用服务端访问日志更可靠。

## Roadmap

- [x] ~~状态变化通知~~ (v0.2)
- [x] ~~面板内设置~~ (v0.2)
- [x] ~~开机自启 (SMAppService)~~ (v0.2)
- [x] ~~.app 打包脚本~~ (v0.2)
- [ ] 思考中文本节选（服务端可配脱敏长度）
- [ ] 席位点击直达对应会话（Terminal/iTerm2 pane 跳转）
- [ ] GitHub Releases 预编译 + notarize（当前 ad-hoc，首次打开需右键→打开）

## License

MIT

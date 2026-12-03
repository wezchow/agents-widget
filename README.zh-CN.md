# Agents Widget

[English](README.md) | **简体中文**

macOS 菜单栏应用：一眼看清本机运行的**各种** AI agent——谁在线、谁在干活、谁在等你回复、谁在睡觉。支持 Claude Code、Codex、Hermes 以及任何提供 compact 契约接口的自定义 HTTP 服务。

菜单栏图标本身就是一个仪表盘：琥珀色数字告诉你几个 agent 正在等你；右键图标可直接点击直达对应 agent 的终端。面板按注意力优先组织：Pinned → Needs You → Done → Working → Online → Offline。

## 功能

- **六态语义**（对齐 Codex Micro 的颜色惯例）：off 无 agent / white 在线发呆 / blue 工作中 / green 完成（有东西可看）/ amber **等你**（最高优先级）/ red 数据源故障
- **菜单栏即仪表盘**：琥珀胶囊数字 = 等你的 agent 数——"有没有事需要我"零点击即答
- **图标右键菜单**：动态列出每个 needs-you 的 agent（点击直达其终端）、Preferences、Check for Updates、Quit
- **点击直达**：agent 的 TUI 还开着 → 直接聚焦它所在的 iTerm2/Terminal 标签页；没开 → Terminal 里 resume 会话
- **行右键菜单**：Focus Terminal / Resume in New Window / Open Working Directory / Copy Session ID / **Pin to Top** / Hide This Agent
- **Pin 置顶**：高频 agent 永踞面板首组，且不受 active-only 过滤影响
- **上下文水位**（v0.3.1）：hermes 行显示实时上下文占用微型条（70% 琥珀、90% 红色）——压缩（compaction）发生前即可预见，跨 90% 触发一次性通知，可提前导出笔记/拆分会话
- **卡死检测**（v0.3）：rust 色 "may be stuck" 状态（介于"等你"与"工作中"之间）——"它到底卡没卡"是竞品调研中排名第一的未满足痛点。Hermes 三信号：turn 冻结（活跃租约 + 4 分钟无活动）/ 进程崩溃（活跃租约但持有 pid 已死）/ 非正常结束（租约 15 分钟内过期且未干净释放）；Codex：task_started 但 rollout 长时间无写入。卡死行排在工作组最前、不受 active-only 过滤、状态变迁时一次性通知（默认开，可关）
- **左侧导航**（v0.3）：Roster / 成本 / 偏好设置三页 + 左侧 icon 导航——注意力监控、花钱、配置是频率不同的任务，各有其页而不是堆在一个视图里；未来页面（文件追踪、预算）有扩展空间
- **成本仪表盘**（v0.3）：per-agent token 花费排名（Hermes + Claude Code + Codex 三源）、每日趋势 sparkline、今日/7天/30天周期、可配置 $/1M token 单价——给 API 付费用户的"钱花哪儿了"答案（订阅额度类工具不覆盖此场景）。本地聚合 Hermes 会话库与 Claude Code 转录，只读、带缓存、仅页面可见时计算
- **状态变迁通知**：新消息（默认开）/ 开始工作 / 完成 / 上下线（后三者默认关，Preferences 可开）
- **通知节流聚合**：5 秒窗口内同类事件合并成一条（"3 agents started working: eva, planner, qa"）；"等你"事件永远单独即发
- **四个数据源**（面板内可开关）：Claude Code（`~/.claude/sessions/*.json`，pid 存活 = 在线，`status=busy` = 工作中）/ Codex（rollout 文件，测试沙箱自动过滤）/ Hermes（`state.db` 只读 + TUI 进程发现）/ 自定义 HTTP（compact 契约，默认关）
- **本地源严格只读**，HTTP 契约只携带计数不携带内容——零内容泄露面
- 零第三方依赖，纯 Swift + SwiftUI（macOS 14+），SF Symbols 图标

## 截图

![Panel](docs/screenshot-panel.png)

## 安装

```bash
git clone https://github.com/wezchow/agents-widget.git
cd agents-widget
./scripts/build-app.sh        # 产出 build/AgentsWidget.app（ad-hoc 签名）
cp -R build/AgentsWidget.app ~/Applications/
open ~/Applications/AgentsWidget.app
```

首次启动会请求通知权限；首次点击行会请求控制 iTerm2/Terminal 的 Automation 权限。ad-hoc 签名版本首次打开需**右键 → 打开**绕过 Gatekeeper。

要求：macOS 14+，Xcode Command Line Tools（`xcode-select --install`）。

## 数据源契约

自定义 HTTP 源消费轻量 JSON 接口（`GET /api/state?compact=1`，2 秒轮询）：

```json
{
  "seats": [
    { "name": "verify", "team": "core", "color": "#3fb0ff",
      "online": true, "thinking": false, "unreadDM": 0 }
  ],
  "ts": 1795767562.8
}
```

**设计原则：契约只携带状态计数，绝不携带消息内容。** 服务端参考实现见 `server/compact-endpoint.patch.md`。

## 项目结构

```
AgentsWidget/
└── App/
    ├── AgentsWidgetApp.swift   # 面板/菜单/通知/设置
    └── Providers.swift         # 多数据源适配层（Provider 协议）
Package.swift                    # SPM 清单，零依赖
iteration/                       # 自主迭代协议与复盘（开发过程记录）
sketches/                        # 设计变体草稿（HTML）
server/                          # compact 接口服务端参考
```

## 踩过的坑（SPM + MenuBarExtra）

- **Timer 会停摆**：SPM executable 跑 MenuBarExtra 时，Combine 和 Foundation 的 Timer 首跳后全部停摆。轮询必须用递归链式调度（完成回调尾部 `asyncAfter` 下一轮）
- **Codable 严格解码静默失败**：接口字段一变 decode 就抛错，UI 表现为"全员离线"且无报错——catch 里必须 print
- **UNUserNotificationCenter 在无 bundle 进程里崩溃**：裸 SPM 进程调用会抛 `NSInternalInconsistencyException`，必须确认有 bundle id 后才能触碰
- **AppleScript 错误要打印**：TCC 权限被拒时静默无反应，必须把错误暴露出来

## 参与贡献

见 [CONTRIBUTING.md](CONTRIBUTING.md)。要点：零警告构建、全英文、无专有名词、每版一条 CHANGELOG。

## 许可

[MIT](LICENSE)

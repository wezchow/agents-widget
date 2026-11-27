# Agents Widget

macOS 菜单栏 App：一眼看清本地 AI Agent 组织的实时状态——谁在线、谁在思考、谁给你发了消息、谁在睡觉。

适合与任何提供"席位状态 JSON 接口"的 agent 监控服务配套使用。默认对接 [Virtual Office](#virtual-office-对接) 风格的 `/api/state?compact=1` 接口。

## 功能

- **菜单栏四态图标**：💤 全员离线 / 🟢 在线发呆 / 💭 有人思考中（脉动动画）/ 📨 有未读消息（角标计数）
- **点击展开席位面板**：按团队分组的全部席位状态，每席位显示 颜色 · 名字 · 状态 · 未读计数
- **思考中动画**：三点跳动指示
- **一键打开完整版**：跳转浏览器端 3D/2.5D 场景
- **断线提示**：数据源不可达时头部显示 ⚠️ 错误
- 零第三方依赖，纯 Swift + SwiftUI（macOS 14+）

## 截图

*(TODO: 首个 release 附菜单栏截图)*

## 安装

### 从源码构建（当前推荐）

```bash
git clone https://github.com/wezchow/agents-widget.git
cd agents-widget
swift build -c release
.build/release/AgentsWidget
```

要求：macOS 14+，Xcode Command Line Tools（`xcode-select --install`）。

### Xcode 工程

本仓库当前以 Swift Package 形态发布（`swift build` 直接可用）。Xcode 工程文件按需在 Releases 提供。

## 配置

数据源与跳转地址通过 `defaults` 配置（首次启动即用默认值）：

```bash
# 数据源(席位状态 JSON 接口)
defaults write <bundle-id> endpoint "http://127.0.0.1:8787/api/state?compact=1"
# "打开完整版"按钮的跳转地址
defaults write <bundle-id> officeURL "http://127.0.0.1:8787"
```

SPM 直接运行时 bundle id 为可执行名，可用环境级配置；打包成 .app 后按 .app 的 bundle id 写。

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

- [ ] 思考中文本节选（服务端可配脱敏长度）
- [ ] 席位点击直达对应会话（Terminal/iTerm2 pane 跳转）
- [ ] Desktop Widget（WidgetKit）与 Lock Island 形态
- [ ] 状态变化通知（macOS notification：思考结束/新 DM）
- [ ] GitHub Releases 预编译 + notarize

## License

MIT

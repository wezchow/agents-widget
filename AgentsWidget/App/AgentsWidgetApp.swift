// AgentsWidget — macOS 菜单栏 App
// 数据源: 本地 Virtual Office server 的 /api/state?compact=1 (只读消费)
// v0.2: 状态变迁通知 + 面板内设置 + .app 打包 + 开机自启(SMAppService)
import SwiftUI
import UserNotifications
import ServiceManagement

// MARK: - Model

struct SeatSnapshot: Codable, Identifiable, Equatable {
    var id: String { name }
    let name: String
    let team: String
    let color: String        // hex "#rrggbb"
    let online: Bool
    let thinking: Bool
    let unreadDM: Int         // 近窗口未读 DM 数(compact 接口聚合)
}

struct StateResponse: Codable {
    let seats: [SeatSnapshot]
    let ts: Double
}

enum SeatTransition {
    case newDM(SeatSnapshot, Int)
    case thinkingStart(SeatSnapshot)
    case thinkingEnd(SeatSnapshot)
    case cameOnline(SeatSnapshot)
    case wentOffline(SeatSnapshot)
}

enum OverallState {
    case allOffline    // 💤 全员离线
    case idle          // 🟢 在线但无人思考
    case thinking      // 💭 至少一席思考中
    case hasUnread     // 📨 有未读 DM(最高优先级)
}

// MARK: - Settings store

enum SettingsStore {
    static let defaultEndpoint = "http://127.0.0.1:8787/api/state?compact=1"
    static let defaultOffice   = "http://127.0.0.1:8787"

    static var endpoint: URL {
        URL(string: UserDefaults.standard.string(forKey: "endpoint") ?? defaultEndpoint)
            ?? URL(string: defaultEndpoint)!
    }
    static var officeURL: URL {
        URL(string: UserDefaults.standard.string(forKey: "officeURL") ?? defaultOffice)
            ?? URL(string: defaultOffice)!
    }
    /// 是否以 .app bundle 形态运行(SPM 裸进程无 bundle id,通知/自启动不可用)
    static var isBundled: Bool { Bundle.main.bundleIdentifier != nil }
}

// MARK: - Notifier

final class Notifier {
    static let shared = Notifier()
    /// 延迟创建: UNUserNotificationCenter.current() 在无 bundle 的 SPM 裸进程里
    /// 会抛 NSInternalInconsistencyException(bundleProxyForCurrentProcess is nil)
    /// ——必须在 isBundled 检查通过后才能触碰(2026-11-28 崩溃实测)。
    private var center: UNUserNotificationCenter?
    private var authorized = false

    func bootstrap() {
        guard SettingsStore.isBundled else {
            print("[notify] 未打包为 .app,通知不可用(用 scripts/build-app.sh 打包)")
            return
        }
        let c = UNUserNotificationCenter.current()
        center = c
        c.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            self?.authorized = granted
            if let error { print("[notify] auth error: \(error.localizedDescription)") }
        }
    }

    func post(title: String, body: String) {
        guard authorized, let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

// MARK: - 通知节流聚合

/// 5s 窗口内合并: 1 条事件 → 单发;多条 → "💭 3 人开始工作: eva, planner, qa"。
/// 背景: 13 个高活跃 agent 每小时 1400+ 消息,逐条通知 = 通知雨。
struct PendingNotice: Hashable {
    let icon: String
    let who: String
    let what: String
    let weight: Int   // 0=DM(重要,单发) 1=工作 2=在场
}

final class NotifierAggregator {
    private var buffer: [PendingNotice] = []
    private var flushScheduled = false
    /// 冷启动静默: app 刚启动时首轮快照会把"全员上线"当变迁重放——30s 内丢非 DM 事件
    private let quietUntil = Date().addingTimeInterval(30)

    func add(_ n: PendingNotice) {
        if Date() < quietUntil && n.weight > 0 { return }
        buffer.append(n)
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.flush()
        }
    }

    private func flush() {
        flushScheduled = false
        defer { buffer.removeAll() }
        guard !buffer.isEmpty else { return }
        // 去重(同 agent 同事件可能在一个窗口内出现多次)
        var seen = Set<PendingNotice>()
        let uniq = buffer.filter { seen.insert($0).inserted }
        // DM 永远单发(最重要,不合并)
        let dms = uniq.filter { $0.weight == 0 }
        for dm in dms {
            Notifier.shared.post(title: "\(dm.icon) \(dm.who)", body: dm.what)
        }
        let rest = uniq.filter { $0.weight > 0 }
        guard !rest.isEmpty else { return }
        // 按事件类型分组聚合
        let byKind = Dictionary(grouping: rest, by: \.what)
        for (what, group) in byKind {
            if group.count == 1, let only = group.first {
                Notifier.shared.post(title: "\(only.icon) \(only.who)", body: what)
            } else {
                let names = group.prefix(4).map(\.who).joined(separator: ", ")
                let more = group.count > 4 ? " +\(group.count - 4)" : ""
                Notifier.shared.post(title: "\(group[0].icon) \(group.count) 人\(what)",
                                     body: "\(names)\(more)")
            }
        }
    }
}

// MARK: - Poller

final class SeatPoller: ObservableObject {
    @Published var agents: [AgentSnapshot] = []
    @Published var lastError: String?
    @Published var connected = false
    @Published var sourceErrors: [String: String] = [:]

    /// 状态变迁回调(主线程)——App 侧按用户设置过滤后发通知
    var onTransitions: (([SeatTransition]) -> Void)?

    private var stopped = false
    private(set) var endpoint: URL
    private var prevById: [String: AgentSnapshot] = [:]
    private var firstPoll = true

    // 源开关(设置面板绑定)
    var useVirtualOffice = true
    var useClaudeCode = true
    var useCodex = true
    var useHermes = true

    private lazy var voProvider = VirtualOfficeProvider(endpoint: endpoint)
    private lazy var ccProvider = ClaudeCodeProvider()
    private lazy var cxProvider = CodexProvider()
    private lazy var hmProvider = HermesProvider()

    init(endpoint: URL) {
        self.endpoint = endpoint
        poll()
    }

    func setEndpoint(_ url: URL) {
        endpoint = url
        voProvider = VirtualOfficeProvider(endpoint: url)
        firstPoll = true
        prevById = [:]
        poll()
    }

    /// 递归链式轮询: 完成回调里 asyncAfter 调度下一轮。
    /// 不用 Timer——SPM MenuBarExtra 进程里 Timer(Combine/Foundation)首跳后停摆(实测)。
    func start(interval: TimeInterval = 2) {
        stopped = false
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            self?.poll()
        }
    }

    func stop() { stopped = true }

    func poll() {
        // 1) 异步源先拉(virtual-office HTTP)
        var pendingAsync = useVirtualOffice
        var merged: [AgentSnapshot] = []
        var errors: [String: String] = [:]

        let finish = { [weak self] (extra: [AgentSnapshot], srcErrors: [String: String]) in
            guard let self else { return }
            merged.append(contentsOf: extra)
            errors.merge(srcErrors) { _, new in new }
            if pendingAsync {
                // 同步源此刻已并进来
                self.applySnapshot(merged, errors: errors)
            }
        }

        // 2) 同步源快照(文件/SQLite 读,毫秒级)
        if useVirtualOffice {
            let (a, e) = voProvider.snapshot()
            merged.append(contentsOf: a)
            if let e { errors[voProvider.name] = e }
            voProvider.fetch { [weak self] in
                guard let self else { return }
                // fetch 完成后重新组一次完整快照
                self.pollSync()
            }
        } else {
            pollSync()
        }
    }

    private func pollSync() {
        var merged: [AgentSnapshot] = []
        var errors: [String: String] = [:]
        if useVirtualOffice {
            let (a, e) = voProvider.snapshot()
            merged.append(contentsOf: a)
            if let e { errors[voProvider.name] = e }
        }
        if useClaudeCode {
            let (a, e) = ccProvider.snapshot()
            merged.append(contentsOf: a)
            if let e { errors[ccProvider.name] = e }
        }
        if useCodex {
            let (a, e) = cxProvider.snapshot()
            merged.append(contentsOf: a)
            if let e { errors[cxProvider.name] = e }
        }
        if useHermes {
            let (a, e) = hmProvider.snapshot()
            merged.append(contentsOf: a)
            if let e { errors[hmProvider.name] = e }
        }
        applySnapshot(merged, errors: errors)
    }

    private func applySnapshot(_ all: [AgentSnapshot], errors: [String: String]) {
        let events = detectTransitions(all)
        agents = all
        sourceErrors = errors
        connected = !errors.isEmpty || !all.isEmpty
        lastError = errors.values.first
        if !events.isEmpty { onTransitions?(events) }
        scheduleNext()
    }

    private func scheduleNext() {
        guard !stopped else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.poll()
        }
    }

    private func detectTransitions(_ newAgents: [AgentSnapshot]) -> [SeatTransition] {
        var events: [SeatTransition] = []
        let newById = Dictionary(uniqueKeysWithValues: newAgents.map { ($0.id, $0) })
        if !firstPoll {
            for s in newAgents {
                guard let p = prevById[s.id] else { continue }
                if s.unreadDM > p.unreadDM { events.append(.newDM(s.toSeat(), s.unreadDM - p.unreadDM)) }
                if s.thinking && !p.thinking { events.append(.thinkingStart(s.toSeat())) }
                if !s.thinking && p.thinking { events.append(.thinkingEnd(s.toSeat())) }
                if s.online && !p.online { events.append(.cameOnline(s.toSeat())) }
                if !s.online && p.online { events.append(.wentOffline(s.toSeat())) }
            }
        }
        firstPoll = false
        prevById = newById
        return events
    }

    var overall: OverallState {
        if agents.contains(where: { $0.unreadDM > 0 }) { return .hasUnread }
        if agents.contains(where: { $0.thinking }) { return .thinking }
        if agents.contains(where: { $0.online }) { return .idle }
        return .allOffline
    }
}

// MARK: - Views

/// 执行 agent 的点击动作: URL → 浏览器;命令 → Terminal 新窗口执行
func performAgentAction(_ agent: AgentSnapshot) {
    if let url = agent.actionURL {
        NSWorkspace.shared.open(url)
    } else if let cmd = agent.actionCommand {
        let apple = "tell application \"Terminal\" to do script \"\(cmd.replacingOccurrences(of: "\"", with: "\\\\"))\""
        let osa = NSAppleScript(source: apple)
        osa?.executeAndReturnError(nil)
    }
}

struct AgentRow: View {
    let agent: AgentSnapshot

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color(hex: agent.color) ?? .accentColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(agent.detail).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .frame(width: 148, alignment: .leading)
            if agent.unreadDM > 0 {
                Text("📨 \(agent.unreadDM)").font(.system(size: 11, weight: .bold)).foregroundStyle(.orange)
            } else if agent.thinking {
                ThinkingDots().frame(width: 26)
                Text("思考中").font(.system(size: 11)).foregroundStyle(.cyan)
            } else if agent.online {
                Text("发呆").font(.system(size: 11)).foregroundStyle(.green)
            } else {
                Text("💤").font(.system(size: 11))
            }
            Spacer(minLength: 4)
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .onHover { h in
            if h { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .onTapGesture { performAgentAction(agent) }
    }
}

struct ThinkingDots: View {
    @State private var phase = false
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { i in
                Circle().fill(.cyan).frame(width: 4, height: 4)
                    .offset(y: phase ? -3 : 1)
                    .animation(.easeInOut(duration: 0.5).repeatForever().delay(Double(i) * 0.15), value: phase)
            }
        }
        .onAppear { phase = true }
    }
}

struct StatusBarIcon: View {
    let state: OverallState
    let unread: Int
    var thinkingCount: Int = 0
    @State private var pulse = false

    var body: some View {
        switch state {
        case .allOffline: Text("💤")
        case .idle:       Image(systemName: "circle.fill").font(.system(size: 9)).foregroundStyle(.green)
        case .thinking:
            HStack(spacing: 0) {
                Text("💭").font(.system(size: 13))
                    .offset(y: pulse ? -1.5 : 1)
                    .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: pulse)
                    .onAppear { pulse = true }
                if thinkingCount > 1 {
                    Text("\(thinkingCount)").font(.system(size: 10, weight: .bold)).foregroundStyle(.cyan)
                }
            }
        case .hasUnread:
            Text("📨").font(.system(size: 13))
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Text("\(unread)").font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white).padding(2).background(Circle().fill(.red))
                            .offset(x: 8, y: -4)
                    }
                }
        }
    }
}

struct PopupView: View {
    @ObservedObject var poller: SeatPoller
    @AppStorage("srcVirtualOffice") private var srcVirtualOffice = true
    @AppStorage("srcClaudeCode") private var srcClaudeCode = true
    @AppStorage("srcCodex") private var srcCodex = true
    @AppStorage("srcHermes") private var srcHermes = true
    @AppStorage("notifyDM") private var notifyDM = true
    @AppStorage("notifyThinkingStart") private var notifyThinkingStart = false
    @AppStorage("notifyThinkingEnd") private var notifyThinkingEnd = false
    @AppStorage("notifyPresence") private var notifyPresence = false
    @State private var showSettings = false
    /// 默认 true: 打开面板时通常只关心谁在干活(31/37 hermes 僵尸不应淹没视野)
    @AppStorage("activeOnly") private var activeOnly = true
    /// 折叠状态按 team 记忆(存储为逗号串,轻量)
    @AppStorage("collapsedTeams") private var collapsedTeamsRaw = ""
    private var collapsedTeams: Set<String> {
        get { Set(collapsedTeamsRaw.split(separator: "\u{1f}").map(String.init)) }
    }
    private func toggleCollapse(_ team: String) {
        var s = collapsedTeams
        if s.contains(team) { s.remove(team) } else { s.insert(team) }
        collapsedTeamsRaw = s.joined(separator: "\u{1f}")
    }
    @State private var endpointText: String = UserDefaults.standard.string(forKey: "endpoint")
        ?? SettingsStore.defaultEndpoint
    @State private var officeText: String = UserDefaults.standard.string(forKey: "officeURL")
        ?? SettingsStore.defaultOffice
    @State private var saveNote = ""
    @State private var launchOn = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(spacing: 0) {
            // 头部总览 + 只看活动
            HStack(spacing: 8) {
                Text(summaryText).font(.system(size: 12, weight: .semibold))
                Spacer()
                if !poller.connected {
                    Text("⚠️ \(poller.lastError ?? "离线")").font(.system(size: 10)).foregroundStyle(.red)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text("只看活动").font(.system(size: 10)).foregroundStyle(.secondary)
                Toggle("", isOn: $activeOnly).toggleStyle(.switch).controlSize(.mini)
                    .labelsHidden()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            Divider()

            // 席位列表(按 team 分组,点击席位打开完整版)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(groupedTeams, id: \.0) { team, teamAgents in
                        // 分组头: 可折叠 + 活动计数
                        HStack(spacing: 4) {
                            Image(systemName: collapsedTeams.contains(team) ? "chevron.right" : "chevron.down")
                                .font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                            Text(team.uppercased()).font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary).tracking(1)
                            let busy = teamAgents.filter { $0.thinking || $0.unreadDM > 0 }.count
                            if busy > 0 {
                                Text("\(busy)").font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(.white).padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(Capsule().fill(.orange))
                            }
                            Spacer()
                            Text("\(visibleAgents(teamAgents).count)/\(teamAgents.count)")
                                .font(.system(size: 9)).foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 10).padding(.top, 6)
                        .contentShape(Rectangle())
                        .onTapGesture { toggleCollapse(team) }
                        if !collapsedTeams.contains(team) {
                            ForEach(sortedAgents(visibleAgents(teamAgents))) { agent in
                                AgentRow(agent: agent)
                            }
                        }
                    }
                }
            }
            .frame(height: 320)

            Divider()

            // 设置区
            VStack(alignment: .leading, spacing: 4) {
                DisclosureGroup("设置", isExpanded: $showSettings) {
                    VStack(alignment: .leading, spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("数据源 (compact JSON)").font(.system(size: 10)).foregroundStyle(.secondary)
                            HStack {
                                TextField("", text: $endpointText).font(.system(size: 10, design: .monospaced))
                                    .textFieldStyle(.roundedBorder)
                                Button("保存") { save() }.font(.system(size: 10))
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("完整版 URL").font(.system(size: 10)).foregroundStyle(.secondary)
                            HStack {
                                TextField("", text: $officeText).font(.system(size: 10, design: .monospaced))
                                    .textFieldStyle(.roundedBorder)
                                Button("保存") { save() }.font(.system(size: 10))
                            }
                        }
                        Divider()
                        Text("数据源").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                        Toggle("Virtual Office (HTTP)", isOn: $srcVirtualOffice).font(.system(size: 11))
                            .onChange(of: srcVirtualOffice) { _, on in poller.useVirtualOffice = on }
                        Toggle("Claude Code (本地)", isOn: $srcClaudeCode).font(.system(size: 11))
                            .onChange(of: srcClaudeCode) { _, on in poller.useClaudeCode = on }
                        Toggle("Codex (本地)", isOn: $srcCodex).font(.system(size: 11))
                            .onChange(of: srcCodex) { _, on in poller.useCodex = on }
                        Toggle("Hermes (本地)", isOn: $srcHermes).font(.system(size: 11))
                            .onChange(of: srcHermes) { _, on in poller.useHermes = on }
                        Divider()
                        Toggle("通知: 新消息", isOn: $notifyDM).font(.system(size: 11))
                        Toggle("通知: 开始思考", isOn: $notifyThinkingStart).font(.system(size: 11))
                        Toggle("通知: 思考结束", isOn: $notifyThinkingEnd).font(.system(size: 11))
                        Toggle("通知: 上下线", isOn: $notifyPresence).font(.system(size: 11))
                        if SettingsStore.isBundled {
                            Divider()
                            Toggle("开机自启", isOn: $launchOn).font(.system(size: 11))
                                .onChange(of: launchOn) { _, on in setAutoLaunch(on) }
                        } else {
                            Text("SPM 裸进程: 通知/自启不可用 — 用 scripts/build-app.sh 打包为 .app").font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        if !saveNote.isEmpty {
                            Text(saveNote).font(.system(size: 10)).foregroundStyle(saveNote.hasPrefix("已") ? .green : .orange)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.system(size: 11))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            Divider()

            HStack {
                Button("打开虚拟办公室") { NSWorkspace.shared.open(SettingsStore.officeURL) }
                Spacer()
                Button("立即刷新") { poller.poll() }.keyboardShortcut("r")
                Text("·").foregroundStyle(.secondary)
                Button("退出") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
            .padding(8)
        }
        .frame(width: 460)
        .buttonStyle(.borderless)
    }

    private func save() {
        guard let u = URL(string: endpointText), u.scheme != nil else {
            saveNote = "endpoint 无效"; return
        }
        UserDefaults.standard.set(endpointText, forKey: "endpoint")
        poller.setEndpoint(u)
        guard let o = URL(string: officeText), o.scheme != nil else {
            saveNote = "officeURL 无效"; return
        }
        UserDefaults.standard.set(officeText, forKey: "officeURL")
        saveNote = "已保存 \(Date().formatted(.dateTime.hour().minute().second()))"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { saveNote = "" }
    }

    private func setAutoLaunch(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            saveNote = "自启设置失败: \(error.localizedDescription)"
            launchOn = SMAppService.mainApp.status == .enabled
        }
    }

    var summaryText: String {
        let online = poller.agents.filter(\.online).count
        let thinking = poller.agents.filter(\.thinking).count
        let unread = poller.agents.reduce(0) { $0 + $1.unreadDM }
        return "在线 \(online) · 思考中 \(thinking) · 未读 \(unread)"
    }

    /// 组内排序: 思考中 > 未读 > 在线发呆 > 离线
    private func sortedAgents(_ all: [AgentSnapshot]) -> [AgentSnapshot] {
        all.sorted { a, b in
            func rank(_ x: AgentSnapshot) -> Int {
                if x.thinking { return 0 }
                if x.unreadDM > 0 { return 1 }
                if x.online { return 2 }
                return 3
            }
            let (ra, rb) = (rank(a), rank(b))
            return ra == rb ? a.name < b.name : ra < rb
        }
    }

    /// activeOnly 模式: 只显示 思考中 或 有未读 的 agent
    private func visibleAgents(_ all: [AgentSnapshot]) -> [AgentSnapshot] {
        guard activeOnly else { return all }
        return all.filter { $0.thinking || $0.unreadDM > 0 }
    }

    var groupedTeams: [(String, [AgentSnapshot])] {
        Dictionary(grouping: poller.agents, by: \.team)
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }
}

// MARK: - App

@main
struct AgentsWidgetApp: App {
    @StateObject private var poller: SeatPoller

    init() {
        let p = SeatPoller(endpoint: SettingsStore.endpoint)
        _poller = StateObject(wrappedValue: p)
        // 变迁 → 通知(节流聚合: 同一 5s 窗口内的事件合并成一条,防通知雨)
        let d = UserDefaults.standard
        let agg = NotifierAggregator()
        p.onTransitions = { events in
            for e in events {
                switch e {
                case .newDM(let s, let n):
                    if d.object(forKey: "notifyDM") as? Bool ?? true {
                        agg.add(.init(icon: "📨", who: s.name, what: "\(n) 条新消息", weight: 0))
                    }
                case .thinkingStart(let s):
                    if d.object(forKey: "notifyThinkingStart") as? Bool ?? false {
                        agg.add(.init(icon: "💭", who: s.name, what: "开始工作", weight: 1))
                    }
                case .thinkingEnd(let s):
                    if d.object(forKey: "notifyThinkingEnd") as? Bool ?? false {
                        agg.add(.init(icon: "✅", who: s.name, what: "完成", weight: 1))
                    }
                case .cameOnline(let s):
                    if d.object(forKey: "notifyPresence") as? Bool ?? false {
                        agg.add(.init(icon: "🟢", who: s.name, what: "上线", weight: 2))
                    }
                case .wentOffline(let s):
                    if d.object(forKey: "notifyPresence") as? Bool ?? false {
                        agg.add(.init(icon: "💤", who: s.name, what: "离线", weight: 2))
                    }
                }
            }
        }
        p.start()
        Notifier.shared.bootstrap()
    }

    var body: some Scene {
        MenuBarExtra {
            PopupView(poller: poller)
        } label: {
            StatusBarIcon(state: poller.overall,
                         unread: poller.agents.reduce(0) { $0 + $1.unreadDM },
                         thinkingCount: poller.agents.filter(\.thinking).count)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}

extension Color {
    init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(.sRGB,
                  red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}

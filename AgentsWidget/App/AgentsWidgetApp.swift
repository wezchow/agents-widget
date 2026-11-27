// AgentsWidget — macOS 菜单栏 App
// 数据源: 本地 Virtual Office server 的 /api/state (只读消费,零新数据面)
// 形态: MenuBarExtra — 四态总览 + 18 席位明细 + 点击跳浏览器完整版
import SwiftUI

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

enum OverallState {
    case allOffline    // 💤 全员离线
    case idle          // 🟢 在线但无人思考
    case thinking      // 💭 至少一席思考中
    case hasUnread     // 📨 有未读 DM(最高优先级)
}

// MARK: - Poller

final class SeatPoller: ObservableObject {
    @Published var seats: [SeatSnapshot] = []
    @Published var lastError: String?
    @Published var connected = false

    private var stopped = false
    private var pending: URLSessionDataTask?
    private(set) var endpoint: URL

    init(endpoint: URL) {
        self.endpoint = endpoint
        poll()  // init 即拉一次——不依赖外部 start 调用时机
    }

    /// 递归链式轮询: 每次请求完成/失败后 dispatch async 延时再发下一个。
    /// 不依赖 Timer/RunLoop.main 的持续运转——SPM 无窗口 AppKit 进程里
    /// Timer(Combine 和 Foundation 两种)都会在首跳后停摆(实测),
    /// 而 URLSession 回调链持续可用(mbtest 对照 + 本方案实测)。
    func start(interval: TimeInterval = 2) {
        stopped = false
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            self?.poll()
        }
    }

    func stop() { stopped = true; pending?.cancel(); pending = nil }

    func poll() {
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 3
        let task = URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                if let err {
                    self.connected = false
                    self.lastError = err.localizedDescription
                    self.scheduleNext()
                    return
                }
                guard (resp as? HTTPURLResponse)?.statusCode == 200, let data else {
                    self.connected = false
                    self.lastError = "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)"
                    self.scheduleNext()
                    return
                }
                do {
                    let decoded = try JSONDecoder().decode(StateResponse.self, from: data)
                    self.seats = decoded.seats
                    self.connected = true
                    self.lastError = nil
                } catch {
                    self.connected = false
                    self.lastError = "decode: \(error.localizedDescription)"
                }
                self.scheduleNext()
            }
        }
        pending = task
        task.resume()
    }

    private func scheduleNext() {
        guard !stopped else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.poll()
        }
    }

    var overall: OverallState {
        if seats.contains(where: { $0.unreadDM > 0 }) { return .hasUnread }
        if seats.contains(where: { $0.thinking }) { return .thinking }
        if seats.contains(where: { $0.online }) { return .idle }
        return .allOffline
    }
}

// MARK: - Views

struct SeatRow: View {
    let seat: SeatSnapshot

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color(hex: seat.color) ?? .accentColor)
                .frame(width: 8, height: 8)
            Text(seat.name).font(.system(size: 12, weight: .medium)).frame(width: 110, alignment: .leading)
            // 状态
            if seat.unreadDM > 0 {
                Text("📨 \(seat.unreadDM)").font(.system(size: 11, weight: .bold)).foregroundStyle(.orange)
            } else if seat.thinking {
                ThinkingDots().frame(width: 26)
                Text("思考中").font(.system(size: 11)).foregroundStyle(.cyan)
            } else if seat.online {
                Text("发呆").font(.system(size: 11)).foregroundStyle(.green)
            } else {
                Text("💤").font(.system(size: 11))
            }
            Spacer(minLength: 4)
        }
        .padding(.vertical, 1)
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
    @State private var pulse = false

    var body: some View {
        switch state {
        case .allOffline: Text("💤")
        case .idle:       Image(systemName: "circle.fill").font(.system(size: 9)).foregroundStyle(.green)
        case .thinking:
            Text("💭").font(.system(size: 13))
                .offset(y: pulse ? -1.5 : 1)
                .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: pulse)
                .onAppear { pulse = true }
        case .hasUnread:
            ZStack {
                Text("📨").font(.system(size: 13))
            }.overlay(alignment: .topTrailing) {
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
    let officeURL: URL

    var body: some View {
        VStack(spacing: 0) {
            // 头部: 总览
            HStack {
                Text(summaryText).font(.system(size: 12, weight: .semibold))
                Spacer()
                if !poller.connected {
                    Text("⚠️ \(poller.lastError ?? "离线")").font(.system(size: 10)).foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            Divider()

            // 席位列表(按 team 分组)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2, pinnedViews: []) {
                    ForEach(groupedTeams, id: \.0) { team, teamSeats in
                        HStack {
                            Text(team.uppercased()).font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.secondary).tracking(1)
                            Divider().frame(maxWidth: .infinity)
                        }.padding(.horizontal, 10).padding(.top, 6)
                        ForEach(teamSeats) { SeatRow(seat: $0) }
                    }
                }
            }
            .frame(height: 420)

            Divider()
            // 底部操作
            HStack {
                Button("打开虚拟办公室") { NSWorkspace.shared.open(officeURL) }
                Spacer()
                Text("⌘R 刷新").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .padding(8)
        }
        .frame(width: 460)
        .buttonStyle(.borderless)
    }

    var summaryText: String {
        let online = poller.seats.filter(\.online).count
        let thinking = poller.seats.filter(\.thinking).count
        let unread = poller.seats.reduce(0) { $0 + $1.unreadDM }
        return "在线 \(online) · 思考中 \(thinking) · 未读 \(unread)"
    }

    var groupedTeams: [(String, [SeatSnapshot])] {
        Dictionary(grouping: poller.seats, by: \.team)
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }
}

// MARK: - App

@main
struct AgentsWidgetApp: App {
    @StateObject private var poller: SeatPoller
    private let officeURL: URL

    init() {
        let defaults = UserDefaults.standard
        let endpointStr = defaults.string(forKey: "endpoint")
            ?? "http://127.0.0.1:8787/api/state?compact=1"
        let url = URL(string: endpointStr) ?? URL(string: "http://127.0.0.1:8787/api/state")!
        _poller = StateObject(wrappedValue: SeatPoller(endpoint: url))
        officeURL = URL(string: defaults.string(forKey: "officeURL") ?? "http://127.0.0.1:8787")!
        // SPM executable 无 NSApplication 生命周期钩子可用——立即启动轮询
        _poller.wrappedValue.start()  // init 已 poll;start 只挂 timer
    }

    var body: some Scene {
        MenuBarExtra {
            PopupView(poller: poller, officeURL: officeURL)
            Divider()
            Button("退出") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
        } label: {
            StatusBarIcon(state: poller.overall, unread: poller.seats.reduce(0) { $0 + $1.unreadDM })
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(replacing: .newItem) {} // 去掉无关菜单
            CommandMenu("Widget") {
                Button("立即刷新") { poller.poll() }
                    .keyboardShortcut("r")
            }
        }
    }

    // app 启动时开始轮询
    private func onAppear() {}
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

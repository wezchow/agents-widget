// Providers.swift — 多 agent 数据源适配层 (v0.3)
// 统一模型 AgentSnapshot; 内置 providers:
//   VirtualOfficeProvider  — HTTP compact 接口(原 v0.2 数据面)
//   ClaudeCodeProvider     — ~/.claude/sessions/*.json (pid 存活 = online, status=busy = thinking)
//   CodexProvider          — ~/.codex/sessions/**/rollout-*.jsonl (文件 mtime < N 分钟 = 活动)
//   HermesProvider         — ~/.hermes/profiles/*/state.db (session_turn_leases 有效租约 = thinking)
// 自定义源: 实现 Provider 协议即可(编译型); 运行时可选源走 VirtualOffice 兼容契约(HTTP)。

import Foundation
import SQLite3

// MARK: - 统一模型

struct AgentSnapshot: Identifiable, Equatable {
    var id: String { "\(source):\(name)" }
    let source: String      // claude-code / codex / hermes / virtual-office ...
    let name: String        // 显示名(项目名/席位名/profile 名)
    let team: String        // 分组
    let color: String
    let online: Bool
    let thinking: Bool
    let unreadDM: Int
    let detail: String      // 一行补充信息(cwd / session id 尾部等)
    /// 点击动作: URL(用浏览器开) 或 shell 命令(用 Terminal 跑);nil = 无动作
    let actionURL: URL?
    let actionCommand: String?

    func toSeat() -> SeatSnapshot {
        SeatSnapshot(name: name, team: team, color: color,
                     online: online, thinking: thinking, unreadDM: unreadDM)
    }
}

// MARK: - Provider 协议

/// 一个数据源: 快照一次,返回该源的全部 agent 状态。
/// 实现要求: 只读;快照内部失败返回空数组并给 error(不中断其他源)。
protocol Provider {
    var name: String { get }
    func snapshot() -> (agents: [AgentSnapshot], error: String?)
}

// MARK: - Claude Code (本地文件)

/// ~/.claude/sessions/<pid>.json — 每个文件一个活跃进程:
/// pid 存活 = online;status == "busy" = thinking;cwd 尾段做显示名。
final class ClaudeCodeProvider: Provider {
    let name = "claude-code"
    private let dir: String

    init(dir: String? = nil) {
        self.dir = dir ?? NSHomeDirectory() + "/.claude/sessions"
    }

    /// kill 0 + sysctl 进程起始时间比对(秒级,足够防复用)
    static func pidAlive(_ pid: pid_t, startedAtMs: Int64) -> Bool {
        guard kill(pid, 0) == 0 || errno != ESRCH else { return false }
        guard startedAtMs > 0 else { return true }
        var info = proc_bsdinfo()
        var size = MemoryLayout<proc_bsdinfo>.size
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        guard result == size else { return false }
        let procStartSec = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
        let fileStartSec = Double(startedAtMs) / 1000.0
        // 进程实际启动时间与记录起始差 < 5s 视为同一进程
        return abs(procStartSec - fileStartSec) < 5
    }

    func snapshot() -> (agents: [AgentSnapshot], error: String?) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir) else {
            return (agents: [], error: "no \(dir) — Claude Code 未安装或无活跃会话")
        }
        var out: [AgentSnapshot] = []
        for f in files where f.hasSuffix(".json") {
            let p = dir + "/" + f
            guard let data = fm.contents(atPath: p),
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = (j["pid"] as? NSNumber)?.intValue,
                  let cwd = j["cwd"] as? String else { continue }
            let startedMs = (j["startedAt"] as? NSNumber)?.int64Value ?? 0
            let started = startedMs
            // pid 存活检测 + 复用防护: kill 0 只证明 pid 存在;
            // 配合 sysctl 的 start time 与文件记录的 startedAt 比对,防 pid 复用误报
            let alive = Self.pidAlive(pid_t(pid), startedAtMs: startedMs)
            let status = j["status"] as? String ?? "idle"
            let proj = URL(fileURLWithPath: cwd).lastPathComponent
            let ageMin = max(0, (Int64(Date().timeIntervalSince1970 * 1000) - started) / 60000)
            out.append(AgentSnapshot(
                source: name, name: proj, team: "claude-code", color: "#d97706",
                online: alive, thinking: alive && status == "busy",
                unreadDM: 0,
                detail: status == "busy" ? "处理中 · \(ageMin)m" : (alive ? "idle · \(ageMin)m" : "进程已退出"),
                actionURL: nil,
                actionCommand: "cd \(shellEscape(cwd)) && claude --resume \(j["sessionId"] as? String ?? "")"))
        }
        out.sort { $0.name < $1.name }
        return (agents: out, error: nil)
    }
}

// MARK: - Codex (本地 rollout 文件)

/// ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl — 文件近期有更新 = 有活动进程。
/// Codex 无 per-session status 文件,mtime 热度即 "thinking" 的近似(诚实标注)。
final class CodexProvider: Provider {
    let name = "codex"
    private let root: String
    private let hotWindow: TimeInterval   // mtime 距今 < hotWindow = thinking

    init(root: String? = nil, hotWindow: TimeInterval = 120) {
        self.root = root ?? NSHomeDirectory() + "/.codex/sessions"
        self.hotWindow = hotWindow
    }

    func snapshot() -> (agents: [AgentSnapshot], error: String?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root) else {
            return (agents: [], error: "no \(root) — Codex CLI 未安装")
        }
        // 只扫最近 3 天的目录(YYYY/MM/DD),全扫太慢
        var out: [AgentSnapshot] = []
        let cal = Calendar.current
        for dayOffset in 0..<3 {
            let d = cal.date(byAdding: .day, value: -dayOffset, to: Date())!
            let dayDir = root + "/" + d.formatted(.dateTime.year())
                + "/" + d.formatted(.dateTime.month(.twoDigits))
                + "/" + d.formatted(.dateTime.day(.twoDigits))
            guard let files = try? fm.contentsOfDirectory(atPath: dayDir) else { continue }
            for f in files where f.hasPrefix("rollout-") && f.hasSuffix(".jsonl") {
                let p = dayDir + "/" + f
                let attrs = try? fm.attributesOfItem(atPath: p)
                guard let mtime = (attrs?[.modificationDate] as? Date) else { continue }
                let age = Date().timeIntervalSince(mtime)
                let sid = f.replacingOccurrences(of: "rollout-", with: "")
                    .replacingOccurrences(of: ".jsonl", with: "")
                out.append(AgentSnapshot(
                    source: name, name: String(sid.suffix(8)), team: "codex", color: "#10a37f",
                    online: age < 3600 * 6,       // 6h 内碰过 = 会话存在
                    thinking: age < hotWindow,    // 2 分钟内还在写 = 正在跑
                    unreadDM: 0,
                    detail: "\(sid.prefix(12))… · \(Int(age))s 前活动",
                    actionURL: nil, actionCommand: nil))
            }
        }
        out.sort { $0.name < $1.name }
        return (agents: out, error: nil)
    }
}

// MARK: - Hermes (state.db 只读)

/// ~/.hermes/profiles/<name>/state.db — session_turn_leases 有未过期租约 = thinking;
/// sessions 表有 ended_at IS NULL 的会话 + ps 无该 profile 进程 = online(发呆)。
final class HermesProvider: Provider {
    let name = "hermes"
    private let profilesRoot: String
    private let profileNames: [String]?   // nil = 全部

    init(profilesRoot: String? = nil, profileNames: [String]? = nil) {
        self.profilesRoot = profilesRoot ?? NSHomeDirectory() + "/.hermes/profiles"
        self.profileNames = profileNames
    }

    func snapshot() -> (agents: [AgentSnapshot], error: String?) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(atPath: profilesRoot) else {
            return (agents: [], error: "no \(profilesRoot) — Hermes 未安装")
        }
        var out: [AgentSnapshot] = []
        let now = Date().timeIntervalSince1970
        for d in dirs.sorted() {
            if let allow = profileNames, !allow.contains(d) { continue }
            let db = profilesRoot + "/" + d + "/state.db"
            // 性能: state.db 5 分钟内没被写过就跳过(会话写入会更新它)。
            // 37 个 profile 全开 SQLite 每轮 17% CPU 峰值,过滤后可忽略。
            if let attrs = try? fm.attributesOfItem(atPath: db),
               let mtime = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(mtime) > 300 { continue }
            var dbp: OpaquePointer?
            guard sqlite3_open_v2(db, &dbp, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let dbp else { continue }
            defer { sqlite3_close(dbp) }
            var stmt: OpaquePointer?

            // 活跃会话聚合: 最近活动的会话给 title/时间(僵尸治理——纯 open session 不算在线)
            // online = 有未过期租约 或 最近 30 分钟内有活动
            var active = 0
            var leaseCount = 0
            var lastTitle: String?
            var lastActivity: Double = 0
            var lastMsgCount = 0
            var lastSessionId = ""
            if sqlite3_prepare_v2(dbp, """
                SELECT count(*), MAX(last_activity_at) FROM sessions
                WHERE ended_at IS NULL AND archived = 0 AND hidden = 0
                """, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
                active = Int(sqlite3_column_int64(stmt, 0))
                lastActivity = sqlite3_column_double(stmt, 1)
            }
            sqlite3_finalize(stmt)
            guard active > 0 else { continue }
            if sqlite3_prepare_v2(dbp, "SELECT count(*) FROM session_turn_leases WHERE expires_at > ?", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_double(stmt, 1, now)
                if sqlite3_step(stmt) == SQLITE_ROW { leaseCount = Int(sqlite3_column_int64(stmt, 0)) }
            }
            sqlite3_finalize(stmt)
            // 最近活动会话的 title + activity description(直接回答"在干嘛")
            var lastDesc = ""
            var lastCwd = ""
            if sqlite3_prepare_v2(dbp, """
                SELECT title, last_activity_at, message_count, last_activity_description, cwd, id
                FROM sessions
                WHERE ended_at IS NULL AND archived = 0 AND hidden = 0 AND last_activity_at IS NOT NULL
                ORDER BY last_activity_at DESC LIMIT 1
                """, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
                if let t = sqlite3_column_text(stmt, 0) { lastTitle = String(cString: t) }
                lastActivity = sqlite3_column_double(stmt, 1)
                lastMsgCount = Int(sqlite3_column_int64(stmt, 2))
                if let x = sqlite3_column_text(stmt, 3) { lastDesc = String(cString: x) }
                if let x = sqlite3_column_text(stmt, 4) { lastCwd = String(cString: x) }
                if let x = sqlite3_column_text(stmt, 5) { lastSessionId = String(cString: x) }
            }
            sqlite3_finalize(stmt)

            let online = leaseCount > 0 || (lastActivity > 0 && now - lastActivity < 1800)
            let ageMin = lastActivity > 0 ? Int((now - lastActivity) / 60) : -1
            // detail: title · activity描述(思考中优先展示在干嘛) · 年龄
            var detail = ""
            if !lastDesc.isEmpty { detail += "\(lastDesc) · " }
            else if let t = lastTitle, !t.isEmpty { detail += "\(t.prefix(24)) · " }
            if ageMin >= 0 { detail += ageMin < 1 ? "刚刚" : "\(ageMin)m 前" }
            if leaseCount == 0 && detail.isEmpty { detail = "\(active) 会话" }
            // 点击: 跳到该会话的工作目录(resume 需要交互式终端,先给最稳的定位)
            let cmd = lastCwd.isEmpty ? nil : "cd \(shellEscape(lastCwd))"
            out.append(AgentSnapshot(
                source: name, name: d, team: "hermes", color: "#3b82f6",
                online: online, thinking: leaseCount > 0,
                unreadDM: 0,
                detail: detail,
                actionURL: nil, actionCommand: cmd))
        }
        return (agents: out, error: nil)
    }
}

// MARK: - Virtual Office (HTTP compact,原 v0.2 数据面)

final class VirtualOfficeProvider: Provider {
    let name = "virtual-office"
    private let endpoint: URL
    private var lastSeats: [SeatSnapshot] = []
    private var lastError: String?

    init(endpoint: URL) { self.endpoint = endpoint }

    /// HTTP 是异步的,协议是同步快照——这里返回上次缓存;轮询循环里先调 fetch 再 snapshot。
    func snapshot() -> (agents: [AgentSnapshot], error: String?) {
        let agents = lastSeats.map { s in
            AgentSnapshot(source: name, name: s.name, team: s.team, color: s.color,
                          online: s.online, thinking: s.thinking, unreadDM: s.unreadDM,
                          detail: s.team,
                          actionURL: SettingsStore.officeURL, actionCommand: nil)
        }
        return (agents: agents, error: lastError)
    }

    func fetch(completion: @escaping () -> Void) {
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 3
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                if let err { self.lastError = err.localizedDescription }
                else if (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                        let decoded = try? JSONDecoder().decode(StateResponse.self, from: data) {
                    self.lastSeats = decoded.seats
                    self.lastError = nil
                } else { self.lastError = "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)" }
                completion()
            }
        }.resume()
    }
}


func shellEscape(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

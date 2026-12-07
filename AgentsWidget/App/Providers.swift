// Providers.swift — multi-agent data source adapters
// Unified model AgentSnapshot; built-in providers:
//   VirtualOfficeProvider  — HTTP compact endpoint (the original data plane)
//   ClaudeCodeProvider     — ~/.claude/sessions/*.json (pid alive = online, status=busy = thinking)
//   CodexProvider          — ~/.codex/sessions/**/rollout-*.jsonl (file mtime < N minutes = active)
//   HermesProvider         — ~/.hermes/profiles/*/state.db (live session_turn_leases = thinking)
// Custom sources: implement the Provider protocol (compile-time); runtime-pluggable
// sources can use the Virtual Office-compatible contract over HTTP.

import Foundation
import SQLite3

// MARK: - Unified model

struct AgentSnapshot: Identifiable, Equatable {
    /// Stable per-session identity (source + session id). NOT the display
    /// name: two sessions in same-named directories must stay distinct rows —
    /// a name-derived id once made two rows collide inside the transition
    /// detector and crashed the app (SIGTRAP, v0.1.10).
    let id: String
    let source: String      // claude-code / codex / hermes / virtual-office ...
    let name: String        // display name (project / seat / profile name)
    let team: String        // grouping
    let color: String
    let online: Bool
    let thinking: Bool
    let unreadDM: Int
    /// Codex Micro color semantics: amber — the agent is blocked waiting on a
    /// human decision/input. Highest urgency, above "done".
    var needsYou: Bool
    /// Rust — thinking but producing nothing for 5+ minutes ("is it stuck?"
    /// anxiety, the #1 unmet pain in the competitive research). Data-driven
    /// per source: hermes refreshes last_activity_at continuously while a
    /// turn runs (verified: ages 3-59s on live leases), so staleness under a
    /// held lease is a genuine stall; codex task_started with a stale rollout
    /// mtime is a hung turn. Claude Code is excluded: its sessions.json is
    /// only rewritten on status CHANGE, so mtime staleness is normal there.
    var mayBeStuck = false
    let detail: String      // one-line extra info (cwd / session id tail / activity)
    /// Click action: URL (opens in browser) or shell command (runs in Terminal); nil = none
    let actionURL: URL?
    let actionCommand: String?
    /// TTY of the agent's live TUI (e.g. "ttys020") — when present, clicking
    /// focuses the ALREADY-OPEN terminal tab instead of spawning a new one.
    let focusTTY: String?
    /// Session id for copy-to-clipboard and resume (nil when not applicable)
    let sessionId: String?
    /// Working directory for reveal-in-Finder (nil when unknown)
    let workingDir: String?
    /// Context water level: tokens of the live session's last api prompt and
    /// the model's window size. window == 0 → level unknown, UI hides it.
    var contextTokens: Int = 0
    var contextWindowTokens: Int = 0

    func toSeat() -> SeatSnapshot {
        SeatSnapshot(name: name, team: team, color: color,
                     online: online, thinking: thinking, unreadDM: unreadDM)
    }
}

// MARK: - Provider protocol

/// One data source: take a snapshot, return all agent states for this source.
/// Implementation requirements: read-only; on internal failure return an empty
/// array plus an error (never break the other sources).
protocol Provider {
    var name: String { get }
    func snapshot() -> (agents: [AgentSnapshot], error: String?)
}

// MARK: - Claude Code (local files)

/// ~/.claude/sessions/<pid>.json — one file per live process:
/// pid alive = online; status == "busy" = thinking; cwd tail as display name.
final class ClaudeCodeProvider: Provider {
    let name = "claude-code"
    private let dir: String

    init(dir: String? = nil) {
        self.dir = dir ?? NSHomeDirectory() + "/.claude/sessions"
    }

    /// kill 0 + sysctl start-time comparison (second resolution, enough to catch reuse)
    static func pidAlive(_ pid: pid_t, startedAtMs: Int64) -> Bool {
        guard kill(pid, 0) == 0 || errno != ESRCH else { return false }
        guard startedAtMs > 0 else { return true }
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        let result = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
        guard result == size else { return false }
        let procStartSec = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
        let fileStartSec = Double(startedAtMs) / 1000.0
        // Treat as the same process when actual start time is within 5s of the recorded one
        return abs(procStartSec - fileStartSec) < 5
    }

    func snapshot() -> (agents: [AgentSnapshot], error: String?) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir) else {
            return (agents: [], error: "no \(dir) — Claude Code not installed or no live session")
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
            // Liveness + pid-reuse guard: kill 0 only proves the pid exists;
            // cross-check the sysctl start time against the file's startedAt
            let alive = Self.pidAlive(pid_t(pid), startedAtMs: startedMs)
            let status = j["status"] as? String ?? "idle"
            let proj = URL(fileURLWithPath: cwd).lastPathComponent
            let ageMin = max(0, (Int64(Date().timeIntervalSince1970 * 1000) - started) / 60000)
            // Identity: the claude session UUID (stable across resumes);
            // fall back to the session file name, which is per-process and
            // unique — never the display name (cwd tail), which collides when
            // two agents run in same-named directories.
            let sessionKey = (j["sessionId"] as? String) ?? String(f.dropLast(".json".count))
            out.append(AgentSnapshot(
                id: name + ":" + sessionKey,
                source: name, name: proj, team: "claude-code", color: "#d97706",
                online: alive, thinking: alive && status == "busy",
                unreadDM: 0, needsYou: alive && status == "waiting",
                detail: status == "busy" ? "busy · \(ageMin)m"
                      : status == "waiting" ? "waiting for input · \(ageMin)m"
                      : (alive ? "idle · \(ageMin)m" : "process exited"),
                actionURL: nil,
                actionCommand: "cd \(shellEscape(cwd)) && claude --resume \(j["sessionId"] as? String ?? "")",
                focusTTY: HermesProvider.ttyName(pid: pid_t(pid)),
                sessionId: j["sessionId"] as? String, workingDir: cwd))
        }
        out.sort { $0.name < $1.name }
        return (agents: out, error: nil)
    }
}

// MARK: - Codex (local rollout files)

/// ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl — recent file updates = active process.
/// Turn state comes from the rollout tail's last lifecycle event (v0.1.19):
/// task_complete = waiting on you (amber), task_started = running,
/// turn_aborted = user-interrupted (never amber). mtime heat remains the
/// fallback for "thinking" when the tail has no lifecycle event.
final class CodexProvider: Provider {
    /// Read a rollout's session_meta line for cwd/originator/session_id (the
    /// meta record is the first line of the JSONL; 64KB of head covers it).
    static func rolloutMeta(path: String) -> (cwd: String?, originator: String?, sessionId: String?) {
        guard let h = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return (nil, nil, nil) }
        defer { try? h.close() }
        let head = (try? h.read(upToCount: 65536)) ?? Data()
        guard let text = String(data: head, encoding: .utf8),
              let firstLine = text.split(separator: "\n").first,
              let obj = try? JSONSerialization.jsonObject(with: Data(firstLine.utf8)) as? [String: Any] else {
            return (nil, nil, nil)
        }
        let payload = (obj["payload"] as? [String: Any]) ?? obj
        let cwd = payload["cwd"] as? String
        let originator = payload["originator"] as? String
        let sessionId = payload["session_id"] as? String
        return (cwd, originator, sessionId)
    }

    /// Darwin symlinks its system roots: /tmp -> /private/tmp and
    /// /var -> /private/var. A rollout's cwd is recorded in whichever shape
    /// the launcher used — interactive shells hand codex the literal form,
    /// probe harnesses and some APIs hand it the resolved form.
    /// Normalize to the resolved shape (purely lexical: sandbox dirs are
    /// often deleted while the rollout is still within the display window,
    /// so filesystem resolution like realpath() would fail there).
    static func darwinResolvedPath(_ p: String) -> String {
        if p == "/tmp" || p.hasPrefix("/tmp/") { return "/private" + p }
        if p == "/var" || p.hasPrefix("/var/") { return "/private" + p }
        return p
    }

    /// Test sandboxes: temp dirs and test-runner workspaces produce rollouts
    /// that are not user sessions. The cwd is normalized to its symlink-
    /// resolved shape first, so both the literal form (/tmp/...) and the
    /// resolved form (/private/tmp/...) of a sandbox are caught.
    static func isTestSandbox(cwd: String?, originator: String?) -> Bool {
        if let cwd {
            let resolved = Self.darwinResolvedPath(cwd)
            let sandboxRoots = ["/private/tmp", "/private/var/folders"]
            if sandboxRoots.contains(where: { resolved == $0 || resolved.hasPrefix($0 + "/") }) {
                return true
            }
            if cwd.contains("Test") && cwd.contains("/001/") { return true }  // swift-test pools
        }
        return false
    }

    /// Last turn-lifecycle event in a rollout's tail. Codex appends one
    /// event_msg per turn boundary; the LAST one in the file says where the
    /// ball is:
    ///   task_complete — the turn ended, ball in the user's court (amber)
    ///   task_started  — a turn is running
    ///   turn_aborted  — the user killed the turn (deliberately never amber:
    ///                   they interrupted it, they already know)
    /// nil = no lifecycle event in the tail window (e.g. one giant line) —
    /// callers fall back to mtime heat only.
    /// The tail only changes when the file changes, so results are cached by
    /// (path, mtime): the poller runs every 2s and must not re-read megabyte
    /// tails for idle sessions.
    private static var turnCache: [String: (mtime: Date, state: String?)] = [:]

    static func rolloutTurnState(path: String, mtime: Date) -> String? {
        if let c = turnCache[path], c.mtime == mtime { return c.state }
        let state = rolloutTurnStateUncached(path: path)
        // Bound the cache cheaply: sessions leave the 3-day scan window at
        // human speed, and stale entries are rebuilt on first sight anyway.
        if turnCache.count > 128 { turnCache.removeAll() }
        turnCache[path] = (mtime, state)
        return state
    }

    private static func rolloutTurnStateUncached(path: String) -> String? {
        guard let h = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return nil }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        let window: UInt64 = 262144   // 256KB tail: covers every real rollout
        let start = size > window ? size - window : 0
        // seekToEnd() leaves the offset AT EOF — always seek back to the
        // window start, including the start == 0 case (small files).
        try? h.seek(toOffset: start)
        guard let data = (try? h.read(upToCount: Int(min(window, size)))) ?? (try? h.readToEnd()),
              let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.split(separator: "\n")
        if start > 0 { lines.removeFirst() }   // first line is partial — drop it
        for line in lines.reversed() {
            // A partially-written final line fails to parse — skip and keep
            // scanning backwards for the last turn boundary.
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  obj["type"] as? String == "event_msg",
                  let t = (obj["payload"] as? [String: Any])?["type"] as? String,
                  t == "task_started" || t == "task_complete" || t == "turn_aborted" else { continue }
            return t
        }
        return nil
    }


    let name = "codex"
    private let root: String
    private let hotWindow: TimeInterval      // mtime within hotWindow = thinking
    private let needsYouWindow: TimeInterval // task_complete older than this decays out of amber

    init(root: String? = nil, hotWindow: TimeInterval = 120, needsYouWindow: TimeInterval = 2 * 3600) {
        self.root = root ?? NSHomeDirectory() + "/.codex/sessions"
        self.hotWindow = hotWindow
        self.needsYouWindow = needsYouWindow
    }

    func snapshot() -> (agents: [AgentSnapshot], error: String?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root) else {
            return (agents: [], error: "no \(root) — Codex CLI not installed")
        }
        // Only scan the last 3 days of directories (YYYY/MM/DD) — a full scan is too slow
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
                // Session metadata: cwd lets us filter test sandboxes out —
                // automated integration tests (e.g. a security agent probing
                // codex with fake app-servers) produce rollouts that are NOT
                // user sessions, but they lit up the panel as phantom agents.
                let (cwd, originator, sessionId) = Self.rolloutMeta(path: p)
                if Self.isTestSandbox(cwd: cwd, originator: originator) { continue }
                // Where is the ball? The rollout's last turn-lifecycle event
                // says: task_complete = the turn ended waiting on the user
                // (amber), task_started = running, turn_aborted = the user
                // killed it (never amber — they interrupted, they know).
                // nil (giant line past the tail window) falls back to mtime
                // heat, the pre-0.1.19 approximation.
                let turnState = Self.rolloutTurnState(path: p, mtime: mtime)
                let finished = turnState == "task_complete"
                // Stuck detection (v0.3): the rollout says a turn is running
                // but nothing has been appended for 5+ minutes — a hung turn
                // (task_started with a stale mtime). Bounded by the 6h
                // session window so ancient rollouts never flag.
                let mayBeStuck = turnState == "task_started" && age > 300 && age < 3600 * 6
                let title = cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
                    ?? sessionId.map { String($0.prefix(8)) } ?? "codex"
                // Click-through: resume the session in Terminal. `codex resume`
                // takes the session_meta UUID (not the rollout filename);
                // cd into the workspace first, same as the other sources.
                var cmd: String? = nil
                if let sessionId {
                    let resume = "codex resume \(shellEscape(sessionId))"
                    cmd = cwd.map { "cd \(shellEscape($0)) && \(resume)" } ?? resume
                }
                // Detail shows the real session id tail — the filename's
                // prefix(8) is always a date ("2026-11-"), useless as an id.
                var detail = originator ?? "codex"
                if let sessionId { detail = "\(sessionId.prefix(8))… · " + detail }
                // Amber decays: a task that finished hours ago and was ignored
                // is no longer "waiting on you" — it drops back to idle.
                let waiting = finished && age < needsYouWindow
                detail += waiting
                    ? " · waiting for you · \(Int(age / 60))m"
                    : " · \(Int(age))s ago"
                // Identity: the rollout's session UUID, falling back to the
                // rollout file name (timestamp + uuid — always unique). The
                // display name (cwd tail) is NOT unique: several concurrent
                // codex sessions in one workspace must not collapse into one id.
                let sessionKey = sessionId ?? f
                out.append(AgentSnapshot(
                    id: name + ":" + sessionKey,
                    source: name, name: title, team: "codex", color: "#10a37f",
                    online: age < 3600 * 6,       // touched within 6h = session exists
                    thinking: age < hotWindow && !finished,  // mtime heat, unless the turn already completed
                    unreadDM: 0, needsYou: waiting,
                    mayBeStuck: mayBeStuck,
                    detail: detail,
                    actionURL: nil, actionCommand: cmd, focusTTY: nil,
                    sessionId: sessionId, workingDir: cwd))
            }
        }
        out.sort { $0.name < $1.name }
        return (agents: out, error: nil)
    }
}

// MARK: - Hermes (state.db, read-only)

/// ~/.hermes/profiles/<name>/state.db — live session_turn_leases = thinking;
/// recent activity (sessions.last_activity_at) or a held lease = online.
final class HermesProvider: Provider {
    let name = "hermes"
    private let profilesRoot: String
    private let profileNames: [String]?   // nil = all

    init(profilesRoot: String? = nil, profileNames: [String]? = nil) {
        self.profilesRoot = profilesRoot ?? NSHomeDirectory() + "/.hermes/profiles"
        self.profileNames = profileNames
    }

    /// TUI processes alive right now, as profile names.
    /// Discovery: sysctl KERN_PROC for tty-attached processes running from
    /// ~/.hermes (hermes-agent runtime). Profile attribution via ONE batched
    /// `lsof -Fn` call, two signals per process segment:
    ///   1. fcwd inside ~/.hermes/profiles/<x>/ → x (strong)
    ///   2. an open handle on ~/.hermes/profiles/<x>/logs/agent.log → x
    ///      (each profile's log file is held open by its own TUI process —
    ///      verified empirically; state.db handles are NOT reliable, the
    ///      gateway shares them across profiles)
    /// NOTE: PROC_PIDVNODEPATHINFO returns ENOMEM on this macOS build (SIP),
    /// so lsof is the working cwd source.
    /// TUI set changes at human speed (opening/closing a terminal) — cache the
    /// lsof-based scan for 30s instead of running it every 2s poll
    /// (a full scan costs ~50ms of subprocess work ≈ 12% average CPU at 2s cadence).
    private static var tuiCache: (at: Date, value: [String: String])?
    static func liveTUIProfiles() -> [String: String] {
        if let cache = tuiCache, Date().timeIntervalSince(cache.at) < 30 {
            return cache.value
        }
        let value = liveTUIProfilesUncached()
        tuiCache = (Date(), value)
        return value
    }

    /// tty name (e.g. "ttys020") for a pid, via the kernel's controlling-device id
    static func ttyName(pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0, size > 0 else { return nil }
        let dev = kp.kp_eproc.e_tdev
        guard dev > 0 else { return nil }
        guard let name = devname(dev, S_IFCHR) else { return nil }
        return String(cString: name)
    }

    private static func liveTUIProfilesUncached() -> [String: String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        let count = size / MemoryLayout<kinfo_proc>.size
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        guard sysctl(&mib, 3, &procs, &size, nil, 0) == 0 else { return [:] }
        let home = NSHomeDirectory()
        var pids: [Int32] = []
        var ttyByPid: [Int32: String] = [:]
        let realCount = size / MemoryLayout<kinfo_proc>.size
        for i in 0..<realCount {
            let kp = procs[i]
            guard kp.kp_eproc.e_tdev > 0 else { continue }    // tty-attached (0/-1 = none)
            let pid = kp.kp_proc.p_pid
            var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard proc_pidpath(pid, &pathBuf, UInt32(MAXPATHLEN)) > 0 else { continue }
            guard String(cString: pathBuf).hasPrefix(home + "/.hermes/") else { continue }
            pids.append(pid)
            if let t = ttyName(pid: pid) { ttyByPid[pid] = t }
        }
        guard !pids.isEmpty else { return [:] }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-p", pids.map(String.init).joined(separator: ","), "-Fn", "-w"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return [:] }
        let out = String(data: data, encoding: .utf8) ?? ""
        let prefix = home + "/.hermes/profiles/"
        // Parse lsof -Fn into per-process segments: (pid, fcwd, open files).
        // Attribution is TWO passes (v0.3 fix): a process's fcwd inside
        // profiles/<x>/ is a strong signal (that IS the profile's runtime);
        // holding <x>/logs/agent.log is weaker — unrelated TUIs and helpers
        // can hold another profile's log open, and single-pass first-wins
        // attributed the wrong terminal (row click jumped to the wrong tab).
        var segments: [(pid: Int32, fcwd: String?, files: [String])] = []
        var currentPid: Int32 = 0
        var currentFcwd: String?
        var currentFiles: [String] = []
        var nextIsCwd = false   // the n-line right after fcwd is that process's cwd
        func flushSegment() {
            guard currentPid != 0 else { return }
            segments.append((currentPid, currentFcwd, currentFiles))
            currentPid = 0; currentFcwd = nil; currentFiles = []
        }
        for lineRaw in out.split(separator: "\n") {
            let line = String(lineRaw)
            if line.hasPrefix("p") {
                flushSegment()
                currentPid = Int32(line.dropFirst()) ?? 0
                nextIsCwd = false
                continue
            }
            if line.hasPrefix("fcwd") { nextIsCwd = true; continue }
            guard line.hasPrefix("n") else { continue }
            let path = String(line.dropFirst())
            if nextIsCwd {
                nextIsCwd = false
                currentFcwd = path
            } else {
                currentFiles.append(path)
            }
        }
        flushSegment()
        // Pass 1 — strong: the process's working directory IS the profile's
        var strong: [String: Int32] = [:]
        for seg in segments {
            guard let cwd = seg.fcwd, cwd.hasPrefix(prefix) else { continue }
            let rest = String(cwd.dropFirst(prefix.count))
            let name = String(rest.split(separator: "/")[0])
            if !name.isEmpty { strong[name] = strong[name] ?? seg.pid }
        }
        // Pass 2 — weak: an open handle on the profile's own agent.log,
        // only for profiles the strong pass could not place
        var weak: [String: Int32] = [:]
        for seg in segments {
            for f in seg.files where f.hasPrefix(prefix) {
                let rest = String(f.dropFirst(prefix.count))
                guard rest.hasSuffix("/logs/agent.log") else { continue }
                let name = String(rest.split(separator: "/")[0])
                if strong[name] == nil { weak[name] = weak[name] ?? seg.pid }
            }
        }
        var pidByProfile = strong
        for (name, pid) in weak where pidByProfile[name] == nil { pidByProfile[name] = pid }
        // profile → tty of its (first) TUI process
        var result: [String: String] = [:]
        for (profile, pid) in pidByProfile {
            if let t = ttyByPid[pid] { result[profile] = t }
        }
        return result
    }

    /// Approximate context window per model family (tokens). Used only for
    /// the water-level percentage; unknown models get 0 (level hidden).
    /// Kept in one place so new providers only touch here.
    static func contextWindow(for model: String) -> Int {
        let m = model.lowercased()
        if m.contains("glm-5.3") || m.contains("glm-5.4") { return 1_000_000 }
        if m.contains("claude-sonnet") || m.contains("claude-opus")
            || m.contains("claude-haiku") { return 200_000 }
        if m.contains("gpt-5") { return 400_000 }
        if m.contains("deepseek") { return 128_000 }
        if m.contains("qwen") { return 128_000 }
        return 0
    }

    func snapshot() -> (agents: [AgentSnapshot], error: String?) {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(atPath: profilesRoot) else {
            return (agents: [], error: "no \(profilesRoot) — Hermes not installed")
        }
        var out: [AgentSnapshot] = []
        let now = Date().timeIntervalSince1970
        let liveTUIs = Self.liveTUIProfiles()   // profile → tty
        for d in dirs.sorted() {
            if let allow = profileNames, !allow.contains(d) { continue }
            let db = profilesRoot + "/" + d + "/state.db"
            let dbExists = fm.fileExists(atPath: db)
            // Performance: skip state.db files untouched for 5 minutes (any session
            // write updates the file). Opening all 37 profile DBs every round cost
            // 17% CPU peaks; with the filter the cost is negligible.
            // EXCEPTION: a TUI can sit open-idle for hours without touching its db —
            // those must stay visible (an open TUI is an open agent).
            let tuiTTY = liveTUIs[d]
            let tuiOpen = tuiTTY != nil
            // Performance skip: profiles with no open TUI whose state.db has
            // been untouched for 30 minutes cannot be online (online requires
            // a lease or activity within 30 min — either writes the db).
            // Was 5 minutes, which hid recently-active agents from the panel
            // ("status very inaccurate") while saving negligible CPU.
            if !tuiOpen, dbExists,
               let attrs = try? fm.attributesOfItem(atPath: db),
               let mtime = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(mtime) > 1800 { continue }
            var dbp: OpaquePointer?
            guard sqlite3_open_v2(db, &dbp, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let dbp else { continue }
            defer { sqlite3_close(dbp) }
            var stmt: OpaquePointer?

            // Active session aggregate: latest session provides title/time.
            // Zombie governance — a merely open session does NOT count as online.
            // online = holds an unexpired lease OR activity within the last 30 minutes
            var active = 0
            var lastTitle: String?
            var lastActivity: Double = 0
            var lastSessionId = ""
            if sqlite3_prepare_v2(dbp, """
                SELECT count(*), MAX(last_activity_at) FROM sessions
                WHERE ended_at IS NULL AND archived = 0 AND hidden = 0
                """, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
                active = Int(sqlite3_column_int64(stmt, 0))
                lastActivity = sqlite3_column_double(stmt, 1)
            }
            sqlite3_finalize(stmt)
            guard active > 0 || tuiOpen else { continue }

            // Turn-lease scan. Semantics (verified against the hermes source
            // and live DBs): TTL is 300s, renewed every 30-60s while the
            // turn runs, and a CLEAN turn end deletes the row. Therefore:
            //   - an ACTIVE lease with 4+ min of no activity  = frozen turn
            //   - an ACTIVE lease whose holder pid is dead     = crashed turn
            //   - a lease that expired within the last 15 min  = unclean end
            //     (crash or kill — the turn never released). Old zombie rows
            //     (e.g. expired 31h ago) decay out and stay Offline's problem.
            var activeLeases = 0
            var anyHolderDead = false
            var lastExpiry: Double = 0
            if sqlite3_prepare_v2(dbp, "SELECT expires_at, holder FROM session_turn_leases", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let exp = sqlite3_column_double(stmt, 0)
                    if exp > lastExpiry { lastExpiry = exp }
                    if exp > now {
                        activeLeases += 1
                        // ANY dead holder among the active leases counts — a
                        // profile can run several concurrent turns and one
                        // live lease must not mask another's dead holder
                        if let h = sqlite3_column_text(stmt, 1) {
                            let holder = String(cString: h)
                            if holder.hasPrefix("pid="),
                               let pid = Int32(holder.dropFirst(4).prefix(while: { $0.isNumber })),
                               pid > 0,
                               !ClaudeCodeProvider.pidAlive(pid, startedAtMs: 0) {
                                anyHolderDead = true
                            }
                        }
                    }
                }
            }
            sqlite3_finalize(stmt)
            let leaseCount = activeLeases
            // Latest active session's title + activity description (the literal
            // answer to "what is this agent doing")
            var lastDesc = ""
            var lastCwd = ""
            var lastModel = ""
            var lastModelConfig = ""
            if sqlite3_prepare_v2(dbp, """
                SELECT title, last_activity_at, last_activity_description, cwd, id, model, model_config
                FROM sessions
                WHERE ended_at IS NULL AND archived = 0 AND hidden = 0 AND last_activity_at IS NOT NULL
                ORDER BY last_activity_at DESC LIMIT 1
                """, -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW {
                if let t = sqlite3_column_text(stmt, 0) { lastTitle = String(cString: t) }
                lastActivity = sqlite3_column_double(stmt, 1)
                if let x = sqlite3_column_text(stmt, 3) { lastDesc = String(cString: x) }
                if let x = sqlite3_column_text(stmt, 4) { lastCwd = String(cString: x) }
                if let x = sqlite3_column_text(stmt, 5) { lastSessionId = String(cString: x) }
                if let x = sqlite3_column_text(stmt, 6) { lastModel = String(cString: x) }
                if let x = sqlite3_column_text(stmt, 7) { lastModelConfig = String(cString: x) }
            }
            sqlite3_finalize(stmt)

            // Context water level: `_usage_anchor.prompt_tokens` inside
            // model_config holds the LAST api call's prompt size — the live
            // context window usage (verified: 408,091 tokens on a real
            // session). Warn thresholds mirror Claude Code's convention:
            // amber at 70%, red at 90%. Compaction is visible BEFORE it lands.
            var contextTokens = 0
            let contextWindow = HermesProvider.contextWindow(for: lastModel)
            if !lastModelConfig.isEmpty,
               let cfg = try? JSONSerialization.jsonObject(with: Data(lastModelConfig.utf8)) as? [String: Any],
               let anchor = cfg["_usage_anchor"] as? [String: Any],
               let prompt = (anchor["prompt_tokens"] as? NSNumber)?.intValue {
                contextTokens = prompt
            }

            let online = leaseCount > 0 || (lastActivity > 0 && now - lastActivity < 1800)
            // TUI semantics fix (v0.3): a terminal window left open for days
            // is NOT an online agent — 13 of 23 open TUIs here belonged to
            // profiles silent for 40-72 hours. An open TUI only keeps the
            // agent VISIBLE (row stays, click-to-focus still works), with
            // state derived from actual session activity. A TUI whose
            // session went silent shows idle (recent) or offline (stale).
            let tuiSessionActive = leaseCount > 0
                || (lastActivity > 0 && now - lastActivity < 1800)
            // Stuck detection (v0.3), three signals from the lease lifecycle:
            //   frozen  — active lease, but the session went silent 4+ min ago
            //             (hermes touches last_activity_at on every step of a
            //             live turn; verified ages 3-59s on working leases)
            //   crashed — active lease whose holder pid no longer exists
            //   unclean — no active lease but one expired within 15 min while
            //             the session has been silent since (clean ends DELETE
            //             the row; a lingering recent row means the turn died)
            let frozen = leaseCount > 0 && lastActivity > 0 && (now - lastActivity) > 240
            let crashed = leaseCount > 0 && anyHolderDead
            let uncleanEnd = leaseCount == 0 && lastExpiry > now - 900
                             && lastActivity > 0 && (now - lastActivity) > 240
                             && (now - lastActivity) < 3600
            let mayBeStuck = frozen || crashed || uncleanEnd
            let stuckReason: String
            if crashed { stuckReason = "turn process died · " }
            else if uncleanEnd { stuckReason = "turn ended uncleanly · " }
            else if frozen { stuckReason = "no output for \(lastActivity > 0 ? Int((now - lastActivity) / 60) : 0)m · " }
            else { stuckReason = "" }
            // Amber ("needs you"): the turn ended very recently and nobody has
            // consumed the result — the agent finished and is waiting for a human.
            // Complements the green "done" state: green = something to read,
            // amber = a decision/input is expected.
            let turnJustEnded = leaseCount == 0 && lastActivity > 0 && (now - lastActivity) < 60
            let waitingWords = ["waiting", "requires input", "needs input", "asked", "question"]
            let descSignalsWait = waitingWords.contains { lastDesc.lowercased().contains($0) }
            let ageMin = lastActivity > 0 ? Int((now - lastActivity) / 60) : -1
            // Detail line = "what is it doing" (human-readable activity), NOT
            // paths — the cwd-tail title already covers location and raw
            // activity descriptions mostly embed paths users don't read
            // (user feedback: "the path under the name has nothing to do
            // with the agent"). Prefer: action verb phrase → session title
            // → idle descriptor.
            var detail = ""
            /// Turn an activity description into a readable phrase: keep the
            /// verb prefix ("terminal command running", "receiving stream
            /// response"), drop embedded paths, keep a short duration.
            func readable(_ s: String) -> String {
                var out = s
                // strip absolute paths entirely
                out = out.replacingOccurrences(
                    of: #"(/[^/ ]*)+/?[^\s]*"#,
                    with: "",
                    options: .regularExpression)
                // collapse leftover double spaces / separators
                out = out.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
                    .replacingOccurrences(of: "()", with: "")
                return out.trimmingCharacters(in: .whitespaces)
            }
            let phrase = readable(lastDesc)
            if !phrase.isEmpty {
                detail += phrase
            } else if let t = lastTitle, !t.isEmpty {
                // title may be Chinese/task text — it IS the "what", keep it
                let tt = String(t.prefix(30))
                detail += tt
            }
            if ageMin >= 0 {
                let age = ageMin < 1 ? "just now" : (ageMin < 60 ? "\(ageMin)m ago" : "\(ageMin / 60)h ago")
                detail += detail.isEmpty ? age : " · \(age)"
            }
            if detail.isEmpty {
                detail = tuiOpen
                    ? (tuiSessionActive ? "idle · TUI open" : "stale TUI · session quiet")
                    : "\(active) sessions"
            }
            if mayBeStuck {
                detail = stuckReason + detail
            }
            // Click: cd into the session's working directory and resume the
            // conversation — one click from "what is it doing" to "watch it live"
            var cmd: String? = nil
            if !lastCwd.isEmpty {
                cmd = "cd \(shellEscape(lastCwd))"
                if !lastSessionId.isEmpty {
                    cmd! += " && hermes chat --resume \(shellEscape(lastSessionId))"
                }
            }
            out.append(AgentSnapshot(
                id: name + ":" + d,   // profile directory names are unique
                source: name, name: d, team: "hermes", color: "#3b82f6",
                online: online, thinking: leaseCount > 0,
                unreadDM: 0, needsYou: online && (turnJustEnded || descSignalsWait),
                mayBeStuck: mayBeStuck,
                detail: detail,
                actionURL: nil, actionCommand: cmd, focusTTY: tuiTTY,
                sessionId: lastSessionId.isEmpty ? nil : lastSessionId,
                workingDir: lastCwd.isEmpty ? nil : lastCwd,
                contextTokens: contextTokens,
                contextWindowTokens: contextWindow))
        }
        return (agents: out, error: nil)
    }
}

// MARK: - Virtual Office (HTTP compact — the original data plane)

final class VirtualOfficeProvider: Provider {
    let name = "virtual-office"
    private let endpoint: URL
    private var lastSeats: [SeatSnapshot] = []
    private var lastError: String?

    init(endpoint: URL) { self.endpoint = endpoint }

    /// HTTP is asynchronous but the protocol is a synchronous snapshot — return
    /// the last cache here; the polling loop calls fetch first, then snapshot.
    func snapshot() -> (agents: [AgentSnapshot], error: String?) {
        let agents = lastSeats.map { s in
            AgentSnapshot(id: name + ":" + s.name,   // seat names are unique per server contract
                          source: name, name: s.name, team: s.team, color: s.color,
                          online: s.online, thinking: s.thinking,
                          unreadDM: s.unreadDM, needsYou: false,
                          detail: s.team,
                          actionURL: SettingsStore.officeURL, actionCommand: nil, focusTTY: nil,
                          sessionId: nil, workingDir: nil)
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

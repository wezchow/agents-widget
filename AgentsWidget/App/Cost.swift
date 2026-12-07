// Cost.swift — API spend data layer (v0.3)
// Aggregates token usage per agent from local sources, strictly read-only:
//   hermes  — ~/.hermes/profiles/*/state.db sessions (input/output tokens)
//   claude  — ~/.claude/projects/**/*.jsonl message.usage lines
// Dollars come from user-configured rates ($ per 1M tokens); without rates
// the page shows token counts only. Nothing leaves the machine — this is
// for API-paying users, whose real pain is "how much did the agents cost
// me today", not subscription quota (which every other widget covers).

import Foundation
import SQLite3

// MARK: - Rates

/// Token price configuration, $ per 1M tokens. 0 = unset → token counts
/// display without dollar conversion.
enum CostRates {
    static var input: Double {
        get { UserDefaults.standard.double(forKey: "costInputRate") }
        set { UserDefaults.standard.set(newValue, forKey: "costInputRate") }
    }
    static var output: Double {
        get { UserDefaults.standard.double(forKey: "costOutputRate") }
        set { UserDefaults.standard.set(newValue, forKey: "costOutputRate") }
    }
    static var configured: Bool { input > 0 || output > 0 }
}

// MARK: - Period

enum CostPeriod: String, CaseIterable, Identifiable {
    case today = "Today"
    case sevenDays = "7 days"
    case thirtyDays = "30 days"
    var id: String { rawValue }

    var days: Int {
        switch self {
        case .today: return 1
        case .sevenDays: return 7
        case .thirtyDays: return 30
        }
    }

    /// Inclusive window start (midnight-aligned)
    var start: Date {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        return cal.date(byAdding: .day, value: -(days - 1), to: today) ?? today
    }
}

// MARK: - Models

struct TokenPair {
    var input: Int
    var output: Int
}

struct AgentCost: Identifiable, Equatable {
    let id: String
    let name: String
    let inputTokens: Int
    let outputTokens: Int
    var cost: Double {
        Double(inputTokens) / 1e6 * CostRates.input + Double(outputTokens) / 1e6 * CostRates.output
    }
}

struct DayCost: Equatable, Identifiable {
    var id: Date { day }
    let day: Date
    let inputTokens: Int
    let outputTokens: Int
    var cost: Double {
        Double(inputTokens) / 1e6 * CostRates.input + Double(outputTokens) / 1e6 * CostRates.output
    }
}

// MARK: - Store

/// Aggregates token usage across sources on a background serial queue and
/// publishes sorted per-agent totals + per-day buckets. Refreshed lazily:
/// only when the cost page is visible (on appear / period change / manual
/// refresh), at most every 30s — never on the 2s roster poll.
final class CostStore: ObservableObject {
    static let shared = CostStore()
    @Published private(set) var agents: [AgentCost] = []
    @Published private(set) var days: [DayCost] = []
    @Published private(set) var todayCost: Double = 0
    @Published var period: CostPeriod = .sevenDays
    /// True while an aggregation pass is running AND no data has been
    /// published yet for the current period — drives the loading skeleton.
    /// Subsequent refreshes (30s cache, period switches) keep the old data
    /// visible instead of flashing a skeleton over known numbers.
    @Published private(set) var isLoading = true

    private var lastRefresh = Date.distantPast
    private var refreshing = false
    private let queue = DispatchQueue(label: "agents-widget.cost", qos: .utility)

    var totalCost: Double { agents.reduce(0) { $0 + $1.cost } }
    var totalTokens: TokenPair {
        agents.reduce(TokenPair(input: 0, output: 0)) {
            TokenPair(input: $0.input + $1.inputTokens, output: $0.output + $1.outputTokens)
        }
    }

    /// Demo data mode: a URL-scheme trigger (agentswidget://demo/cost) loads a
    /// built-in generic dataset — used for screenshots and demos so no real
    /// agent names, project names or spend numbers ever appear in assets.
    func loadDemoData() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        func day(_ i: Int) -> Date { cal.date(byAdding: .day, value: -i, to: today)! }
        // Generic demo rates so the page shows dollars
        CostRates.input = 3.0
        CostRates.output = 15.0
        agents = [
            AgentCost(id: "refactorer", name: "refactorer", inputTokens: 4_820_000, outputTokens: 380_000),
            AgentCost(id: "test-runner", name: "test-runner", inputTokens: 2_400_000, outputTokens: 610_000),
            AgentCost(id: "code-reviewer", name: "code-reviewer", inputTokens: 1_150_000, outputTokens: 290_000),
            AgentCost(id: "docs-writer", name: "docs-writer", inputTokens: 820_000, outputTokens: 140_000),
            AgentCost(id: "web-scout", name: "web-scout", inputTokens: 340_000, outputTokens: 62_000),
        ]
        days = (0..<7).reversed().map { i in
            let base = [3.1, 4.8, 2.2, 5.6, 7.4, 6.2, 8.9][6 - i]
            return DayCost(day: day(i), inputTokens: Int(base * 900_000), outputTokens: Int(base * 120_000))
        }
        todayCost = 8.9 * 900_000 / 1e6 * 3.0 + 8.9 * 120_000 / 1e6 * 15.0
        isLoading = false
        refreshing = false
    }

    /// A refresh requested while one is running is COALESCED, not dropped:
    /// the in-flight pass was started with the old period — a period change
    /// arriving mid-flight must re-aggregate afterwards or the page shows
    /// stale numbers until the next manual refresh.
    private var pendingRefresh = false

    func refresh(force: Bool = false) {
        if !force, Date().timeIntervalSince(lastRefresh) < 30 { return }
        if refreshing {
            pendingRefresh = true
            return
        }
        refreshing = true
        lastRefresh = Date()
        let period = self.period
        if agents.isEmpty { isLoading = true }
        print("[cost] aggregation start (period=\(period.rawValue), showSkeleton=\(agents.isEmpty))")
        queue.async { [weak self] in
            let result = Self.aggregate(period: period)
            DispatchQueue.main.async {
                guard let self else { return }
                self.agents = result.agents
                self.days = result.days
                self.todayCost = result.todayCost
                self.refreshing = false
                self.isLoading = false
                print("[cost] published \(result.agents.count) agents, skeleton cleared")
                if self.pendingRefresh {
                    self.pendingRefresh = false
                    self.refresh(force: true)
                }
            }
        }
    }

    // MARK: Aggregation (background queue only)

    private struct AggregateResult {
        var agents: [AgentCost]
        var days: [DayCost]
        var todayCost: Double
    }

    private static func aggregate(period: CostPeriod) -> AggregateResult {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        var byAgent: [String: TokenPair] = [:]
        var byDay: [Date: TokenPair] = [:]

        func add(agent: String, ts: Date, pair: TokenPair) {
            let a = byAgent[agent] ?? TokenPair(input: 0, output: 0)
            byAgent[agent] = TokenPair(input: a.input + pair.input, output: a.output + pair.output)
            let d = cal.startOfDay(for: ts)
            let b = byDay[d] ?? TokenPair(input: 0, output: 0)
            byDay[d] = TokenPair(input: b.input + pair.input, output: b.output + pair.output)
        }

        // 1) Hermes profiles (sessions table has token totals)
        let fm = FileManager.default
        let profilesRoot = NSHomeDirectory() + "/.hermes/profiles"
        if let dirs = try? fm.contentsOfDirectory(atPath: profilesRoot) {
            let sinceTs = period.start.timeIntervalSince1970
            for d in dirs {
                let dbPath = profilesRoot + "/" + d + "/state.db"
                guard fm.fileExists(atPath: dbPath) else { continue }
                var db: OpaquePointer?
                guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
                      let db else { continue }
                defer { sqlite3_close(db) }
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, """
                    SELECT started_at, input_tokens, output_tokens FROM sessions
                    WHERE started_at >= ? AND started_at IS NOT NULL
                    """, -1, &stmt, nil) == SQLITE_OK else { continue }
                sqlite3_bind_double(stmt, 1, sinceTs)
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let ts = sqlite3_column_double(stmt, 0)
                    let pair = TokenPair(input: Int(sqlite3_column_int64(stmt, 1)),
                                         output: Int(sqlite3_column_int64(stmt, 2)))
                    add(agent: d, ts: Date(timeIntervalSince1970: ts), pair: pair)
                }
                sqlite3_finalize(stmt)
            }
        }

        // 2) Claude Code session transcripts (per-message usage lines)
        for (project, fileDays) in claudeBuckets(since: period.start) {
            for (day, pair) in fileDays {
                add(agent: claudeProjectName(project), ts: day, pair: pair)
            }
        }

        // 3) Codex rollouts (token_usage_record lines, one per turn)
        for (name, fileDays) in codexBuckets(since: period.start) {
            for (day, pair) in fileDays {
                add(agent: name, ts: day, pair: pair)
            }
        }

        // Sort: by dollars when rates are set, else by raw token volume
        let sortedAgents = byAgent.map { key, t in
            AgentCost(id: key, name: key, inputTokens: t.input, outputTokens: t.output)
        }.sorted {
            CostRates.configured
                ? $0.cost > $1.cost
                : ($0.inputTokens + $0.outputTokens) > ($1.inputTokens + $1.outputTokens)
        }

        // Dense day list (zeros included) oldest → today
        var dayList: [DayCost] = []
        for i in stride(from: period.days - 1, through: 0, by: -1) {
            guard let d = cal.date(byAdding: .day, value: -i, to: today) else { continue }
            let t = byDay[d] ?? TokenPair(input: 0, output: 0)
            dayList.append(DayCost(day: d, inputTokens: t.input, outputTokens: t.output))
        }

        let todayPair = byDay[today] ?? TokenPair(input: 0, output: 0)
        let todayCost = Double(todayPair.input) / 1e6 * CostRates.input
                      + Double(todayPair.output) / 1e6 * CostRates.output
        return AggregateResult(agents: sortedAgents, days: dayList, todayCost: todayCost)
    }

    // MARK: Claude Code transcript parsing

    /// Per-file day buckets, cached by (path, mtime, size): the poller must
    /// not re-read multi-megabyte transcripts. Cache is only touched from
    /// the store's serial queue.
    private static var claudeCache: [String: (mtime: Date, size: Int, days: [Date: TokenPair])] = [:]

    private static let isoFrac: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    private static func parseISO(_ s: String) -> Date? {
        isoFrac.date(from: s) ?? isoPlain.date(from: s)
    }

    /// Claude munges the project cwd into a dash-joined directory name
    /// (-Users-name-dev-agents-widget). Best-effort display name: the last
    /// two path-ish components.
    private static func claudeProjectName(_ dir: String) -> String {
        let parts = dir.split(separator: "-").map(String.init)
        guard parts.count >= 2 else { return dir }
        return parts.suffix(2).joined(separator: "/")
    }

    private static func claudeBuckets(since: Date) -> [String: [Date: TokenPair]] {
        let fm = FileManager.default
        let root = NSHomeDirectory() + "/.claude/projects"
        guard let projects = try? fm.contentsOfDirectory(atPath: root) else { return [:] }
        var out: [String: [Date: TokenPair]] = [:]
        for proj in projects {
            let pdir = root + "/" + proj
            guard let files = try? fm.contentsOfDirectory(atPath: pdir) else { continue }
            var projectDays: [Date: TokenPair] = [:]
            func merge(_ days: [Date: TokenPair]) {
                for (d, t) in days where d >= since {
                    let cur = projectDays[d] ?? TokenPair(input: 0, output: 0)
                    projectDays[d] = TokenPair(input: cur.input + t.input, output: cur.output + t.output)
                }
            }
            for f in files where f.hasSuffix(".jsonl") {
                let path = pdir + "/" + f
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                      let mtime = attrs[.modificationDate] as? Date,
                      let size = (attrs[.size] as? NSNumber)?.intValue else { continue }
                // A file last touched before the window cannot hold newer lines
                if mtime < since { continue }
                if let cached = claudeCache[path], cached.mtime == mtime, cached.size == size {
                    merge(cached.days)
                    continue
                }
                let parsed = parseClaudeFile(path: path, since: since)
                if claudeCache.count > 512 { claudeCache.removeAll() }
                claudeCache[path] = (mtime, size, parsed)
                merge(parsed)
            }
            if !projectDays.isEmpty { out[proj] = projectDays }
        }
        return out
    }

    private static func parseClaudeFile(path: String, since: Date) -> [Date: TokenPair] {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue, size <= 64 * 1024 * 1024,
              let data = fm.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else { return [:] }
        let cal = Calendar.current
        var out: [Date: TokenPair] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            // Oversized lines are tool-result payloads, never usage records
            guard line.count < 65536 else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let tsStr = obj["timestamp"] as? String,
                  let ts = parseISO(tsStr), ts >= since,
                  let msg = obj["message"] as? [String: Any],
                  let usage = msg["usage"] as? [String: Any] else { continue }
            // Cache-creation tokens are billed input; cache reads excluded
            // (priced differently across providers — keep the number honest
            // and conservative rather than mixing rates).
            let tin = ((usage["input_tokens"] as? NSNumber)?.intValue ?? 0)
                    + ((usage["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0)
            let tout = (usage["output_tokens"] as? NSNumber)?.intValue ?? 0
            let day = cal.startOfDay(for: ts)
            let cur = out[day] ?? TokenPair(input: 0, output: 0)
            out[day] = TokenPair(input: cur.input + tin, output: cur.output + tout)
        }
        return out
    }

    // MARK: Codex rollout parsing

    /// Codex rollouts append one `token_usage_record` per turn with the
    /// turn's own usage and a timestamp — per-turn bucketing mirrors the
    /// claude per-message approach and keeps daily buckets accurate for
    /// sessions spanning midnight. Billing semantics: cached_input_tokens
    /// are reads (cheaper, excluded), cache_write_input_tokens are billed
    /// input — same honest-conservative convention as the claude parser.
    private static func parseCodexFile(path: String, since: Date) -> [Date: TokenPair] {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.intValue, size <= 64 * 1024 * 1024,
              let data = fm.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else { return [:] }
        let cal = Calendar.current
        var out: [Date: TokenPair] = [:]
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.count < 65536 else { continue }
            guard line.hasPrefix("{\"timestamp\""), line.contains("\"token_usage_record\"") else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let tsStr = obj["timestamp"] as? String,
                  let ts = parseISO(tsStr), ts >= since,
                  let payload = obj["payload"] as? [String: Any],
                  let usage = payload["turn_token_usage"] as? [String: Any] else { continue }
            let input = (usage["input_tokens"] as? NSNumber)?.intValue ?? 0
            let cached = (usage["cached_input_tokens"] as? NSNumber)?.intValue ?? 0
            let cacheWrite = (usage["cache_write_input_tokens"] as? NSNumber)?.intValue ?? 0
            let tin = max(0, input - cached) + max(0, cacheWrite)
            let tout = (usage["output_tokens"] as? NSNumber)?.intValue ?? 0
            let day = cal.startOfDay(for: ts)
            let cur = out[day] ?? TokenPair(input: 0, output: 0)
            out[day] = TokenPair(input: cur.input + tin, output: cur.output + tout)
        }
        return out
    }

    /// Codex day buckets keyed by display name ("codex/<cwd tail>"). The
    /// prefix keeps codex sessions distinct from same-named hermes profiles
    /// in the By-agent ranking. Test sandboxes reuse the roster's filter.
    private static var codexCache: [String: (mtime: Date, size: Int, days: [Date: TokenPair])] = [:]

    private static func codexBuckets(since: Date) -> [String: [Date: TokenPair]] {
        let fm = FileManager.default
        let root = NSHomeDirectory() + "/.codex/sessions"
        let cal = Calendar.current
        var out: [String: [Date: TokenPair]] = [:]
        // Same 3-day window cap as the roster provider; longer periods read
        // older day-directories only when the period asks for them
        let dayCount = min(30, max(3, daysCovered(since: since)))
        for dayOffset in 0..<dayCount {
            guard let d = cal.date(byAdding: .day, value: -dayOffset, to: Date()) else { continue }
            let dayDir = root + "/" + d.formatted(.dateTime.year())
                + "/" + d.formatted(.dateTime.month(.twoDigits))
                + "/" + d.formatted(.dateTime.day(.twoDigits))
            guard let files = try? fm.contentsOfDirectory(atPath: dayDir) else { continue }
            for f in files where f.hasPrefix("rollout-") && f.hasSuffix(".jsonl") {
                let path = dayDir + "/" + f
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                      let mtime = attrs[.modificationDate] as? Date,
                      let size = (attrs[.size] as? NSNumber)?.intValue else { continue }
                if mtime < since { continue }
                let (cwd, originator, _) = CodexProvider.rolloutMeta(path: path)
                if CodexProvider.isTestSandbox(cwd: cwd, originator: originator) { continue }
                if let cached = codexCache[path], cached.mtime == mtime, cached.size == size {
                    for (day, pair) in cached.days where day >= since {
                        var days = out[codexName(cwd)] ?? [:]
                        days[day] = TokenPair(input: (days[day]?.input ?? 0) + pair.input,
                                              output: (days[day]?.output ?? 0) + pair.output)
                        out[codexName(cwd)] = days
                    }
                    continue
                }
                let parsed = parseCodexFile(path: path, since: since)
                if codexCache.count > 512 { codexCache.removeAll() }
                codexCache[path] = (mtime, size, parsed)
                guard !parsed.isEmpty else { continue }
                let name = codexName(cwd)
                var days = out[name] ?? [:]
                for (day, pair) in parsed {
                    let cur = days[day] ?? TokenPair(input: 0, output: 0)
                    days[day] = TokenPair(input: cur.input + pair.input, output: cur.output + pair.output)
                }
                out[name] = days
            }
        }
        return out
    }

    private static func codexName(_ cwd: String?) -> String {
        let tail = cwd.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "codex"
        return "codex/\(tail)"
    }

    /// Whole days the window spans (inclusive of today)
    private static func daysCovered(since: Date) -> Int {
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: since),
                                      to: cal.startOfDay(for: Date())).day ?? 0
        return days + 1
    }
}

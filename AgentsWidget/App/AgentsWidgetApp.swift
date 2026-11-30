// AgentsWidget — macOS menu bar app
// Sources: local agent runtimes (Claude Code / Codex / Hermes) + Virtual Office server (read-only)
// v0.6: transition notifications with throttling, in-panel settings, .app packaging, auto-launch (SMAppService)
import SwiftUI
import Combine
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
    let unreadDM: Int         // unread DM count in recent window (compact endpoint aggregate)
}

struct StateResponse: Codable {
    let seats: [SeatSnapshot]
    let ts: Double
}

/// A state transition, carrying the full agent snapshot so consumers keep
/// access to its click action (notification click-through) and detail.
struct TransitionEvent {
    enum Kind {
        case needsYou
        case newDM(count: Int)
        case thinkingStart
        case thinkingEnd
        case cameOnline
        case wentOffline
    }
    let kind: Kind
    let agent: AgentSnapshot

    var clickAction: Notifier.ClickAction? {
        Notifier.ClickAction(url: agent.actionURL?.absoluteString, command: agent.actionCommand)
    }
}

/// Status color semantics follow the Codex Micro convention (the de-facto
/// industry standard users have already been trained on).
/// Icons: SF Symbols (Apple's icon system — licensed for use in apps on
/// Apple platforms; no emoji anywhere in the UI).
///   off    = no agent            powersleep, gray
///   white  = idle                circle, white
///   blue   = thinking/working    brain, blue (pulsing + count)
///   green  = done (unconsumed)   checkmark.circle.fill + badge
///   amber  = needs you           exclamationmark.circle.fill — top urgency
///   red    = error               xmark.octagon.fill
enum OverallState {
    case allOffline    // off — everyone offline
    case idle          // white — online, nobody thinking
    case thinking      // blue — at least one agent working
    case donePending   // green — someone finished, result not yet viewed
    case needsYou      // amber — someone is waiting on you — highest urgency
    case error         // red — a source is failing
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
    /// Whether we run as a real .app bundle (bare SPM processes have no bundle id,
    /// so notifications and auto-launch are unavailable)
    static var isBundled: Bool { Bundle.main.bundleIdentifier != nil }
}

// MARK: - Notifier

extension Notifier {
    /// Tooltip text cached & refreshed at most every 30s — computing it on every
    /// @Published tick kept SwiftUI's DisplayList hot (~20% CPU measured)
    static var tooltipCache: String = "Agents"
    private static var tooltipUpdatedAt: Date = .distantPast
    static func refreshTooltip(from agents: [AgentSnapshot]) {
        guard Date().timeIntervalSince(tooltipUpdatedAt) > 30 else { return }
        tooltipUpdatedAt = Date()
        let bySource = Dictionary(grouping: agents, by: \.source)
        let lines = bySource.sorted { $0.key < $1.key }.map { source, list in
            let working = list.filter { $0.thinking }.count
            let online = list.filter { $0.online }.count
            return "\(source): \(online) online, \(working) working"
        }
        tooltipCache = "Agents — " + lines.joined(separator: " · ")
    }
}

final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    /// Lazy creation: UNUserNotificationCenter.current() throws
    /// NSInternalInconsistencyException in a bundle-less SPM process
    /// (bundleProxyForCurrentProcess is nil) — only touch it after the isBundled
    /// guard passes (verified via crash log, 2026-11-28).
    private var center: UNUserNotificationCenter?
    private var authorized = false

    func bootstrap() {
        guard SettingsStore.isBundled else {
            print("[notify] not running as .app bundle — notifications unavailable (build with scripts/build-app.sh)")
            return
        }
        let c = UNUserNotificationCenter.current()
        center = c
        c.delegate = self
        // Show notifications even while the menu bar app is frontmost
        c.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            self?.authorized = granted
            if let error { print("[notify] auth error: \(error.localizedDescription)") }
        }
    }

    /// Click action carried by a notification: open a URL or run a command
    struct ClickAction: Codable, Hashable {
        let url: String?
        let command: String?
    }

    func post(title: String, body: String, click: ClickAction? = nil) {
        guard authorized, let center else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if let click, let data = try? JSONEncoder().encode(click) {
            content.userInfo = ["action": data]
        }
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Foreground delivery: still show the banner while the panel is open
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Click → perform the agent action (Terminal / browser), same as a row click
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if let data = response.notification.request.content.userInfo["action"] as? Data,
           let action = try? JSONDecoder().decode(ClickAction.self, from: data) {
            if let u = action.url, let url = URL(string: u) {
                NSWorkspace.shared.open(url)
            } else if let cmd = action.command {
                runInTerminal(cmd)
            }
        }
        completionHandler()
    }
}

/// Run a shell command in a new Terminal window (AppleScript `do script`)
func runInTerminal(_ cmd: String) {
    let escaped = cmd.replacingOccurrences(of: "\"", with: "\\\"")
    let apple = "tell application \"Terminal\" to do script \"\(escaped)\""
    NSAppleScript(source: apple)?.executeAndReturnError(nil)
}

/// Focus the ALREADY-OPEN terminal tab hosting the given tty (Codex Micro's
/// "double-tap brings the window front" behavior). Tries iTerm2 first, then
/// Terminal.app; returns false when neither has it (caller falls back to
/// opening a new session).
func focusTerminalTab(tty: String) -> Bool {
    let dev = "/dev/" + tty
    let iTerm = """
    tell application "iTerm2"
        repeat with w in windows
            repeat with t in tabs of w
                repeat with s in sessions of t
                    if tty of s is "\(dev)" then
                        select w
                        select t
                        select s
                        activate
                        return true
                    end if
                end repeat
            end repeat
        end repeat
        return false
    end tell
    """
    if let ok = NSAppleScript(source: iTerm)?.executeAndReturnError(nil),
       ok.booleanValue { return true }
    let term = """
    tell application "Terminal"
        repeat with w in windows
            repeat with t in tabs of w
                if tty of t is "\(dev)" then
                    set frontmost of w to true
                    set selected tab of w to t
                    activate
                    return true
                end if
            end repeat
        end repeat
        return false
    end tell
    """
    if let ok = NSAppleScript(source: term)?.executeAndReturnError(nil),
       ok.booleanValue { return true }
    return false
}

// MARK: - Status bar controller (left-click = panel popover, right-click = menu)

/// Manual NSStatusItem ownership. Replaces SwiftUI's MenuBarExtra so the icon
/// can behave like a native menu-bar app: LEFT-click toggles the SwiftUI panel
/// (hosted in an NSPopover), RIGHT-click opens a traditional NSMenu —
//  MenuBarExtra cannot distinguish mouse buttons.
final class StatusBarController: NSObject, NSPopoverDelegate {
    static let shared = StatusBarController()
    var statusItem: NSStatusItem!
    var popover: NSPopover!
    private var eventMonitor: Any?
    private var keyMonitor: Any?

    func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let icon = NSHostingView(rootView: StatusBarRoot())
        if let button = statusItem.button {
            button.addSubview(icon)
            icon.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                icon.trailingAnchor.constraint(equalTo: button.trailingAnchor),
                icon.topAnchor.constraint(equalTo: button.topAnchor),
                icon.bottomAnchor.constraint(equalTo: button.bottomAnchor),
            ])
            button.action = #selector(statusItemClicked)
            button.target = self
            button.sendAction(on: [.leftMouseDown, .rightMouseDown, .otherMouseDown])
        }

        popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: PopupRoot())
        popover.delegate = self

        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.popover.close()
        }
    }

    /// Toggle from the status button click; route right-clicks to the menu
    @objc func statusItemClicked() {
        if let event = NSApp.currentEvent, event.type == .rightMouseDown || event.type == .otherMouseDown {
            showMenu()
        } else {
            togglePanel()
        }
    }

    func togglePanel() {
        if popover.isShown { popover.close() }
        else if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            // Keyboard navigation (v0.1.21): arrows walk the roster, Return
            // activates the selected row, Escape closes. A LOCAL NSEvent
            // monitor is used because SwiftUI key focus is unreliable inside
            // an NSPopover — this catches keys regardless of first responder.
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
                    self?.handleKey(e) ?? e
                }
            }
            // Preselect the top visible row so Return always goes somewhere
            // predictable (needs-you rows already sort to the top of the
            // first visible team). Cleared/implied selections refresh on show.
            PanelSelection.shared.selectedId = PanelSelection.shared.rowIds.first
        }
    }

    /// Route keystrokes to the roster while the panel is open. Never steals
    /// keys from another window of this app (e.g. Preferences) or from a
    /// text field being edited (the endpoint editors in Settings). NB: the
    /// popover need not be key itself — a focus race right after opening
    /// must not silently disable navigation (caught by the E2E harness,
    /// where the popover window never becomes key).
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard popover.isShown,
              let w = popover.contentViewController?.view.window else { return event }
        if let key = NSApp.keyWindow, key !== w { return event }
        if w.firstResponder is NSTextView { return event }
        let mods = event.modifierFlags
        if mods.contains(.command) || mods.contains(.option) || mods.contains(.control) {
            return event   // shortcuts (Refresh r / Quit q) keep working
        }
        switch event.keyCode {
        case 53:            // escape
            popover.close()
            return nil
        case 126:           // up arrow
            PanelSelection.shared.move(-1)
            return nil
        case 125:           // down arrow
            PanelSelection.shared.move(1)
            return nil
        case 36, 76:        // return / keypad enter
            if let agent = PanelSelection.shared.selectedAgent() {
                performAgentAction(agent)
            }
            return nil
        default:
            return event
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    private func showMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Web UI", action: #selector(openWebUI), keyEquivalent: "")
        menu.addItem(withTitle: "Refresh Now", action: #selector(refreshNow), keyEquivalent: "r")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Preferences…", action: #selector(openPreferences), keyEquivalent: ",")
        menu.addItem(withTitle: "Check for Updates…", action: #selector(checkUpdates), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit Agents Widget", action: #selector(quitApp), keyEquivalent: "q")
        for item in menu.items { item.target = self }
        if let button = statusItem.button {
            statusItem.menu = menu
            button.performClick(nil)
            // restore after the menu closes so left-click works again
            statusItem.menu = nil
        }
    }

    @objc private func openPreferences() { PreferencesWindowController.shared.show() }

    @objc private func openWebUI() { NSWorkspace.shared.open(SettingsStore.officeURL) }
    @objc private func refreshNow() { NotificationCenter.default.post(name: .requestPoll, object: nil) }
    @objc private func checkUpdates() { UpdateChecker.check() }
    @objc private func quitApp() { NSApplication.shared.terminate(nil) }
}

extension Notification.Name {
    static let requestPoll = Notification.Name("AgentsWidgetRequestPoll")
}

/// The SwiftUI icon shown in the menu bar (observable, driven by the poller)
struct StatusBarRoot: View {
    @ObservedObject var poller = StatusBarState.shared
    var body: some View {
        StatusBarIcon(state: poller.overall,
                     unread: poller.agents.reduce(0) { $0 + $1.unreadDM },
                     thinkingCount: poller.agents.filter(\.thinking).count,
                     needsYouCount: poller.agents.filter(\.needsYou).count)
            .padding(.horizontal, 2)
    }
}

/// Small observable the App keeps in sync for the status-bar icon
final class StatusBarState: ObservableObject {
    static let shared = StatusBarState()
    @Published var agents: [AgentSnapshot] = []
    @Published var overall: OverallState = .allOffline
}

/// Keyboard selection state for the roster panel (v0.1.21). The status-bar
/// controller routes raw key events here (a local NSEvent monitor — SwiftUI
/// focus is unreliable inside an NSPopover) and the panel renders the
/// highlight from `selectedId`.
final class PanelSelection: ObservableObject {
    static let shared = PanelSelection()
    @Published var selectedId: String?
    /// Visible rows in display order, fed by the panel on every data or
    /// layout change (poll tick, active-only toggle, team collapse, hide)
    private(set) var rowIds: [String] = []
    private var agentsById: [String: AgentSnapshot] = [:]

    func update(rows: [AgentSnapshot]) {
        rowIds = rows.map(\.id)
        // Duplicate ids would be a provider bug; keep the first row (same
        // defensive stance as the transition detector — degrade, don't trap)
        agentsById = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if let sel = selectedId, !rowIds.contains(sel) {
            selectedId = rowIds.first
        }
    }

    /// Move the selection by whole rows; the first press from nothing selects
    /// the top (down) / bottom (up) row, and the ends clamp.
    func move(_ delta: Int) {
        guard !rowIds.isEmpty else { return }
        if let sel = selectedId, let i = rowIds.firstIndex(of: sel) {
            selectedId = rowIds[min(max(i + delta, 0), rowIds.count - 1)]
        } else {
            selectedId = delta >= 0 ? rowIds.first : rowIds.last
        }
    }

    /// The agent under the selection (nil when nothing is selected)
    func selectedAgent() -> AgentSnapshot? {
        selectedId.flatMap { agentsById[$0] }
    }
}

/// Standalone Preferences window (opened from the icon's right-click menu)
final class PreferencesWindowController: NSObject, NSWindowDelegate {
    static let shared = PreferencesWindowController()
    private var window: NSWindow?

    func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        w.title = "Preferences"
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = NSHostingView(rootView: PreferencesView(poller: LivePollerHolder.poller))
        w.center()
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = w
    }

    func windowWillClose(_ notification: Notification) {
        window = nil   // rebuild with fresh state next time
    }
}

/// The settings UI, standalone (formerly the panel's disclosure section)
struct PreferencesView: View {
    @ObservedObject var poller: SeatPoller
    @AppStorage("srcVirtualOffice") private var srcVirtualOffice = false
    @AppStorage("srcClaudeCode") private var srcClaudeCode = true
    @AppStorage("srcCodex") private var srcCodex = true
    @AppStorage("srcHermes") private var srcHermes = true
    @AppStorage("notifyDM") private var notifyDM = true
    @AppStorage("notifyThinkingStart") private var notifyThinkingStart = false
    @AppStorage("notifyThinkingEnd") private var notifyThinkingEnd = false
    @AppStorage("notifyPresence") private var notifyPresence = false
    @State private var endpointText: String = UserDefaults.standard.string(forKey: "endpoint")
        ?? SettingsStore.defaultEndpoint
    @State private var officeText: String = UserDefaults.standard.string(forKey: "officeURL")
        ?? SettingsStore.defaultOffice
    @State private var saveNote = ""
    @State private var launchOn = SMAppService.mainApp.status == .enabled

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("Sources").font(.system(size: 12, weight: .bold))
                Toggle("Claude Code (local)", isOn: $srcClaudeCode).font(.system(size: 12))
                    .onChange(of: srcClaudeCode) { _, on in poller.useClaudeCode = on }
                Toggle("Codex (local)", isOn: $srcCodex).font(.system(size: 12))
                    .onChange(of: srcCodex) { _, on in poller.useCodex = on }
                Toggle("Hermes (local)", isOn: $srcHermes).font(.system(size: 12))
                    .onChange(of: srcHermes) { _, on in poller.useHermes = on }
                Toggle("Custom HTTP source (compact)", isOn: $srcVirtualOffice).font(.system(size: 12))
                    .onChange(of: srcVirtualOffice) { _, on in poller.useVirtualOffice = on }
                Divider()
                Text("Endpoints").font(.system(size: 12, weight: .bold))
                VStack(alignment: .leading, spacing: 4) {
                    Text("Data source (compact JSON)").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("", text: $endpointText).font(.system(size: 11, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                    Text("Full UI URL").font(.system(size: 11)).foregroundStyle(.secondary)
                    TextField("", text: $officeText).font(.system(size: 11, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                    Button("Save") { save() }.font(.system(size: 11))
                }
                Divider()
                Text("Notifications").font(.system(size: 12, weight: .bold))
                Toggle("New messages", isOn: $notifyDM).font(.system(size: 12))
                Toggle("Work started", isOn: $notifyThinkingStart).font(.system(size: 12))
                Toggle("Work finished", isOn: $notifyThinkingEnd).font(.system(size: 12))
                Toggle("Presence changes", isOn: $notifyPresence).font(.system(size: 12))
                HStack {
                    Spacer()
                    Button("Send test notification") {
                        Notifier.shared.post(title: "Test notification",
                            body: "If you can read this and click it, notifications work",
                            click: Notifier.ClickAction(url: SettingsStore.officeURL.absoluteString, command: nil))
                    }.font(.system(size: 11))
                }
                Divider()
                Text("General").font(.system(size: 12, weight: .bold))
                if SettingsStore.isBundled {
                    Toggle("Launch at login", isOn: $launchOn).font(.system(size: 12))
                        .onChange(of: launchOn) { _, on in
                            do {
                                if on { try SMAppService.mainApp.register() }
                                else { try SMAppService.mainApp.unregister() }
                            } catch {
                                saveNote = "Auto-launch failed: \(error.localizedDescription)"
                                launchOn = SMAppService.mainApp.status == .enabled
                            }
                        }
                }
                let hiddenList = UserDefaults.standard.string(forKey: "hiddenAgents")?
                    .split(separator: "\u{1f}").map(String.init) ?? []
                if !hiddenList.isEmpty {
                    Text("Hidden agents (click to unhide)").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                    ForEach(hiddenList, id: \.self) { hid in
                        Button(hid) {
                            HiddenAgents.toggle(hid)
                            poller.poll()
                        }.font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                if !saveNote.isEmpty {
                    Text(saveNote).font(.system(size: 11)).foregroundStyle(saveNote.hasPrefix("Saved") ? .green : .orange)
                }
                Spacer(minLength: 8)
            }
            .padding(16)
        }
        .frame(width: 420, height: 480)
    }

    private func save() {
        guard let u = URL(string: endpointText), u.scheme != nil else {
            saveNote = "Invalid endpoint"; return
        }
        UserDefaults.standard.set(endpointText, forKey: "endpoint")
        poller.setEndpoint(u)
        guard let o = URL(string: officeText), o.scheme != nil else {
            saveNote = "Invalid office URL"; return
        }
        UserDefaults.standard.set(officeText, forKey: "officeURL")
        saveNote = "Saved \(Date().formatted(.dateTime.hour().minute().second()))"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { saveNote = "" }
    }
}

/// Panel content host for the popover
struct PopupRoot: View {
    @ObservedObject var poller = StatusBarState.shared
    var body: some View {
        PopupView(poller: LivePollerHolder.poller)
    }
}

enum LivePollerHolder {
    static var poller: SeatPoller!
}

// MARK: - Update check

enum UpdateChecker {
    static let repo = "wezchow/agents-widget"

    static func currentVersion() -> String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Compare dotted versions; true when remote > local
    static func isRemoteNewer(remote: String, local: String) -> Bool {
        func parts(_ s: String) -> [Int] { s.split(separator: ".").map { Int($0) ?? 0 } }
        let r = parts(remote), l = parts(local)
        for i in 0..<max(r.count, l.count) {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }

    /// Fetch the latest release tag from the GitHub API and notify the user.
    static func check() {
        let local = currentVersion()
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            DispatchQueue.main.async {
                guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let tag = obj["tag_name"] as? String else {
                    Notifier.shared.post(title: "Update check failed",
                                         body: "Could not reach github.com — try again later")
                    return
                }
                let remote = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
                if isRemoteNewer(remote: remote, local: local) {
                    Notifier.shared.post(title: "Update available",
                                         body: "v\(remote) is out (you run v\(local)) — click to open the release",
                                         click: Notifier.ClickAction(url: "https://github.com/\(repo)/releases/latest", command: nil))
                } else {
                    Notifier.shared.post(title: "Up to date",
                                         body: "v\(local) is the latest release")
                }
            }
        }.resume()
    }
}

// MARK: - Notification throttling & aggregation

/// Coalesce events inside a 5s window: a single event sends as-is; multiple
/// merge into one notice ("3 agents started working: eva, planner, qa").
/// Rationale: 13 active agents produce 1400+ messages/hour; per-event
/// notifications would be an unusable flood.
struct PendingNotice: Hashable {
    let who: String
    let what: String
    let weight: Int   // 0 = DM (important, always solo) 1 = work 2 = presence
    let click: Notifier.ClickAction?   // carried through to notification click
}

final class NotifierAggregator {
    private var buffer: [PendingNotice] = []
    private var flushScheduled = false
    /// Cold-start quiet period: the first snapshot replays presence as
    /// transitions — drop non-DM events for the first 30s after launch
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
        // Dedupe (the same agent/event can appear multiple times per window)
        var seen = Set<PendingNotice>()
        let uniq = buffer.filter { seen.insert($0).inserted }
        // DMs always deliver solo (most important, never merged)
        let dms = uniq.filter { $0.weight == 0 }
        for dm in dms {
            Notifier.shared.post(title: dm.who, body: dm.what, click: dm.click)
        }
        let rest = uniq.filter { $0.weight > 0 }
        guard !rest.isEmpty else { return }
        // Group by event kind and aggregate
        let byKind = Dictionary(grouping: rest, by: \.what)
        for (what, group) in byKind {
            if group.count == 1, let only = group.first {
                Notifier.shared.post(title: only.who, body: what, click: only.click)
            } else {
                let names = group.prefix(4).map(\.who).joined(separator: ", ")
                let more = group.count > 4 ? " +\(group.count - 4)" : ""
                Notifier.shared.post(title: "\(group.count) agents \(what)",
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

    /// Transition callback (main thread) — the app side filters by user settings
    var onTransitions: (([TransitionEvent]) -> Void)?

    private var stopped = false
    private(set) var endpoint: URL
    private var prevById: [String: AgentSnapshot] = [:]
    private var firstPoll = true

    // Source toggles (bound to the settings panel)
    var useVirtualOffice = false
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

    /// Recursive chained polling: schedule the next round with asyncAfter
    /// from inside the completion callback. Never use Timer — in an SPM
    /// MenuBarExtra process, both Combine and Foundation Timers stall after
    /// the first fire (verified empirically).
    func start(interval: TimeInterval = 2) {
        stopped = false
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            self?.poll()
        }
    }

    func stop() { stopped = true }

    func poll() {
        // Async source first (virtual-office HTTP): fetch, then assemble the
        // full snapshot across all sources. Without async sources, assemble
        // immediately.
        if useVirtualOffice {
            voProvider.fetch { [weak self] in
                guard let self else { return }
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

    private func detectTransitions(_ newAgents: [AgentSnapshot]) -> [TransitionEvent] {
        var events: [TransitionEvent] = []
        // Identity is per-session (providers key rows by session id, not the
        // display name). The uniquing closure is a last-resort guard: a future
        // provider that emits duplicate ids must degrade to one merged row,
        // not crash the app — v0.1.10 hit exactly that trap here (SIGTRAP in
        // Dictionary(uniqueKeysWithValues:)) when two codex rollouts shared a
        // cwd-derived display name.
        let newById = Dictionary(newAgents.map { ($0.id, $0) },
                                 uniquingKeysWith: { a, _ in a })
        if !firstPoll {
            for s in newAgents {
                guard let p = prevById[s.id] else { continue }
                if s.needsYou && !p.needsYou { events.append(TransitionEvent(kind: .needsYou, agent: s)) }
                if s.unreadDM > p.unreadDM { events.append(TransitionEvent(kind: .newDM(count: s.unreadDM - p.unreadDM), agent: s)) }
                if s.thinking && !p.thinking { events.append(TransitionEvent(kind: .thinkingStart, agent: s)) }
                if !s.thinking && p.thinking { events.append(TransitionEvent(kind: .thinkingEnd, agent: s)) }
                if s.online && !p.online { events.append(TransitionEvent(kind: .cameOnline, agent: s)) }
                if !s.online && p.online { events.append(TransitionEvent(kind: .wentOffline, agent: s)) }
            }
        }
        firstPoll = false
        prevById = newById
        return events
    }

    var overall: OverallState {
        if sourceErrors.values.contains(where: { !$0.isEmpty }) { return .error }
        if agents.contains(where: { $0.needsYou }) { return .needsYou }
        if agents.contains(where: { $0.unreadDM > 0 }) { return .donePending }
        if agents.contains(where: { $0.thinking }) { return .thinking }
        if agents.contains(where: { $0.online }) { return .idle }
        return .allOffline
    }
}

// MARK: - Views

/// Perform the row's click action: URL → browser; a live TUI → focus its
/// existing terminal tab; otherwise command → new Terminal window
func performAgentAction(_ agent: AgentSnapshot) {
    if let url = agent.actionURL {
        NSWorkspace.shared.open(url)
        return
    }
    if let tty = agent.focusTTY, focusTerminalTab(tty: tty) { return }
    if let cmd = agent.actionCommand {
        runInTerminal(cmd)
    }
}

struct AgentRow: View {
    let agent: AgentSnapshot
    var selected: Bool = false
    var onSettingsChanged: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(Color(hex: agent.color) ?? .accentColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(agent.detail).font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            .frame(width: 148, alignment: .leading)
            if agent.needsYou {
                // amber: waiting on you
                Image(systemName: "exclamationmark.circle").font(.system(size: 10)).foregroundStyle(.orange)
                Text("needs you").font(.system(size: 11, weight: .bold)).foregroundStyle(.orange)
            } else if agent.unreadDM > 0 {
                // green: done, waiting for you to look
                Image(systemName: "checkmark.circle.fill").font(.system(size: 10)).foregroundStyle(.green)
                Text("\(agent.unreadDM)").font(.system(size: 11, weight: .bold)).foregroundStyle(.green)
            } else if agent.thinking {
                // blue: working
                ThinkingDots().frame(width: 26)
                Text("working").font(.system(size: 11)).foregroundStyle(.blue)
            } else if agent.online {
                // white: idle
                Image(systemName: "circle").font(.system(size: 8)).foregroundStyle(.white.opacity(0.7))
                Text("idle").font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
            } else {
                Image(systemName: "powersleep").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 1)
        .background(
            // Keyboard-selection highlight (v0.1.21); also gives the mouse
            // cursor feedback beyond the pointing-hand it had before
            RoundedRectangle(cornerRadius: 5)
                .fill(selected ? Color.accentColor.opacity(0.32) : Color.clear)
        )
        .contentShape(Rectangle())
        .onHover { h in
            if h { NSCursor.pointingHand.push() } else { NSCursor.pop() }
        }
        .onTapGesture { performAgentAction(agent) }
        .contextMenu {
            if agent.focusTTY != nil {
                Button {
                    _ = focusTerminalTab(tty: agent.focusTTY!)
                } label: {
                    Label("Focus Terminal", systemImage: "rectangle.on.rectangle")
                }
            }
            if agent.actionCommand != nil {
                Button {
                    runInTerminal(agent.actionCommand!)
                } label: {
                    Label("Resume in New Window", systemImage: "macwindow.and.arrow.forward.rectangle")
                }
            }
            if let dir = agent.workingDir {
                Button {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dir)
                } label: {
                    Label("Open Working Directory", systemImage: "folder")
                }
            }
            if let sid = agent.sessionId {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sid, forType: .string)
                } label: {
                    Label("Copy Session ID", systemImage: "doc.on.doc")
                }
            }
            Divider()
            Button {
                HiddenAgents.toggle(agent.id)
                onSettingsChanged()
            } label: {
                Label("Hide This Agent", systemImage: "eye.slash")
            }
        }
    }
}

/// Hidden-agent roster persisted in UserDefaults (right-click → Hide).
/// Stored as a joined string (same light pattern as collapsed teams).
enum HiddenAgents {
    static func contains(_ id: String) -> Bool {
        Set(UserDefaults.standard.string(forKey: "hiddenAgents")?.split(separator: "\u{1f}").map(String.init) ?? []).contains(id)
    }
    static func toggle(_ id: String) {
        var s = Set(UserDefaults.standard.string(forKey: "hiddenAgents")?.split(separator: "\u{1f}").map(String.init) ?? [])
        if s.contains(id) { s.remove(id) } else { s.insert(id) }
        UserDefaults.standard.set(s.joined(separator: "\u{1f}"), forKey: "hiddenAgents")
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
    /// Number of agents waiting on you — the amber badge counts WAITING
    /// agents, not working ones (the pre-0.1.21 badge showed thinkingCount,
    /// which read as "N agents need you" while meaning "N are working")
    var needsYouCount: Int = 0
    @State private var pulse = false

    var body: some View {
        switch state {
        case .allOffline:
            // off — no agent
            Image(systemName: "powersleep").font(.system(size: 12)).foregroundStyle(.secondary)
        case .idle:
            // white — online, waiting
            Image(systemName: "circle").font(.system(size: 10)).foregroundStyle(.white.opacity(0.85))
        case .thinking:
            // blue — working (pulsing brain + count)
            HStack(spacing: 1) {
                Image(systemName: "brain").font(.system(size: 13))
                    .foregroundStyle(.blue)
                    .offset(y: pulse ? -1.5 : 1)
                    .animation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true), value: pulse)
                    .onAppear { pulse = true }
                if thinkingCount > 1 {
                    Text("\(thinkingCount)").font(.system(size: 10, weight: .bold)).foregroundStyle(.blue)
                }
            }
        case .donePending:
            // green — finished, waiting for you to look
            Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(.green)
                .overlay(alignment: .topTrailing) {
                    if unread > 0 {
                        Text("\(unread)").font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white).padding(2).background(Circle().fill(.green))
                            .offset(x: 8, y: -4)
                    }
                }
        case .needsYou:
            // amber — someone is waiting on a human decision — top urgency
            HStack(spacing: 1) {
                Image(systemName: "exclamationmark.circle.fill").font(.system(size: 12)).foregroundStyle(.orange)
                if needsYouCount > 1 {
                    Text("\(needsYouCount)").font(.system(size: 10, weight: .bold)).foregroundStyle(.orange)
                }
            }
        case .error:
            // red — a source is failing
            Image(systemName: "xmark.octagon.fill").font(.system(size: 12)).foregroundStyle(.red)
        }
    }
}

struct PopupView: View {
    @ObservedObject var poller: SeatPoller
    @ObservedObject private var selection = PanelSelection.shared
    /// Off by default: an external HTTP source needs the user to have a matching
    /// service and configure its endpoint. The three local sources are
    /// discovered automatically, so they default on.
    @AppStorage("srcVirtualOffice") private var srcVirtualOffice = false
    @AppStorage("srcClaudeCode") private var srcClaudeCode = true
    @AppStorage("srcCodex") private var srcCodex = true
    @AppStorage("srcHermes") private var srcHermes = true
    @AppStorage("notifyDM") private var notifyDM = true
    @AppStorage("notifyThinkingStart") private var notifyThinkingStart = false
    @AppStorage("notifyThinkingEnd") private var notifyThinkingEnd = false
    @AppStorage("notifyPresence") private var notifyPresence = false
    @State private var showSettings = false
    /// Defaults to true: when opening the panel you usually care about who is
    /// actually working (31/37 local hermes profiles are stale — don't drown them)
    /// Defaults to false: every open TUI/session stays visible — an idle agent you
    /// left open is still "an agent I'm running". The filter remains a toggle.
    @AppStorage("activeOnly") private var activeOnly = false
    /// Collapse state remembered per team (stored as a light joined string)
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

    init(poller: SeatPoller) {
        self.poller = poller
        _panelMetrics = State(initialValue: PopupView.computeMetrics(
            agents: [], activeOnly: false))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header summary + active-only toggle
            HStack(spacing: 8) {
                Text(summaryText).font(.system(size: 12, weight: .semibold))
                Spacer()
                if !poller.connected {
                    Label(poller.lastError ?? "offline", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10)).foregroundStyle(.red)
                        .lineLimit(1).truncationMode(.middle)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text("active only").font(.system(size: 10)).foregroundStyle(.secondary)
                Toggle("", isOn: $activeOnly).toggleStyle(.switch).controlSize(.mini)
                    .labelsHidden()
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            Divider()

            // Agent list grouped by team (click a row to trigger its action)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(groupedTeams, id: \.0) { team, teamAgents in
                            // Group header: collapsible + busy badge
                            HStack(spacing: 4) {
                                Image(systemName: collapsedTeams.contains(team) ? "chevron.right" : "chevron.down")
                                    .font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                                Text(team.uppercased()).font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary).tracking(1)
                                let busy = teamAgents.filter { $0.thinking || $0.unreadDM > 0 || $0.needsYou }.count
                                if busy > 0 {
                                    Text("\(busy)").font(.system(size: 8, weight: .bold))
                                        .foregroundStyle(.white).padding(.horizontal, 4).padding(.vertical, 1)
                                        .background(Capsule().fill(.orange))
                                }
                                Spacer()
                                Text("\(visibleAgents(teamAgents).count)/\(teamAgents.filter { !HiddenAgents.contains($0.id) }.count)")
                                    .font(.system(size: 9)).foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 10).padding(.top, 6)
                            .contentShape(Rectangle())
                            .onTapGesture { toggleCollapse(team) }
                            if !collapsedTeams.contains(team) {
                                ForEach(sortedAgents(visibleAgents(teamAgents))) { agent in
                                    AgentRow(agent: agent, selected: selection.selectedId == agent.id) {
                                        poller.poll()
                                        // Hidden rows change the visible list without changing the
                                        // snapshot — keep the keyboard roster in sync here too
                                        PanelSelection.shared.update(rows: flatRows)
                                    }
                                }
                            }
                        }
                    }
                }
                .onReceive(selection.$selectedId) { id in
                    // Keep the keyboard selection visible while walking long rosters
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
            .frame(height: panelMetrics.listHeight)

            Divider()

            // Settings
            VStack(alignment: .leading, spacing: 4) {
                DisclosureGroup("Settings", isExpanded: $showSettings) {
                    VStack(alignment: .leading, spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Data source (compact JSON)").font(.system(size: 10)).foregroundStyle(.secondary)
                            HStack {
                                TextField("", text: $endpointText).font(.system(size: 10, design: .monospaced))
                                    .textFieldStyle(.roundedBorder)
                                Button("Save") { save() }.font(.system(size: 10))
                            }
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Full UI URL").font(.system(size: 10)).foregroundStyle(.secondary)
                            HStack {
                                TextField("", text: $officeText).font(.system(size: 10, design: .monospaced))
                                    .textFieldStyle(.roundedBorder)
                                Button("Save") { save() }.font(.system(size: 10))
                            }
                        }
                        Divider()
                        Text("Sources").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                        Toggle("Custom HTTP source (compact)", isOn: $srcVirtualOffice).font(.system(size: 11))
                            .onChange(of: srcVirtualOffice) { _, on in poller.useVirtualOffice = on }
                        Toggle("Claude Code (local)", isOn: $srcClaudeCode).font(.system(size: 11))
                            .onChange(of: srcClaudeCode) { _, on in poller.useClaudeCode = on }
                        Toggle("Codex (local)", isOn: $srcCodex).font(.system(size: 11))
                            .onChange(of: srcCodex) { _, on in poller.useCodex = on }
                        Toggle("Hermes (local)", isOn: $srcHermes).font(.system(size: 11))
                            .onChange(of: srcHermes) { _, on in poller.useHermes = on }
                        Divider()
                        Toggle("Notify: new messages", isOn: $notifyDM).font(.system(size: 11))
                        Toggle("Notify: work started", isOn: $notifyThinkingStart).font(.system(size: 11))
                        Toggle("Notify: work finished", isOn: $notifyThinkingEnd).font(.system(size: 11))
                        Toggle("Notify: presence changes", isOn: $notifyPresence).font(.system(size: 11))
                        HStack {
                            Spacer()
                            Button("Send test notification") {
                                Notifier.shared.post(title: "Test notification",
                                    body: "If you can read this and click it, notifications work",
                                    click: Notifier.ClickAction(url: SettingsStore.officeURL.absoluteString, command: nil))
                            }.font(.system(size: 10))
                        }
                        let hiddenList = UserDefaults.standard.string(forKey: "hiddenAgents")?
                            .split(separator: "\u{1f}").map(String.init) ?? []
                        if !hiddenList.isEmpty {
                            Divider()
                            Text("Hidden agents (click to unhide)").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                            ForEach(hiddenList, id: \.self) { hid in
                                Button(hid) {
                                    HiddenAgents.toggle(hid)
                                    poller.poll()
                                }.font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                        if SettingsStore.isBundled {
                            Divider()
                            Toggle("Launch at login", isOn: $launchOn).font(.system(size: 11))
                                .onChange(of: launchOn) { _, on in setAutoLaunch(on) }
                        } else {
                            Text("Bare SPM process: notifications/auto-launch unavailable — build an .app with scripts/build-app.sh").font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        if !saveNote.isEmpty {
                            Text(saveNote).font(.system(size: 10)).foregroundStyle(saveNote.hasPrefix("Saved") ? .green : .orange)
                        }
                    }
                    .padding(.top, 4)
                }
                .font(.system(size: 11))
            }
            .padding(.horizontal, 10).padding(.vertical, 6)

            Divider()

            HStack {
                Button("Open Web UI") { NSWorkspace.shared.open(SettingsStore.officeURL) }
                Spacer()
                Button("v\(Self.appVersion)") {
                    NSWorkspace.shared.open(URL(string: "https://github.com/wezchow/agents-widget/releases")!)
                }.foregroundStyle(.secondary)
                Text("·").foregroundStyle(.secondary)
                Button("Refresh Now") { poller.poll() }.keyboardShortcut("r")
                Text("·").foregroundStyle(.secondary)
                Button("Check for Updates") { UpdateChecker.check() }
                Text("·").foregroundStyle(.secondary)
                Button("Quit") { NSApplication.shared.terminate(nil) }.keyboardShortcut("q")
            }
            .padding(8)
        }
        .frame(width: panelMetrics.width)
        .onAppear {
            panelMetrics = PopupView.computeMetrics(agents: poller.agents, activeOnly: activeOnly)
            PanelSelection.shared.update(rows: flatRows)
        }
        .onChange(of: poller.agents) { _, _ in
            PanelSelection.shared.update(rows: flatRows)
        }
        .onChange(of: activeOnly) { _, _ in
            PanelSelection.shared.update(rows: flatRows)
        }
        .onChange(of: collapsedTeamsRaw) { _, _ in
            PanelSelection.shared.update(rows: flatRows)
        }
        .contextMenu {
            Button {
                NSWorkspace.shared.open(SettingsStore.officeURL)
            } label: {
                Label("Open Web UI", systemImage: "globe")
            }
            Button { poller.poll() } label: {
                Label("Refresh Now", systemImage: "arrow.clockwise")
            }
            Divider()
            Button { UpdateChecker.check() } label: {
                Label("Check for Updates…", systemImage: "arrow.triangle.2.circlepath")
            }
            Divider()
            Button { NSApplication.shared.terminate(nil) } label: {
                Label("Quit Agents Widget", systemImage: "power")
            }.keyboardShortcut("q")
        }
        .buttonStyle(.borderless)
    }

    private func save() {
        guard let u = URL(string: endpointText), u.scheme != nil else {
            saveNote = "Invalid endpoint"; return
        }
        UserDefaults.standard.set(endpointText, forKey: "endpoint")
        poller.setEndpoint(u)
        guard let o = URL(string: officeText), o.scheme != nil else {
            saveNote = "Invalid office URL"; return
        }
        UserDefaults.standard.set(officeText, forKey: "officeURL")
        saveNote = "Saved \(Date().formatted(.dateTime.hour().minute().second()))"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { saveNote = "" }
    }

    private func setAutoLaunch(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            saveNote = "Auto-launch failed: \(error.localizedDescription)"
            launchOn = SMAppService.mainApp.status == .enabled
        }
    }

    var summaryText: String {
        let online = poller.agents.filter(\.online).count
        let thinking = poller.agents.filter(\.thinking).count
        let unread = poller.agents.reduce(0) { $0 + $1.unreadDM }
        return "online \(online) · working \(thinking) · unread \(unread)"
    }

    /// In-group ordering: needs-you > done > working > idle > offline
    private func sortedAgents(_ all: [AgentSnapshot]) -> [AgentSnapshot] {
        all.sorted { a, b in
            func rank(_ x: AgentSnapshot) -> Int {
                if x.needsYou { return 0 }
                if x.unreadDM > 0 { return 1 }
                if x.thinking { return 2 }
                if x.online { return 3 }
                return 4
            }
            let (ra, rb) = (rank(a), rank(b))
            return ra == rb ? a.name < b.name : ra < rb
        }
    }

    /// activeOnly mode: show only agents that need you, have something to read,
    /// or are working. Hidden agents (right-click → Hide) never show.
    private func visibleAgents(_ all: [AgentSnapshot]) -> [AgentSnapshot] {
        all.filter { !HiddenAgents.contains($0.id) }
           .filter { !activeOnly || $0.thinking || $0.unreadDM > 0 || $0.needsYou }
    }

    /// Cached panel metrics — recomputing frame sizes from @Published data on
    /// every poll tick drives a DisplayList update storm (~12% CPU measured).
    /// Refreshed at most every 30s, same pattern as the tooltip cache.
    @State private var panelMetrics: PanelMetrics
    struct PanelMetrics {
        var listHeight: CGFloat = 440
        var width: CGFloat = 460
    }
    static func computeMetrics(agents: [AgentSnapshot], activeOnly: Bool) -> PanelMetrics {
        let rows = agents.filter { !activeOnly || $0.thinking || $0.unreadDM > 0 || $0.needsYou }.count
        let groups = Set(agents.map(\.team)).count
        let h = CGFloat(min(max(320, 40 + groups * 24 + rows * 26), 720))
        let longest = agents.map { "\($0.name)  \($0.detail)" }.max(by: { $0.count < $1.count })?.count ?? 0
        let w = CGFloat(min(max(420, 300 + longest * 6), 640))
        return PanelMetrics(listHeight: h, width: w)
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    var groupedTeams: [(String, [AgentSnapshot])] {
        Dictionary(grouping: poller.agents, by: \.team)
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }

    /// Visible rows in display order — exactly what the keyboard walks
    private var flatRows: [AgentSnapshot] {
        groupedTeams.flatMap { team, teamAgents in
            collapsedTeams.contains(team) ? [] : sortedAgents(visibleAgents(teamAgents))
        }
    }
}

// MARK: - App

@main
struct AgentsWidgetApp: App {
    @StateObject private var poller: SeatPoller

    init() {
        let p = SeatPoller(endpoint: SettingsStore.endpoint)
        _poller = StateObject(wrappedValue: p)
        // Seed source toggles from persisted settings — the @AppStorage bindings
        // only propagate on user interaction, so without this a restart silently
        // re-enables every source the user turned off.
        let d = UserDefaults.standard
        p.useVirtualOffice = d.object(forKey: "srcVirtualOffice") as? Bool ?? false
        p.useClaudeCode = d.object(forKey: "srcClaudeCode") as? Bool ?? true
        p.useCodex = d.object(forKey: "srcCodex") as? Bool ?? true
        p.useHermes = d.object(forKey: "srcHermes") as? Bool ?? true
        // Transitions → notifications (throttled: events inside the same 5s window coalesce)
        let agg = NotifierAggregator()
        p.onTransitions = { events in
            for e in events {
                let click = e.clickAction
                switch e.kind {
                case .needsYou:
                    // amber — always notify solo, regardless of thinking toggles
                    agg.add(.init(who: e.agent.name, what: "needs you — waiting on a human",
                                  weight: 0, click: click))
                case .newDM(let n):
                    if d.object(forKey: "notifyDM") as? Bool ?? true {
                        agg.add(.init(who: e.agent.name,
                                      what: "\(n) new message\(n == 1 ? "" : "s")",
                                      weight: 0, click: click))
                    }
                case .thinkingStart:
                    if d.object(forKey: "notifyThinkingStart") as? Bool ?? false {
                        agg.add(.init(who: e.agent.name, what: "started working",
                                      weight: 1, click: click))
                    }
                case .thinkingEnd:
                    if d.object(forKey: "notifyThinkingEnd") as? Bool ?? false {
                        agg.add(.init(who: e.agent.name, what: "finished working",
                                      weight: 1, click: click))
                    }
                case .cameOnline:
                    if d.object(forKey: "notifyPresence") as? Bool ?? false {
                        agg.add(.init(who: e.agent.name, what: "came online",
                                      weight: 2, click: click))
                    }
                case .wentOffline:
                    if d.object(forKey: "notifyPresence") as? Bool ?? false {
                        agg.add(.init(who: e.agent.name, what: "went offline",
                                      weight: 2, click: click))
                    }
                }
            }
        }
        p.start()
        Notifier.shared.bootstrap()
        LivePollerHolder.poller = p
        // Mirror poller state into the status-bar icon observable
        p.$agents.sink { _ in
            StatusBarState.shared.agents = p.agents
            StatusBarState.shared.overall = p.overall
        }.store(in: &Self.cancellables)
        // Poll requests from the NSMenu (Refresh Now)
        NotificationCenter.default.publisher(for: .requestPoll)
            .sink { _ in p.poll() }
            .store(in: &Self.cancellables)
        // Build the status item as soon as the app finishes launching.
        // (A Settings-scene onAppear is NOT guaranteed on launch — the icon
        // disappeared entirely when no Settings window ever opened.)
        DispatchQueue.main.async {
            StatusBarController.shared.setup()
        }
    }

    private static var cancellables: Set<AnyCancellable> = []

    var body: some Scene {
        // Shell scene: the real UI moved to a manual NSStatusItem
        // (MenuBarExtra cannot distinguish left/right clicks on the icon)
        Settings {
            EmptyView()
                .onAppear {
                    if StatusBarController.shared.statusItem == nil {
                        StatusBarController.shared.setup()
                    }
                }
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

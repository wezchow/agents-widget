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
        case stuckStart
        case contextHigh(percent: Int)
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

// MARK: - Design tokens ("Command Center" visual language)

/// One place for every color/size/radius the UI uses. Semantic, not literal:
/// consumers reference meaning (needsYou), never hex values.
enum DS {
    // Hybrid palette (Linear stats × Raycast glow)
    static let needsYou = Color(red: 1.00, green: 0.70, blue: 0.14)   // amber #ffb224
    static let done     = Color(red: 0.29, green: 0.87, blue: 0.50)   // green #4ade80
    static let working  = Color(red: 0.56, green: 0.58, blue: 1.00)   // violet #8e95ff
    static let stuck    = Color(red: 0.91, green: 0.54, blue: 0.37)   // rust #e8895f — between working and urgent
    static let idle     = Color(red: 0.42, green: 0.42, blue: 0.47)   // #6b6b7b
    static let offline  = Color(red: 0.35, green: 0.35, blue: 0.40)

    // Typography scale (compact panel)
    static let titleSize: CGFloat = 12
    static let bodySize: CGFloat = 11.5
    static let captionSize: CGFloat = 10
    static let microSize: CGFloat = 9

    // Shape
    static let rowRadius: CGFloat = 6
    static let edgeBarWidth: CGFloat = 2.5

    // Group header metadata
    static let groupColors: [String: Color] = [
        "Pinned": Color.white.opacity(0.92),
        "Needs You": needsYou, "Done": done, "Working": working,
        "Online": idle, "Offline": offline,
    ]

    // Spacing rhythm — generous whitespace (user direction: breathe)
    static let rowSpacing: CGFloat = 4
    static let rowMinHeight: CGFloat = 38
    static let panelPadding: CGFloat = 14

    // Panel backdrop (drawn once by the shell, shared by every page)
    static let panelGradient = LinearGradient(
        colors: [Color(red: 0.078, green: 0.082, blue: 0.098),
                 Color(red: 0.059, green: 0.063, blue: 0.078)],
        startPoint: .top, endPoint: .bottom)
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
    /// Observable auth state for the Preferences page banner
    @Published var authorizationStatus: UNAuthorizationStatus = .notDetermined

    func bootstrap() {
        guard SettingsStore.isBundled else {
            print("[notify] not running as .app bundle — notifications unavailable (build with scripts/build-app.sh)")
            return
        }
        let c = UNUserNotificationCenter.current()
        center = c
        c.delegate = self
        // Show notifications even while the menu bar app is frontmost
        //
        // Ad-hoc signed apps hit UNErrorDomain error 1 ("notification not
        // available") on a plain .alert request — the system declines to
        // even show the prompt for a re-installed unsigned bundle. The
        // working path: ask for PROVISIONAL first (silently granted,
        // delivers banners quietly), then upgrade to full .alert. If the
        // provisional request also fails, notifications are genuinely
        // unavailable and the Preferences banner shows it.
        let requestFull: (UNNotificationSettings) -> Void = { [weak self] settings in
            guard settings.authorizationStatus != .authorized else {
                self?.authorized = true
                return
            }
            c.requestAuthorization(options: [.alert, .sound]) { granted, error in
                print("[notify] full auth granted=\(granted) error=\(error?.localizedDescription ?? "none")")
                self?.authorized = granted
                if let error { print("[notify] auth error: \(error.localizedDescription)") }
            }
        }
        c.getNotificationSettings { settings in
            print("[notify] current status: \(settings.authorizationStatus.rawValue)")
            switch settings.authorizationStatus {
            case .notDetermined:
                c.requestAuthorization(options: [.alert, .sound, .provisional]) { [weak self] granted, error in
                    print("[notify] auth (alert+provisional) granted=\(granted) error=\(error?.localizedDescription ?? "none")")
                    self?.authorized = granted
                    if let error { print("[notify] auth error: \(error.localizedDescription)") }
                    // Re-read: provisional may have been granted even when
                    // the alert part failed
                    c.getNotificationSettings { s2 in
                        DispatchQueue.main.async {
                            self?.authorizationStatus = s2.authorizationStatus
                        }
                        requestFull(s2)
                    }
                }
            case .denied:
                print("[notify] DENIED — enable in System Settings › Notifications › Agents Widget")
                DispatchQueue.main.async {
                    self.authorizationStatus = .denied
                }
            default:
                DispatchQueue.main.async {
                    self.authorized = true
                    self.authorizationStatus = settings.authorizationStatus
                }
            }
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
    var err: NSDictionary?
    NSAppleScript(source: apple)?.executeAndReturnError(&err)
    if let err { print("[terminal] run-in-terminal failed: \(err)") }
}

/// Focus the ALREADY-OPEN terminal tab hosting the given tty (Codex Micro's
/// "double-tap brings the window front" behavior). Tries iTerm2 first, then
/// Terminal.app; returns false when neither has it (caller falls back to
/// opening a new session).
/// Errors are PRINTED, not swallowed: re-deploying the ad-hoc bundle makes
/// macOS treat the app as new and silently revokes Automation (TCC)
/// permission — nil-error calls used to turn that into an invisible failure
/// ("click stopped working" with no clue why).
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
    var err: NSDictionary?
    if let ok = NSAppleScript(source: iTerm)?.executeAndReturnError(&err),
       ok.booleanValue { return true }
    if let err { print("[terminal] iTerm focus failed: \(err)") }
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
    var err2: NSDictionary?
    if let ok = NSAppleScript(source: term)?.executeAndReturnError(&err2),
       ok.booleanValue { return true }
    if let err2 { print("[terminal] Terminal focus failed: \(err2)") }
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
        if #available(macOS 12, *) {
            popover.appearance = NSAppearance(named: .vibrantDark)  // command-center look
        }
        popover.contentViewController = NSHostingController(rootView: PopupRoot())
        popover.delegate = self

        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.popover.close()
        }

        // External control channel: E2E harnesses and screenshot tooling can
        // open the panel / switch pages without synthetic clicks on the
        // status item (AX and CGEvent clicks are unreliable on macOS 26 —
        // this is how the README screenshots get taken reproducibly).
        // 'GURL' = kInternetEventClass/kAEOpenURL (Carbon constants are not
        // visible to SPM; the OSType literals are stable ABI).
        NSAppleEventManager.shared().setEventHandler(self,
            andSelector: #selector(handleOpenURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(0x4755524C),   // 'GURL'
            andEventID: AEEventID(0x4755524C))
    }

    /// AppleScript: `open location "agentswidget://open/cost"` — opens the
    /// panel (optionally on a page: roster / cost / prefs)
    @objc func handleOpenURL(_ event: NSAppleEventDescriptor, withReplyEvent: NSAppleEventDescriptor) {
        guard let url = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue else { return }
        // agentswidget://open/cost → host "open", path "/cost"
        let u = URL(string: url)
        let page = u?.path.isEmpty == false ? String((u?.path)!.dropFirst())
                  : (u?.host ?? "")
        // agentswidget://demo/cost — built-in generic data for screenshots
        // (never real agent names or spend numbers in repo assets)
        if u?.host == "demo" {
            if page == "cost" { CostStore.shared.loadDemoData() }
            NavState.shared.page = .cost
        }
        switch page {
        case "cost": NavState.shared.page = .cost
        case "prefs": NavState.shared.page = .prefs
        default: NavState.shared.page = .roster
        }
        if popover.isShown { return }
        guard let button = statusItem.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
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
        PanelSelection.shared.hasUsedKeyboard = true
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
        default:
            break
        }
        // Roster-only navigation: arrows/Return drive the agent list. On the
        // cost and preferences pages the keys must reach text fields etc.
        // (the NSTextView guard above already covers active editors).
        guard NavState.shared.page == .roster else { return event }
        switch event.keyCode {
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
        // Dynamic head: the agents that need you, one click to their terminal.
        // The most common action never opens the panel at all.
        let attention = StatusBarState.shared.agents.filter { $0.needsYou }
        let stuck = StatusBarState.shared.agents.filter { $0.mayBeStuck && !$0.needsYou }
        let done = StatusBarState.shared.agents.filter { !$0.needsYou && !$0.mayBeStuck && $0.unreadDM > 0 }
        if !attention.isEmpty || !stuck.isEmpty || !done.isEmpty {
            for agent in attention {
                let item = NSMenuItem(title: "⚠︎ \(agent.name)",
                                       action: #selector(focusAgent(_:)),
                                       keyEquivalent: "")
                item.representedObject = agent.id
                item.target = self
                menu.addItem(item)
            }
            // Stuck agents get their own quick-jump section — same one-click
            // reach as needs-you (a rust row is often "go look at it now")
            for agent in stuck.prefix(5) {
                let item = NSMenuItem(title: agent.name,
                                       action: #selector(focusAgent(_:)),
                                       keyEquivalent: "")
                item.representedObject = agent.id
                item.target = self
                if let img = NSImage(systemSymbolName: "hourglass",
                                     accessibilityDescription: "may be stuck") {
                    item.image = img
                }
                menu.addItem(item)
            }
            for agent in done.prefix(3) {
                let item = NSMenuItem(title: "✓ \(agent.name)",
                                       action: #selector(focusAgent(_:)),
                                       keyEquivalent: "")
                item.representedObject = agent.id
                item.target = self
                menu.addItem(item)
            }
            menu.addItem(NSMenuItem.separator())
        }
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

    @objc private func focusAgent(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String,
              let agent = StatusBarState.shared.agents.first(where: { $0.id == id }) else { return }
        performAgentAction(agent)
    }

    @objc private func openPreferences() {
        // v0.3: Preferences is a panel page — open the panel directly on it
        NavState.shared.page = .prefs
        if !popover.isShown { togglePanel() }
    }

    @objc private func openWebUI() { NSWorkspace.shared.open(SettingsStore.officeURL) }
    @objc private func refreshNow() { NotificationCenter.default.post(name: .requestPoll, object: nil) }
    @objc private func checkUpdates() { UpdateChecker.check() }
    @objc private func quitApp() { NSApplication.shared.terminate(nil) }
}

extension Notification.Name {
    static let requestPoll = Notification.Name("AgentsWidgetRequestPoll")
}

// MARK: - Panel navigation (v0.3)
// The panel is a multi-page shell with a left icon rail: Roster (attention),
// Cost (money), Preferences (config). Tasks with different visiting
// frequencies each get their own home instead of stacking onto one view —
// the side-nav pattern scales to future pages (file tracking, budgets).

enum Page: CaseIterable {
    case roster, cost, prefs
}

final class NavState: ObservableObject {
    static let shared = NavState()
    @Published var page: Page = .roster
}

/// The SwiftUI icon shown in the menu bar (observable, driven by the poller)
/// The SwiftUI icon shown in the menu bar. Redesign: the icon itself is the
/// dashboard — the attention count rides in the menu bar so the
/// highest-frequency question ("does anything need me?") needs ZERO clicks.
struct StatusBarRoot: View {
    @ObservedObject var poller = StatusBarState.shared
    var body: some View {
        let needsYou = poller.agents.filter { $0.needsYou }.count
        let done = poller.agents.filter { !$0.needsYou && $0.unreadDM > 0 }.count
        let working = poller.agents.filter { $0.thinking }.count
        HStack(spacing: 2) {
            if needsYou > 0 {
                Text("\(needsYou)")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(Capsule().fill(.orange))
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 11)).foregroundStyle(.orange)
            } else if done > 0 {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12)).foregroundStyle(.green)
                Text("\(done)").font(.system(size: 10, weight: .bold)).foregroundStyle(.green)
            } else if working > 0 {
                PulsingBrain()
                Text("\(working)").font(.system(size: 10, weight: .bold)).foregroundStyle(DS.working)
            } else if poller.agents.contains(where: { $0.online }) {
                Image(systemName: "circle").font(.system(size: 10)).foregroundStyle(.white.opacity(0.85))
            } else {
                Image(systemName: "powersleep").font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 2)
        .help(Notifier.tooltipCache)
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
    /// True once the user has actually pressed a navigation key — the ring
    /// stays hidden until then (a preselected top row with a stuck ring
    /// read as a rendering bug)
    var hasUsedKeyboard = false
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

/// The settings page inside the panel (nav → gear). Formerly a standalone
/// window; consolidated into the shell in v0.3 so all configuration lives
/// behind the same navigation.
struct PreferencesPage: View {
    @ObservedObject var poller: SeatPoller
    @AppStorage("srcVirtualOffice") private var srcVirtualOffice = false
    @AppStorage("srcClaudeCode") private var srcClaudeCode = true
    @AppStorage("srcCodex") private var srcCodex = true
    @AppStorage("srcHermes") private var srcHermes = true
    @AppStorage("notifyDM") private var notifyDM = true
    @AppStorage("notifyStuck") private var notifyStuck = true
    @AppStorage("notifyContext") private var notifyContext = true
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
                Text("Local sources need no configuration — they are discovered automatically.")
                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                Toggle("Claude Code (local)", isOn: $srcClaudeCode).font(.system(size: 12))
                    .onChange(of: srcClaudeCode) { _, on in poller.useClaudeCode = on }
                Toggle("Codex (local)", isOn: $srcCodex).font(.system(size: 12))
                    .onChange(of: srcCodex) { _, on in poller.useCodex = on }
                Toggle("Hermes (local)", isOn: $srcHermes).font(.system(size: 12))
                    .onChange(of: srcHermes) { _, on in poller.useHermes = on }
                Toggle("Custom HTTP source", isOn: $srcVirtualOffice).font(.system(size: 12))
                    .onChange(of: srcVirtualOffice) { _, on in poller.useVirtualOffice = on }
                if srcVirtualOffice {
                    // The HTTP contract section only exists for this opt-in
                    // source — hidden otherwise (it is noise for everyone
                    // running the auto-discovered local sources)
                    Divider()
                    Text("Custom HTTP source").font(.system(size: 12, weight: .bold))
                    VStack(alignment: .leading, spacing: 6) {
                        Text("A service YOU run that reports agent status. The app polls your endpoint every 2 seconds and expects a tiny JSON contract (seat name, team, color, online/thinking, unread count).")
                            .font(.system(size: 10.5)).foregroundStyle(.secondary)
                        if let docURL = URL(string: "https://github.com/wezchow/agents-widget/blob/main/server/compact-endpoint.patch.md") {
                            Link("Contract & reference implementation →", destination: docURL)
                                .font(.system(size: 10.5)).underline()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Status endpoint (returns the compact JSON)").font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("http://your-service/api/state?compact=1", text: $endpointText)
                                .font(.system(size: 11, design: .monospaced))
                                .textFieldStyle(.roundedBorder)
                            Text("Row-click URL (the web page a row opens)").font(.system(size: 11)).foregroundStyle(.secondary)
                            TextField("http://your-service", text: $officeText)
                                .font(.system(size: 11, design: .monospaced))
                                .textFieldStyle(.roundedBorder)
                            Button("Save") { save() }.font(.system(size: 11))
                        }
                    }
                }
                Divider()
                Text("Notifications").font(.system(size: 12, weight: .bold))
                // Permission failure is VISIBLE, not silent: if macOS denied
                // (or never granted) notification access, every toggle here is
                // a no-op — say so and offer the way out instead of letting
                // the user flip toggles that do nothing.
                if Notifier.shared.authorizationStatus == .denied {
                    HStack(spacing: 8) {
                        Image(systemName: "bell.slash.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Notifications are disabled for this app")
                                .font(.system(size: 11, weight: .semibold))
                            Text("System Settings › Notifications › Agents Widget")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }.controlSize(.small)
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.orange.opacity(0.08)))
                }
                Toggle("New messages", isOn: $notifyDM).font(.system(size: 12))
                Toggle("Stuck alerts", isOn: $notifyStuck).font(.system(size: 12))
                Toggle("Context near limit", isOn: $notifyContext).font(.system(size: 12))
                Toggle("Work started", isOn: $notifyThinkingStart).font(.system(size: 12))
                Toggle("Work finished", isOn: $notifyThinkingEnd).font(.system(size: 12))
                Toggle("Presence changes", isOn: $notifyPresence).font(.system(size: 12))
                HStack {
                    Spacer()
                    Button("Send test notification") {
                        sendTestNotification()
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
        .frame(width: 460, height: 560)
    }

    /// The test button is a DIAGNOSTIC, not a fire-and-forget: it re-checks
    /// the real authorization state and tells the user what happened (sent /
    /// denied with a settings shortcut / unavailable build). A silent no-op
    /// button reads as broken (user report: "notifications not working").
    private func sendTestNotification() {
        guard SettingsStore.isBundled else {
            saveNote = "Notifications require the .app build"
            return
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            DispatchQueue.main.async {
                switch settings.authorizationStatus {
                case .denied:
                    saveNote = "Blocked by macOS — see the banner above"
                case .notDetermined:
                    // First run before any prompt was answered
                    saveNote = "Waiting for permission — check the system prompt"
                    Notifier.shared.post(title: "Test notification",
                        body: "If you can read this, notifications work",
                        click: nil)
                default:
                    saveNote = "Sent — did a banner appear?"
                    Notifier.shared.post(title: "Test notification",
                        body: "If you can read this, notifications work",
                        click: nil)
                }
            }
        }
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

// MARK: - Panel shell (v0.3 navigation)

/// Root of the popover: left icon rail + the active page. The active nav
/// item is marked by icon weight, a tinted well AND a leading light bar —
/// distinguishable beyond color alone (accessibility + Trunk Test).
struct PanelShell: View {
    @ObservedObject private var nav = NavState.shared
    let poller: SeatPoller

    var body: some View {
        HStack(spacing: 0) {
            NavRail(poller: poller)
            switch nav.page {
            case .roster: PopupView(poller: poller)
            case .cost:   CostPage()
            case .prefs:  PreferencesPage(poller: poller)
            }
        }
        .background(DS.panelGradient)
    }
}

struct NavRail: View {
    @ObservedObject private var nav = NavState.shared
    @ObservedObject private var cost = CostStore.shared
    let poller: SeatPoller

    var body: some View {
        VStack(spacing: 6) {
            railButton(.roster, icon: "users", help: "Roster")
            railButton(.cost, icon: "circle-dollar-sign", help: "Cost")
            railButton(.prefs, icon: "settings", help: "Preferences")
            Spacer(minLength: 12)
            // Refresh lives at the rail's foot — available from every page
            Button {
                poller.poll()
                CostStore.shared.refresh(force: true)
            } label: {
                IconView("refresh-cw", size: 15, tint: Color(white: 0.42))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help("Refresh (re-reads all sources)")
        }
        .padding(.top, 14)
        .padding(.bottom, 12)
        .frame(width: 50)
        .frame(maxHeight: .infinity)
        .background(Color.white.opacity(0.018))
        .overlay(alignment: .trailing) { Divider() }
    }

    /// Money is a fact, not an alarm: the cost icon carries a small amber dot
    /// only once today's spend crosses a noticeable amount (rates set).
    private var costAttention: Bool { CostRates.configured && cost.todayCost >= 10 }

    @ViewBuilder private func railButton(_ page: Page, icon: String, help: String) -> some View {
        Button {
            nav.page = page
        } label: {
            ZStack(alignment: .topTrailing) {
                IconView(icon, size: 16, tint: nav.page == page ? DS.working : Color(white: 0.48))
                    .frame(width: 40, height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .fill(nav.page == page ? DS.working.opacity(0.16) : .clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9)
                            .strokeBorder(nav.page == page ? DS.working.opacity(0.45) : .clear,
                                          lineWidth: 1)
                    )
                if page == .cost && costAttention {
                    Circle().fill(DS.needsYou)
                        .frame(width: 5, height: 5)
                        .shadow(color: DS.needsYou.opacity(0.7), radius: 2.5)
                        .offset(x: -6, y: 7)
                }
            }
        }
        .buttonStyle(.plain)
        // The first rail button becomes key view when the popover gains focus
        // and macOS draws its focus ring in the system accent color — that
        // was the mysterious "green box" on the roster icon. Nav is mouse-only.
        .focusEffectDisabled()
        .help(help)
    }
}

/// Loading skeleton for the cost page — placeholder bars with a soft
/// shimmer sweep. TimelineView-driven (stateless, poll-tick immune), low
/// frame budget (10fps is plenty for a shimmer).
struct ProgressPlaceholder: View {
    private let rows: [CGFloat] = [0.86, 0.64, 0.42, 0.30, 0.22, 0.14]

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1)) { context in
            let phase = (context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4)) / 1.4
            VStack(alignment: .leading, spacing: 0) {
                Text("BY AGENT")
                    .font(.system(size: 9, weight: .heavy)).tracking(1.3)
                    .foregroundStyle(Color(white: 0.42))
                    .padding(.top, 14).padding(.bottom, 8)
                ForEach(0..<rows.count, id: \.self) { i in
                    bar(width: rows[i], phase: phase, index: i)
                }
                Text("DAILY TREND")
                    .font(.system(size: 9, weight: .heavy)).tracking(1.3)
                    .foregroundStyle(Color(white: 0.42))
                    .padding(.top, 18).padding(.bottom, 8)
                // trend chart placeholder: a flat dim band
                Capsule().fill(Color.white.opacity(0.04))
                    .frame(height: 40)
                    .shimmer(phase: phase)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DS.panelPadding)
        }
    }

    private func bar(width: CGFloat, phase: Double, index: Int) -> some View {
        HStack(spacing: 10) {
            Capsule().fill(Color.white.opacity(0.05))
                .frame(width: 130, height: 8)
                .shimmer(phase: phase, delay: Double(index) * 0.06)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
    }
}

/// Shimmer highlight sweep across a shape — a moving diagonal band of
/// slightly lighter fill. Kept subtle (opacity 0.03-0.05 range).
private struct ShimmerModifier: ViewModifier {
    let phase: Double
    var delay: Double = 0

    func body(content: Content) -> some View {
        content
            .overlay(
                GeometryReader { g in
                    let p = (phase + delay).truncatingRemainder(dividingBy: 1.0)
                    let x = -g.size.width + p * g.size.width * 2.2
                    Rectangle()
                        .fill(Color.white.opacity(0.04))
                        .frame(width: g.size.width * 0.35)
                        .offset(x: x)
                        .blur(radius: 6)
                }
                .allowsHitTesting(false)
            )
            .clipped()
    }
}

extension View {
    func shimmer(phase: Double, delay: Double = 0) -> some View {
        modifier(ShimmerModifier(phase: phase, delay: delay))
    }
}

/// Cost page — the "where did the money go" answer for API-paying users.
/// Token counts come from local sources; dollars from user-set rates.
/// Rendered only while visible; aggregation is lazy and cached.
struct CostPage: View {
    @ObservedObject private var store = CostStore.shared
    @State private var inRateText: String = CostRates.input > 0 ? String(format: "%.2f", CostRates.input) : ""
    @State private var outRateText: String = CostRates.output > 0 ? String(format: "%.2f", CostRates.output) : ""
    @State private var saveNote = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if store.isLoading {
                // First aggregation of the window can take a second or two
                // (scanning hundreds of session files); a bare frozen panel
                // reads as a broken click. A quiet shimmer of placeholder
                // bars says "working" without stealing attention.
                ProgressPlaceholder()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if store.agents.isEmpty {
                            emptyState
                        } else {
                            Text("By agent").sectionHeader()
                            ForEach(store.agents.prefix(10)) { barRow($0) }
                            if store.agents.count > 10 {
                                Text("+ \(store.agents.count - 10) more")
                                    .font(.system(size: 10)).foregroundStyle(.tertiary)
                                    .padding(.leading, 144)
                            }
                            Text("Daily trend").sectionHeader()
                            TrendChart(days: store.days, configured: CostRates.configured)
                                .frame(height: 56)
                                .padding(.horizontal, 2)
                        }
                        Divider().padding(.top, 16)
                        ratesEditor
                    }
                    .padding(.horizontal, DS.panelPadding)
                    .padding(.vertical, 8)
                }
            }
        }
        .frame(width: 460, height: 560)
        .onAppear { store.refresh() }
        .onChange(of: store.period) { _, _ in store.refresh(force: true) }
    }

    // MARK: header

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("API Spend").font(.system(size: 13, weight: .bold))
                Spacer()
                Picker("", selection: $store.period) {
                    // .tag is REQUIRED: without it the segmented control
                    // never writes the selection back (classic SwiftUI trap —
                    // clicks moved the highlight but store.period never
                    // changed, so the data never re-aggregated)
                    ForEach(CostPeriod.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.segmented)
                .controlSize(.small)
                .frame(width: 190)
                .labelsHidden()
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if CostRates.configured {
                    // money() already formats with a leading $ — do not add a
                    // second one here (was rendering "$ $128")
                    Text(Self.money(store.totalCost))
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                    Text(store.period.rawValue.uppercased())
                        .font(.system(size: 9.5, weight: .medium))
                        .tracking(0.6)
                        .foregroundStyle(Color(white: 0.42))
                } else {
                    Text(Self.tokens(store.totalTokens.input) + " in · "
                         + Self.tokens(store.totalTokens.output) + " out")
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
            }
            Text("tokens × your rates · local only")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(Color(white: 0.46))
        }
        .padding(.horizontal, DS.panelPadding)
        .padding(.vertical, 14)
    }

    // MARK: bars

    private var maxValue: Double {
        if CostRates.configured { return store.agents.map(\.cost).max() ?? 1 }
        return store.agents.map { Double($0.inputTokens + $0.outputTokens) }.max() ?? 1
    }

    private func barRow(_ a: AgentCost) -> some View {
        let value = CostRates.configured
            ? a.cost : Double(a.inputTokens + a.outputTokens)
        return HStack(spacing: 10) {
            Text(a.name)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color(white: 0.85))
                .lineLimit(1).truncationMode(.middle)
                .frame(width: 130, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.05))
                    Capsule().fill(DS.working.opacity(0.7))
                        .frame(width: max(4, g.size.width * CGFloat(value / max(maxValue, 1))))
                }
            }
            .frame(height: 7)
            Text(CostRates.configured
                 ? Self.money(a.cost)
                 : Self.tokens(a.inputTokens + a.outputTokens))
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Color(white: 0.66))
                .frame(width: 58, alignment: .trailing)
        }
        .padding(.vertical, 3)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No token usage in this period.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
            Text("Hermes and Claude Code sessions started inside the window appear here.")
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
        }
        .padding(.top, 16)
    }

    // MARK: rates

    private var ratesEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Rates ($ per 1M tokens)").sectionHeader()
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("input").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                    TextField("e.g. 3.00", text: $inRateText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.system(size: 11, design: .monospaced))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("output").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                    TextField("e.g. 15.00", text: $outRateText)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .font(.system(size: 11, design: .monospaced))
                }
                Button("Save") { saveRates() }
                    .controlSize(.small)
            }
            if !saveNote.isEmpty {
                Text(saveNote)
                    .font(.system(size: 10))
                    .foregroundStyle(saveNote.hasPrefix("Saved") || saveNote.hasPrefix("Cleared")
                                     ? DS.done : .orange)
            }
        }
        .padding(.top, 12)
    }

    private func saveRates() {
        let i = Double(inRateText.trimmingCharacters(in: .whitespaces)) ?? 0
        let o = Double(outRateText.trimmingCharacters(in: .whitespaces)) ?? 0
        guard i >= 0, o >= 0 else {
            saveNote = "Rates must be positive numbers"
            return
        }
        CostRates.input = i
        CostRates.output = o
        // Re-publish so every derived cost recomputes with the new rates
        CostStore.shared.refresh(force: true)
        saveNote = i == 0 && o == 0 ? "Cleared — showing token counts" : "Saved"
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { saveNote = "" }
    }

    // MARK: formatters

    static func money(_ v: Double) -> String {
        v >= 100 ? String(format: "$%.0f", v) : String(format: "$%.2f", v)
    }
    static func tokens(_ v: Int) -> String {
        if v >= 1_000_000 { return String(format: "%.1fM", Double(v) / 1e6) }
        if v >= 1_000 { return String(format: "%.0fK", Double(v) / 1e3) }
        return "\(v)"
    }
}

/// Section label shared by the cost page
extension Text {
    func sectionHeader() -> some View {
        self.font(.system(size: 9, weight: .heavy))
            .tracking(1.3)
            .foregroundStyle(Color(white: 0.42))
            .textCase(.uppercase)
            .padding(.top, 12)
            .padding(.bottom, 6)
    }
}

/// Daily-trend sparkline (violet line + soft gradient fill, newest point lit)
struct TrendChart: View {
    let days: [DayCost]
    let configured: Bool

    var body: some View {
        GeometryReader { g in
            let vals = days.map { configured ? $0.cost : Double($0.inputTokens + $0.outputTokens) }
            let maxV = max(vals.max() ?? 1, 1)
            let w = g.size.width, h = g.size.height
            let step = days.count > 1 ? w / CGFloat(days.count - 1) : 0
            let points = vals.enumerated().map { i, v in
                CGPoint(x: CGFloat(i) * step, y: h - 4 - (h - 10) * CGFloat(v / maxV))
            }
            ZStack(alignment: .leading) {
                if points.count > 1 {
                    Path { p in
                        p.move(to: CGPoint(x: points[0].x, y: h))
                        for pt in points { p.addLine(to: pt) }
                        p.addLine(to: CGPoint(x: points[points.count - 1].x, y: h))
                        p.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [DS.working.opacity(0.3), .clear],
                                         startPoint: .top, endPoint: .bottom))
                    Path { p in
                        p.move(to: points[0])
                        for pt in points.dropFirst() { p.addLine(to: pt) }
                    }
                    .stroke(DS.working, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                    Circle().fill(DS.working).frame(width: 4.5, height: 4.5)
                        .position(points[points.count - 1])
                } else if let only = points.first {
                    Circle().fill(DS.working).frame(width: 4.5, height: 4.5).position(only)
                }
            }
        }
    }
}

/// Panel content host for the popover
struct PopupRoot: View {
    @ObservedObject var poller = StatusBarState.shared
    var body: some View {
        PanelShell(poller: LivePollerHolder.poller)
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
        // Row insertions/removals animate (slide from/to the leading edge).
        // The animation context is created ONLY when the row structure
        // actually changed (rows added/removed or moved between attention
        // groups) — an unconditional withAnimation on every 2s poll kept
        // Core Animation transactions hot and cost measurable CPU even
        // when nothing was animating. Identity-persisting rows update in
        // place; detail-text changes never replay the slide.
        let newKeys = Set(all.map { "\($0.id)|\($0.groupRank)" })
        let oldKeys = Set(agents.map { "\($0.id)|\($0.groupRank)" })
        if newKeys != oldKeys {
            withAnimation(.easeInOut(duration: 0.25)) {
                agents = all
                sourceErrors = errors
                connected = !errors.isEmpty || !all.isEmpty
                lastError = errors.values.first
            }
        } else {
            agents = all
            sourceErrors = errors
            connected = !errors.isEmpty || !all.isEmpty
            lastError = errors.values.first
        }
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
                if s.mayBeStuck && !p.mayBeStuck { events.append(TransitionEvent(kind: .stuckStart, agent: s)) }
                // Context crossing 90% of the window: compaction is imminent —
                // the user should know BEFORE the agent's memory gets squashed.
                // Edge-triggered (crossing, not level) so it fires once.
                if s.contextWindowTokens > 0 {
                    let ratio = Double(s.contextTokens) / Double(s.contextWindowTokens)
                    let prevRatio = p.contextWindowTokens > 0
                        ? Double(p.contextTokens) / Double(p.contextWindowTokens) : 0
                    if ratio >= 0.9 && prevRatio < 0.9 {
                        events.append(TransitionEvent(kind: .contextHigh(percent: Int(ratio * 100)), agent: s))
                    }
                }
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

extension AgentSnapshot {
    /// Attention-group rank (0 = Pinned … 5 = Offline) — the single input the
    /// roster's grouping derives from. The poller diffs this to decide when
    /// a structural change (and thus a row transition animation) happened.
    var groupRank: Int {
        if PinnedAgents.contains(id) { return 0 }
        if needsYou { return 1 }
        if unreadDM > 0 { return 2 }
        if thinking { return 3 }
        if online { return 4 }
        return 5
    }
}

// MARK: - Views

/// Perform the row's click action: URL → browser; a live TUI → focus its
/// existing terminal tab; otherwise command → new Terminal window.
/// Every path falling through leaves a breadcrumb in the log — a click
/// that does nothing should never be silent (the TCC revocation bug
/// looked like "the click broke" for hours).
func performAgentAction(_ agent: AgentSnapshot) {
    if let url = agent.actionURL {
        NSWorkspace.shared.open(url)
        return
    }
    if let tty = agent.focusTTY {
        if focusTerminalTab(tty: tty) { return }
        print("[action] focus failed for \(agent.name) tty=\(tty) — falling back to resume")
    }
    if let cmd = agent.actionCommand {
        runInTerminal(cmd)
        return
    }
    print("[action] \(agent.name): no action available (no tty, no url, no command)")
}

struct AgentRow: View {
    let agent: AgentSnapshot
    var selected: Bool = false
    var onSettingsChanged: () -> Void = {}
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 0) {
            // Status edge bar — inset so the rounded corner never clips it
            RoundedRectangle(cornerRadius: 1.25)
                .fill(rowStatusColor)
                .frame(width: DS.edgeBarWidth)
                .padding(.vertical, 5)
                .padding(.leading, 3)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if PinnedAgents.contains(agent.id) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 7))
                                .foregroundStyle(.tertiary)
                        }
                        Text(agent.name)
                            .font(.system(size: DS.bodySize, weight: agent.needsYou ? .bold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    Text(agent.detail)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color(white: 0.52))
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                contextMeter
                statusBadge
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .frame(minHeight: DS.rowMinHeight)
        .background(
            // Flat style (per the HTML mock): plain translucent fill, no gloss
            RoundedRectangle(cornerRadius: DS.rowRadius)
                .fill(hovered ? Color.white.opacity(0.055)
                     : selected ? Color.white.opacity(0.045)
                     : Color.white.opacity(0.02))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DS.rowRadius)
                .strokeBorder(selected ? DS.working.opacity(0.6)
                              : hovered ? Color.white.opacity(0.11) : Color.clear,
                              lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { h in
            hovered = h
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
                PinnedAgents.toggle(agent.id)
                onSettingsChanged()
            } label: {
                Label(PinnedAgents.contains(agent.id) ? "Unpin" : "Pin to Top",
                      systemImage: PinnedAgents.contains(agent.id) ? "pin.slash" : "pin")
            }
            Button {
                HiddenAgents.toggle(agent.id)
                onSettingsChanged()
            } label: {
                Label("Hide This Agent", systemImage: "eye.slash")
            }
        }
    }

    private var rowStatusColor: Color {
        if agent.needsYou { return DS.needsYou }
        if agent.mayBeStuck { return DS.stuck }
        if agent.unreadDM > 0 { return DS.done }
        if agent.thinking { return DS.working }
        if agent.online { return DS.idle.opacity(0.4) }
        return DS.offline.opacity(0.3)
    }

    /// Context water level: thin bar + percentage, amber from 70%, red from
    /// 90% (Claude Code convention). Hidden when the window is unknown.
    @ViewBuilder private var contextMeter: some View {
        if agent.contextWindowTokens > 0, agent.contextTokens > 0 {
            let ratio = Double(agent.contextTokens) / Double(agent.contextWindowTokens)
            if ratio >= 0.5 {   // below 50% it is noise
                let levelColor: Color = ratio >= 0.9 ? .red : (ratio >= 0.7 ? DS.needsYou : Color(white: 0.42))
                VStack(spacing: 1.5) {
                    Text("\(Int(ratio * 100))%")
                        .font(.system(size: 8, weight: .semibold, design: .monospaced))
                        .foregroundStyle(levelColor)
                        .help("context \(agent.contextTokens) / \(agent.contextWindowTokens) tokens")
                    Capsule()
                        .fill(Color.white.opacity(0.06))
                        .frame(width: 34, height: 3)
                        .overlay(alignment: .leading) {
                            Capsule().fill(levelColor)
                                .frame(width: max(2, 34 * min(ratio, 1.0)), height: 3)
                        }
                }
                .padding(.trailing, 4)
            }
        }
    }

    /// Right-side status: Raycast-style glowing dot + micro label
    @ViewBuilder private var statusBadge: some View {
        HStack(spacing: 4) {
            if agent.needsYou {
                GlowDot(color: DS.needsYou, pulsing: true)
                Text("waiting").font(.system(size: DS.captionSize, weight: .semibold)).foregroundStyle(DS.needsYou)
            } else if agent.mayBeStuck {
                GlowDot(color: DS.stuck, pulsing: true)
                Text("may be stuck").font(.system(size: DS.captionSize, weight: .semibold)).foregroundStyle(DS.stuck)
            } else if agent.unreadDM > 0 {
                GlowDot(color: DS.done)
                Text("\(agent.unreadDM)").font(.system(size: DS.captionSize, weight: .semibold)).foregroundStyle(DS.done)
            } else if agent.thinking {
                GlowDot(color: DS.working, pulsing: true)
                Text("working").font(.system(size: DS.captionSize, weight: .medium)).foregroundStyle(DS.working)
            }
        }
    }
}

/// Pinned-agent roster persisted in UserDefaults (right-click → Pin).
/// Pinned agents always sort to the top of the panel regardless of state.
enum PinnedAgents {
    static func contains(_ id: String) -> Bool {
        Set(UserDefaults.standard.string(forKey: "pinnedAgents")?.split(separator: "\u{1f}").map(String.init) ?? []).contains(id)
    }
    static func toggle(_ id: String) {
        var s = Set(UserDefaults.standard.string(forKey: "pinnedAgents")?.split(separator: "\u{1f}").map(String.init) ?? [])
        if s.contains(id) { s.remove(id) } else { s.insert(id) }
        UserDefaults.standard.set(s.joined(separator: "\u{1f}"), forKey: "pinnedAgents")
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

/// Raycast-style status dot with a soft glow halo and optional pulse.
/// Stateless TimelineView — immune to row rebuilds.
struct GlowDot: View {
    let color: Color
    var pulsing: Bool = false
    var size: CGFloat = 6

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.06, paused: !pulsing)) { context in
            let phase = pulsing
                ? (sin(context.date.timeIntervalSinceReferenceDate * 3.7) + 1) / 2
                : 1.0
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .shadow(color: color.opacity(0.65 * phase), radius: 4.5)
                .opacity(0.45 + 0.55 * phase)
        }
        .frame(width: size + 8, height: size + 8)  // room for the halo
    }
}

/// Menu-bar working icon with a gentle sine pulse — stateless TimelineView,
/// immune to view rebuilds. Uses the Lucide "waypoints" (same ISC-licensed
/// set as the nav rail) — a node network, the "several agents working in
/// parallel" metaphor; uncommon and legible at menu-bar size.
struct PulsingBrain: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.08)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            IconView("waypoints", size: 15, tint: DS.working)
                .opacity(0.65 + 0.35 * CGFloat((sin(t * 2.2) + 1) / 2))
        }
    }
}

/// Animated ellipsis driven by TimelineView — stateless, so row rebuilds
/// (every poll tick) cannot restart or desync the animation. The old
/// .animation(value:) form re-animated from scratch on each rebuild,
/// making the dots visibly jump around.
struct ThinkingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.05)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(DS.working).frame(width: 3.5, height: 3.5)
                        .offset(y: CGFloat(sin(t * 4.5 + Double(i) * 0.9)) * 1.8)
                }
            }
        }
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
            // blue — working (pulsing bot icon + count)
            HStack(spacing: 1) {
                IconView("waypoints", size: 16, tint: .blue)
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
    @AppStorage("notifyPresence") private var notifyPresence = false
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
        // Collapse/expand animates the rows in/out with the same slide
        withAnimation(.easeInOut(duration: 0.25)) {
            collapsedTeamsRaw = s.joined(separator: "\u{1f}")
        }
    }

    init(poller: SeatPoller) {
        self.poller = poller
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header: attention dashboard (numbers with semantic colors)
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                headerStat(count: poller.agents.filter { $0.needsYou }.count,
                           label: "Need You", color: DS.needsYou, glow: true)
                headerStat(count: poller.agents.filter { !$0.needsYou && $0.unreadDM > 0 }.count,
                           label: "Done", color: DS.done)
                headerStat(count: poller.agents.filter { $0.thinking }.count,
                           label: "Working", color: DS.working)
                Spacer()
                if !poller.connected {
                    Label(poller.lastError ?? "offline", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10)).foregroundStyle(.red)
                        .lineLimit(1).truncationMode(.middle)
                }
                Text("Active Only").font(.system(size: 10)).foregroundStyle(.tertiary)
                Toggle("", isOn: $activeOnly)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(DS.working)
                    .labelsHidden()
                    // Filtering (active-only) animates row removals with the
                    // same slide-out as data-driven removals
                    .animation(.easeInOut(duration: 0.25), value: activeOnly)
                // Refresh moved to the nav rail's foot (v0.3): one place,
                // available from every page
            }
            .padding(.horizontal, DS.panelPadding).padding(.vertical, 12)

            Divider()

            // Agent list grouped by team (click a row to trigger its action)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: DS.rowSpacing + 1) {
                        ForEach(groupedTeams, id: \.0) { team, teamAgents in
                            groupHeader(team: team, teamAgents: teamAgents)
                            if !collapsedTeams.contains(team) {
                                ForEach(sortedAgents(visibleAgents(teamAgents))) { agent in
                                    AgentRow(agent: agent, selected: selection.hasUsedKeyboard && selection.selectedId == agent.id) {
                                        poller.poll()
                                        // Hidden rows change the visible list without changing the
                                        // snapshot — keep the keyboard roster in sync here too
                                        PanelSelection.shared.update(rows: flatRows)
                                    }
                                    // Rows slide in from the RIGHT (trailing
                                    // edge, moving left into place) and exit
                                    // to the RIGHT — per user direction.
                                    // (The first version used .leading, the
                                    // mirror of what was asked.)
                                    .transition(.move(edge: .trailing).combined(with: .opacity))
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
            .padding(.trailing, 10)
            .frame(maxHeight: .infinity)

            Divider()

            HStack {
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/wezchow/agents-widget/releases")!)
                } label: {
                    Text("v\(Self.appVersion)")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color(white: 0.38))
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.horizontal, DS.panelPadding)
            .padding(.vertical, 6)
        }
        // Unified panel size (v0.3): every page shares one fixed frame so the
        // popover never jumps when switching pages (user direction).
        .frame(width: 460, height: 560)
        .onAppear {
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
        .buttonStyle(.borderless)
    }


    var summaryText: String {
        let online = poller.agents.filter(\.online).count
        let thinking = poller.agents.filter(\.thinking).count
        let unread = poller.agents.reduce(0) { $0 + $1.unreadDM }
        return "online \(online) · working \(thinking) · unread \(unread)"
    }

    /// In-group ordering: needs-you > stuck > done > working > idle > offline
    private func sortedAgents(_ all: [AgentSnapshot]) -> [AgentSnapshot] {
        all.sorted { a, b in
            func rank(_ x: AgentSnapshot) -> Int {
                if x.needsYou { return 0 }
                if x.mayBeStuck { return 1 }
                if x.unreadDM > 0 { return 2 }
                if x.thinking { return 3 }
                if x.online { return 4 }
                return 5
            }
            let (ra, rb) = (rank(a), rank(b))
            return ra == rb ? a.name < b.name : ra < rb
        }
    }

    /// activeOnly mode: show only agents that need you, have something to read,
    /// or are working. Hidden agents (right-click → Hide) never show.
    private func visibleAgents(_ all: [AgentSnapshot]) -> [AgentSnapshot] {
        all.filter { !HiddenAgents.contains($0.id) }
           .filter { !activeOnly || $0.thinking || $0.unreadDM > 0 || $0.needsYou
                      || $0.mayBeStuck
                      || PinnedAgents.contains($0.id) }
    }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// Linear-style stat: bare tabular number + micro label, optional glow
    @ViewBuilder private func headerStat(count: Int, label: String, color: Color, glow: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text("\(count)")
                .font(.system(size: 19, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(color)
                .shadow(color: glow ? color.opacity(0.55) : .clear, radius: 6)
            Text(label)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Color(white: 0.42))
                .textCase(.uppercase)
                .tracking(0.6)
        }
    }

    /// Group header: chevron + title + count capsule (color = group semantics)
    @ViewBuilder private func groupHeader(team: String, teamAgents: [AgentSnapshot]) -> some View {
        let accent = DS.groupColors[team] ?? .secondary
        let visible = visibleAgents(teamAgents)
        HStack(spacing: 7) {
            Image(systemName: collapsedTeams.contains(team) ? "chevron.right" : "chevron.down")
                .font(.system(size: 7, weight: .bold)).foregroundStyle(.tertiary)
            Text(team.uppercased())
                .font(.system(size: DS.microSize, weight: .heavy))
                .foregroundStyle(accent).tracking(1.4)
            Text("\(visible.count)")
                .font(.system(size: DS.microSize, weight: .bold, design: .rounded))
                .foregroundStyle(accent)
                .padding(.horizontal, 6).padding(.vertical, 1.5)
                .background(Capsule().fill(Color.white.opacity(0.05)))
        }
        .padding(.horizontal, DS.panelPadding).padding(.top, 14)
        .contentShape(Rectangle())
        .onTapGesture { toggleCollapse(team) }
    }

    /// Attention-first grouping (redesign): the panel answers "what needs
    /// me?" before "what is running?" — groups ordered by urgency, not by
    /// source. Source remains visible in each row's color dot.
    var groupedTeams: [(String, [AgentSnapshot])] {
        let groups: [(String, (AgentSnapshot) -> Bool)] = [
            ("Pinned", { PinnedAgents.contains($0.id) }),
            ("Needs You", { !PinnedAgents.contains($0.id) && $0.needsYou }),
            ("Done", { !PinnedAgents.contains($0.id) && !$0.needsYou && $0.unreadDM > 0 }),
            ("Working", { !PinnedAgents.contains($0.id) && !$0.needsYou && $0.unreadDM == 0 && $0.thinking }),
            ("Online", { !PinnedAgents.contains($0.id) && !$0.needsYou && $0.unreadDM == 0 && !$0.thinking && $0.online }),
            ("Offline", { !PinnedAgents.contains($0.id) && !$0.online }),
        ]
        return groups.compactMap { name, pred in
            let members = sortedAgents(visibleAgents(poller.agents.filter(pred)))
            return members.isEmpty ? nil : (name, members)
        }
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
                    // amber — always notify solo, regardless of thinking toggles.
                    // Body carries the "why": the agent's detail line (hermes
                    // surfaces the live activity description) answers "what
                    // does it want from me" without opening the panel (the
                    // #2 pain in the competitive research: needs-input with
                    // no context).
                    let ctx = String(e.agent.detail.prefix(60))
                    let what = ctx.isEmpty
                        ? "needs you — waiting on a human"
                        : "needs you · \(ctx)"
                    agg.add(.init(who: e.agent.name, what: what, weight: 0, click: click))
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
                case .stuckStart:
                    // Default ON: rare, high-value — the top unmet pain in the
                    // competitive research is "is it stuck?" anxiety
                    if d.object(forKey: "notifyStuck") as? Bool ?? true {
                        agg.add(.init(who: e.agent.name,
                                      what: "may be stuck — no output for 5 minutes",
                                      weight: 1, click: click))
                    }
                case .contextHigh(let percent):
                    // Default ON: compaction squashes the agent's memory —
                    // knowing beforehand is the only way to checkpoint
                    // (export notes, split the session)
                    if d.object(forKey: "notifyContext") as? Bool ?? true {
                        agg.add(.init(who: e.agent.name,
                                      what: "context at \(percent)% — compaction imminent",
                                      weight: 1, click: click))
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

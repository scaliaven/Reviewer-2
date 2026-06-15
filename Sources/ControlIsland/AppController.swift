import AppKit
import Combine
import ControlCore

/// How a round-trip permission hook is answered.
///   ask     — the island IS the decider: the request blocks, the card pops
///             open, you tap Allow/Deny; times out to defer (fail-open).
///   monitor — monitor only; never gates (Claude keeps its own dialog).
///   allow / deny — static auto-answer (testing only, env-set).
enum DecisionPolicy: String {
    case ask, monitor, allow, deny
}

/// How the menu-bar status icon renders, so the antenna stays legible on any
/// menu bar (light, dark, translucent over a busy wallpaper). The default
/// `auto` uses a template image that follows the system appearance; the other
/// modes let the user force contrast when `auto` blends in. Persisted across
/// launches.
enum MenuBarIconStyle: String, CaseIterable {
    case auto      // template glyph — follows the system menu-bar appearance
    case light     // force a light (white) glyph — for dark menu bars
    case dark      // force a dark (black) glyph — for light menu bars
    case badge     // glyph on a filled, high-contrast rounded background

    var menuTitle: String {
        switch self {
        case .auto:  return "Auto (match menu bar)"
        case .light: return "Light glyph"
        case .dark:  return "Dark glyph"
        case .badge: return "Filled badge"
        }
    }
}

/// Thread-safe holder for the current policy so the menu bar can flip it live
/// while listener threads read it per request.
final class PolicyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DecisionPolicy
    init(_ initial: DecisionPolicy) { value = initial }
    var current: DecisionPolicy { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ policy: DecisionPolicy) { lock.lock(); value = policy; lock.unlock() }
}

/// Lock-guarded session monitor, mutated from listener threads and read on the
/// main thread (mirrors `ControlMac`'s `State`). The reducer stays the single
/// authority; this just serialises access to it.
final class MonitorState: @unchecked Sendable {
    private var monitor = MacSessionMonitor()
    private let lock = NSLock()

    /// Called under the lock for each surfaced hook event, in the exact order
    /// the reducer applied it. The LAN bridge uses this to replicate events to
    /// the paired iPhone in source-of-truth order — enqueueing here (not from a
    /// racing per-event `Task`) is what keeps `seq` causal so the companion's
    /// reducer reaches the same state (e.g. `session_started` is always sealed
    /// before the `approval_requested` that depends on it). Set once before the
    /// listener starts; the closure must be cheap and must not re-enter this
    /// type (it only does a thread-safe enqueue).
    var onEvent: ((ControlEvent, Date) -> Void)?

    /// Ingests a hook delivery and returns both the new ledger (for the UI
    /// projection) and the `ControlEvent` it mapped to. `event` is `nil` for
    /// hooks the mapper doesn't surface.
    func ingest(_ request: HookRequest, requestID: String, at ts: Date) -> (ledger: SessionLedger, event: ControlEvent?) {
        lock.lock(); defer { lock.unlock() }
        let event = monitor.ingest(request, requestID: requestID, at: ts)
        if let event { onEvent?(event, ts) }   // replicate in application order
        return (monitor.ledger, event)
    }

    /// Applies a `ControlEvent` (a companion decision, or the Mac user's own
    /// island tap re-expressed as an `approval_resolved`) to the source of
    /// truth and returns the new ledger. Same single reducer surface as
    /// `ingest` (invariant #3).
    func apply(_ event: ControlEvent, at ts: Date) -> SessionLedger {
        lock.lock(); defer { lock.unlock() }
        monitor.apply(event, at: ts)
        return monitor.ledger
    }

    /// The session currently parked on `approvalID`, if any. Used to address an
    /// `approval_resolved` event when the Mac user answers locally (the broker
    /// only knows the approval id, not which session it belongs to).
    func sessionID(forApprovalID approvalID: String) -> SessionIdentity? {
        lock.lock(); defer { lock.unlock() }
        return monitor.ledger.records.first { $0.value.pendingApprovalID == approvalID }?.key
    }

    /// Reconstructs the current ledger as a replayable `ControlEvent` burst so a
    /// freshly-attached companion sees existing sessions. Each session yields a
    /// `session_started` (re-establishing the row) followed by its pending
    /// approval/choice or a `session_completed` — the same events that would
    /// have flowed live, so the companion's reducer lands in the same state.
    func snapshotEvents(at now: Date) -> [(event: ControlEvent, at: Date)] {
        lock.lock(); defer { lock.unlock() }
        var out: [(event: ControlEvent, at: Date)] = []
        for record in monitor.ledger.orderedRecords {
            out.append((.sessionStarted(SessionStartedPayload(
                sessionID: record.id, agent: record.id.agent,
                title: record.title, summary: record.summary,
                initialStage: .running)), now))
            if let prompt = record.pendingApproval, let approvalID = record.pendingApprovalID {
                out.append((.approvalRequested(ApprovalRequestPayload(
                    sessionID: record.id, approvalID: approvalID, prompt: prompt)), now))
            }
            if let choice = record.pendingChoice, let choiceID = record.pendingChoiceID {
                out.append((.choiceRequested(ChoiceRequestPayload(
                    sessionID: record.id, choiceID: choiceID, prompt: choice)), now))
            }
            if record.stage == .completed {
                out.append((.sessionCompleted(SessionCompletedPayload(
                    sessionID: record.id, summary: record.summary, kind: .session)), now))
            }
        }
        return out
    }

    /// Reflective-grace reaper (Issue 2). Under the lock, evicts every
    /// `completed` session last touched before `now - grace`, and returns the
    /// resulting ledger — or `nil` if nothing was reaped (so the caller can
    /// skip a redundant re-projection). Eviction still flows through the single
    /// reducer surface (`SessionLedger.evict`, invariant #3); the clock read
    /// (`now`) happens here in the app layer, never inside the pure reducer
    /// (§5.5). A session that resumed has left `completed` and is excluded.
    func reapCompleted(olderThan grace: TimeInterval, now: Date) -> SessionLedger? {
        lock.lock(); defer { lock.unlock() }
        let stale = monitor.ledger.staleCompletedIDs(before: now.addingTimeInterval(-grace))
        guard !stale.isEmpty else { return nil }
        for id in stale { monitor.evict(id) }
        return monitor.ledger
    }
}

/// Parks a blocking permission hook until the user taps Allow/Deny in the
/// island, or a timeout elapses (→ fail-open / defer, invariant #1). One waiter
/// per approval id; thread-safe.
final class DecisionBroker: @unchecked Sendable {
    private final class Box { var directive: MacSessionMonitor.Directive = .deferToAgent }
    private let lock = NSLock()
    private var waiters: [String: (sem: DispatchSemaphore, box: Box)] = [:]

    func awaitDecision(id: String, timeout: TimeInterval) -> MacSessionMonitor.Directive {
        let sem = DispatchSemaphore(value: 0)
        let box = Box()
        lock.lock(); waiters[id] = (sem, box); lock.unlock()
        let outcome = sem.wait(timeout: .now() + timeout)
        lock.lock(); waiters[id] = nil; let directive = box.directive; lock.unlock()
        return outcome == .timedOut ? .deferToAgent : directive
    }

    func resolve(id: String, _ directive: MacSessionMonitor.Directive) {
        lock.lock()
        if let waiter = waiters[id] {
            waiter.box.directive = directive
            waiter.sem.signal()
        }
        lock.unlock()
    }
}

/// Thread-safe holder for the LAN host bridge. The background hook-listener
/// thread reads it to replicate each session event to the paired iPhone, while
/// the main thread (launch / pairing completion) creates or replaces it. The
/// bridge is an `actor`, so handing the reference across threads is safe; the
/// lock only guards the optional slot.
final class LANBridgeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bridge: HostLANBridge?
    var current: HostLANBridge? { lock.lock(); defer { lock.unlock() }; return bridge }
    func set(_ bridge: HostLANBridge?) { lock.lock(); self.bridge = bridge; lock.unlock() }
}

/// Wires the notch UI + menu bar to the live hook socket. Binds the same Unix
/// socket the CLI monitor uses, runs the accept loop off the main thread, and
/// projects each ledger update onto the island.
final class AppController: NSObject {
    private static let policyDefaultsKey = "decisionPolicy"
    private static let islandVisibleKey = "islandVisible"
    private static let iconStyleKey = "menuBarIconStyle"

    /// How long the LAN pairing server lingers after a successful handshake so
    /// the companion's final `/pair/confirm` poll can collect its token before
    /// the listener is retired (the code is already consumed, so it's inert).
    private static let pairingServerGraceNanos: UInt64 = 15_000_000_000

    let model = IslandModel()
    private let monitorState = MonitorState()
    private let broker = DecisionBroker()
    private let listener = HookSocketListener(socketPath: MacSocketPath.resolve())
    /// The LAN host bridge (Bonjour) that replicates sessions to the paired
    /// iPhone and carries its decisions back. Created once paired.
    private let lanBridgeBox = LANBridgeBox()
    private var notch: NotchController?

    private let policyBox: PolicyBox
    private let timeout: TimeInterval
    private let reapGrace: TimeInterval
    private var reapTimer: DispatchSourceTimer?
    private var islandVisible = true
    private var iconStyle: MenuBarIconStyle = .auto
    private var isPaired = false

    /// The menu-bar glyph, built once (the SF Symbol lookup is not free) and
    /// reused — only its tint/background changes per style/attention.
    private lazy var statusGlyph: NSImage? = {
        let image = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right",
                            accessibilityDescription: "Reviewer 2")
        image?.isTemplate = true
        return image
    }()
    /// (iconStyle, attention) last rendered, so repeated publishes that change
    /// neither skip the icon update entirely.
    private var appliedIconKey: String?

    private var statusItem: NSStatusItem?
    private var askItem: NSMenuItem?
    private var monitorItem: NSMenuItem?
    private var pairingItem: NSMenuItem?
    private var islandItem: NSMenuItem?
    private var iconStyleItems: [NSMenuItem] = []
    private var attentionObserver: AnyCancellable?
    private var fingerprintContinuation: CheckedContinuation<Bool, Never>?
    /// Retains the post-pairing grace task that retires the LAN pairing server,
    /// so teardown can cancel it rather than leaving it detached.
    private var pairingGraceTask: Task<Void, Never>?
    private var settingsState: SettingsState?
    private var settingsWindow: SettingsWindowController?

    override init() {
        let env = ProcessInfo.processInfo.environment
        let initial: DecisionPolicy
        if let raw = env["CONTROL_TOWER_MAC_DECISION"]?.lowercased(),
           let p = DecisionPolicy(rawValue: raw == "defer" ? "monitor" : raw) {
            initial = p                                   // env wins for this launch
        } else if let saved = UserDefaults.standard.string(forKey: Self.policyDefaultsKey),
                  let p = DecisionPolicy(rawValue: saved) {
            initial = p                                   // remembered choice
        } else {
            initial = .ask                                // default
        }
        policyBox = PolicyBox(initial)

        if let raw = env["CONTROL_TOWER_APPROVAL_TIMEOUT"], let value = TimeInterval(raw), value > 0 {
            timeout = value
        } else {
            timeout = 60
        }
        // Seconds a finished session lingers (the "reflective" window) before
        // the reaper cleans it up so done rows don't stack (Issue 2).
        if let raw = env["CONTROL_TOWER_REAP_GRACE"], let value = TimeInterval(raw), value > 0 {
            reapGrace = value
        } else {
            reapGrace = 20
        }
        if let saved = UserDefaults.standard.object(forKey: Self.islandVisibleKey) as? Bool {
            islandVisible = saved                         // remembered on/off choice
        }
        if let raw = UserDefaults.standard.string(forKey: Self.iconStyleKey),
           let style = MenuBarIconStyle(rawValue: raw) {
            iconStyle = style                             // remembered icon appearance
        }
        super.init()
    }

    func start() {
        NSApp.setActivationPolicy(.accessory)

        // Print onboarding banner to stderr so it shows in the terminal
        // where the user launched the app.
        let banner = """
        Reviewer 2 — Notch Island
          Look for the antenna icon in the menu bar (top-right of screen).
          Click it -> "Generate Pairing Code..." to pair with your iPhone.
          Session notifications appear under the notch at the top-center
          of your screen.

        """
        FileHandle.standardError.write(Data(banner.utf8))

        // Check if already paired (cached so menu refreshes don't re-hit the Keychain).
        let persisted = MacPersistedPairing.load()
        isPaired = persisted != nil
        if let persisted {
            model.pairingPhase = .completed
            startLANHost(persisted)            // serve the paired iPhone over Bonjour LAN
        }

        notch = NotchController(
            model: model,
            onDecision: { [weak self] approvalID, decision in
                self?.resolveLocally(approvalID: approvalID, decision: decision)
            },
            onSettings: { [weak self] in self?.openSettings(nil) },
            onTurnOff: { [weak self] in self?.setIslandVisible(false) })

        // The Settings window's live-bound state. Edits route back through
        // these callbacks so the menu and the window share one apply path.
        let nudgeCfg = NudgeConfig.load()
        let settings = SettingsState(
            policy: policyBox.current, iconStyle: iconStyle, islandVisible: islandVisible,
            nudgeEnabled: nudgeCfg.enabled,
            nudgeTopic: nudgeCfg.ntfyTopic ?? "",
            nudgeAlias: nudgeCfg.sessionAlias ?? "")
        settings.onPolicy = { [weak self] in self?.setPolicy($0) }
        settings.onIconStyle = { [weak self] in self?.setIconStyle($0) }
        settings.onIslandVisible = { [weak self] in self?.setIslandVisible($0) }
        settings.onGeneratePairing = { [weak self] in self?.generatePairingCode(nil) }
        settings.onNudgeEnabled = { [weak self] in self?.setNudgeEnabled($0) }
        settings.onNudgeAlias = { [weak self] in self?.setNudgeAlias($0) }
        settings.onRegenerateNudgeTopic = { [weak self] in self?.regenerateNudgeTopic() }
        settingsState = settings

        // Replicate each surfaced hook event to the paired iPhone, in the order
        // the reducer applied it (the bridge's enqueue is a thread-safe yield).
        monitorState.onEvent = { [lanBridgeBox] event, ts in
            lanBridgeBox.current?.replicate(event, at: ts)
        }

        installMenuBar()
        observeAttention()
        notch?.setVisible(islandVisible)                  // honor remembered choice
        startListening()
        startReaper()
    }

    // MARK: - Menu bar

    private func installMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        let menu = NSMenu()
        let header = NSMenuItem(title: "Reviewer 2", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(.separator())

        let ask = NSMenuItem(title: "Approve in island (Ask)", action: #selector(chooseAsk), keyEquivalent: "")
        ask.target = self
        let monitor = NSMenuItem(title: "Monitor only", action: #selector(chooseMonitor), keyEquivalent: "")
        monitor.target = self
        menu.addItem(ask)
        menu.addItem(monitor)
        menu.addItem(.separator())

        let pairing = NSMenuItem(title: "Generate Pairing Code...", action: #selector(generatePairingCode), keyEquivalent: "p")
        pairing.target = self
        menu.addItem(pairing)

        // Off-LAN: pair through the deployed Cloudflare relay so the iPhone can
        // approve/deny while on a different network (docs/design/pairing.md §5.5
        // path 2). Asks for the relay URL, then runs the SAME six-digit handshake
        // against the relay's /pair/* routes instead of the LAN listener.
        let relayPairing = NSMenuItem(
            title: "Pair over Relay (off-LAN)...",
            action: #selector(generateRelayPairingCode), keyEquivalent: "")
        relayPairing.target = self
        menu.addItem(relayPairing)
        menu.addItem(.separator())

        // Menu-bar icon appearance — lets the user force contrast when the
        // auto (template) glyph blends into their menu bar.
        let iconParent = NSMenuItem(title: "Menu Bar Icon", action: nil, keyEquivalent: "")
        let iconMenu = NSMenu()
        iconStyleItems = MenuBarIconStyle.allCases.map { style in
            let it = NSMenuItem(title: style.menuTitle, action: #selector(chooseIconStyle(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = style.rawValue
            iconMenu.addItem(it)
            return it
        }
        iconParent.submenu = iconMenu
        menu.addItem(iconParent)
        menu.addItem(.separator())

        let island = NSMenuItem(title: "Turn Off Island", action: #selector(toggleIsland), keyEquivalent: "")
        island.target = self
        island.image = NSImage(systemSymbolName: "power", accessibilityDescription: nil)
        menu.addItem(island)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Reviewer 2", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
        askItem = ask
        monitorItem = monitor
        pairingItem = pairing
        islandItem = island
        applyStatusIconStyle()
        refreshMenuState()
    }

    private func refreshMenuState() {
        askItem?.state = policyBox.current == .ask ? .on : .off
        monitorItem?.state = policyBox.current == .monitor ? .on : .off
        switch model.pairingPhase {
        case .idle:
            pairingItem?.title = isPaired ? "✓ Paired" : "Generate Pairing Code…"
            pairingItem?.isEnabled = true
        case .generatingCode, .awaitingPhone, .verifyFingerprint:
            pairingItem?.title = "Pairing…"
            pairingItem?.isEnabled = false
        case .completed:
            pairingItem?.title = "✓ Paired"
            pairingItem?.isEnabled = true
        case .failed:
            pairingItem?.title = "Generate Pairing Code…"
            pairingItem?.isEnabled = true
        }
        islandItem?.title = islandVisible ? "Turn Off Island" : "Turn On Island"
        for item in iconStyleItems {
            item.state = (item.representedObject as? String) == iconStyle.rawValue ? .on : .off
        }
    }

    /// Tint the menu-bar icon red whenever a session needs attention, so the
    /// status is glanceable without opening the island.
    private func observeAttention() {
        attentionObserver = model.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                DispatchQueue.main.async { self?.applyStatusIconStyle() }
            }
        applyStatusIconStyle()
    }

    /// Renders the menu-bar antenna for the chosen `iconStyle`, composing the
    /// red attention tint on top. Called on launch, whenever attention changes,
    /// and when the user picks a style. `auto` follows the menu bar; `light`/
    /// `dark` force a fixed glyph colour; `badge` puts the glyph on a filled
    /// rounded background so it reads on any menu bar.
    private func applyStatusIconStyle() {
        guard let button = statusItem?.button else { return }
        let attention = model.hasAttention
        // This fires on every IslandModel publish (hover, lastEvent, decisions),
        // but only attention/style affect the icon — skip the rest.
        let key = "\(iconStyle.rawValue)#\(attention)"
        guard key != appliedIconKey else { return }
        appliedIconKey = key

        guard let image = statusGlyph else {
            button.image = nil
            button.title = "CT"                           // SF Symbol unavailable
            return
        }

        button.wantsLayer = true
        button.layer?.cornerRadius = 0
        button.layer?.backgroundColor = nil
        button.image = image

        switch iconStyle {
        case .auto:
            button.contentTintColor = attention ? .systemRed : nil
        case .light:
            button.contentTintColor = attention ? .systemRed : .white
        case .dark:
            button.contentTintColor = attention ? .systemRed : .black
        case .badge:
            button.contentTintColor = .white
            button.layer?.cornerRadius = 4
            button.layer?.backgroundColor =
                (attention ? NSColor.systemRed : NSColor.controlAccentColor).cgColor
        }
    }

    @objc private func chooseIconStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = MenuBarIconStyle(rawValue: raw) else { return }
        setIconStyle(style)
    }

    private func setPolicy(_ policy: DecisionPolicy) {
        policyBox.set(policy)
        UserDefaults.standard.set(policy.rawValue, forKey: Self.policyDefaultsKey)
        settingsState?.policy = policy
        refreshMenuState()
    }

    private func setIconStyle(_ style: MenuBarIconStyle) {
        iconStyle = style
        UserDefaults.standard.set(style.rawValue, forKey: Self.iconStyleKey)
        settingsState?.iconStyle = style
        applyStatusIconStyle()
        refreshMenuState()
    }

    /// Show/hide the floating island while leaving the menu bar + monitor up.
    private func setIslandVisible(_ visible: Bool) {
        islandVisible = visible
        UserDefaults.standard.set(visible, forKey: Self.islandVisibleKey)
        settingsState?.islandVisible = visible
        notch?.setVisible(visible)
        refreshMenuState()
    }

    @objc private func openSettings(_ sender: Any?) {
        if settingsWindow == nil, let settingsState {
            settingsWindow = SettingsWindowController(settings: settingsState, model: model)
        }
        // settingsState is kept current by setPolicy/setIconStyle/setIslandVisible,
        // so no re-sync is needed on open.
        settingsWindow?.present()
    }

    @objc private func chooseAsk(_ sender: Any?) { setPolicy(.ask) }
    @objc private func chooseMonitor(_ sender: Any?) { setPolicy(.monitor) }
    @objc private func toggleIsland(_ sender: Any?) { setIslandVisible(!islandVisible) }
    @objc private func quitApp(_ sender: Any?) { NSApp.terminate(nil) }

    // MARK: - Pairing

    @objc private func generatePairingCode(_ sender: Any?) {
        guard case .idle = model.pairingPhase else { return }
        // Relay-free LAN pairing (invariant #5): the Mac serves the six-digit
        // handshake itself over Bonjour, so there's no Hub URL to resolve.
        Task { await runPairingFlow() }
    }

    /// UserDefaults key for the last relay URL the user typed, so the prompt
    /// pre-fills it next time.
    private static let relayURLKey = "control-tower.relayURL"

    @objc private func generateRelayPairingCode(_ sender: Any?) {
        guard case .idle = model.pairingPhase else { return }
        guard let relayURL = promptForRelayURL() else { return }   // user cancelled
        UserDefaults.standard.set(relayURL.absoluteString, forKey: Self.relayURLKey)
        Task { await runRelayPairingFlow(relayURL: relayURL) }
    }

    /// Asks the user for the deployed relay's base URL (e.g.
    /// `https://control-tower-hub.<sub>.workers.dev`). Returns `nil` on cancel or
    /// an unparseable entry.
    private func promptForRelayURL() -> URL? {
        let alert = NSAlert()
        alert.messageText = "Pair over Relay"
        alert.informativeText = "Enter your relay's base URL. The iPhone uses the same URL plus the six-digit code."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")

        // PasteableTextField (not plain NSTextField): this app has no Edit menu, so
        // ⌘V wouldn't otherwise paste the relay URL into the field.
        let field = PasteableTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "https://control-tower-hub.<subdomain>.workers.dev"
        field.stringValue = UserDefaults.standard.string(forKey: Self.relayURLKey) ?? ""
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let trimmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme != nil, url.host != nil else {
            model.pairingPhase = .failed("That doesn't look like a valid relay URL.")
            refreshMenuState()
            return nil
        }
        return url
    }

    /// Off-LAN pairing: runs the Host side of the six-digit handshake against the
    /// deployed relay's `/pair/*` routes (docs/design/pairing.md §5.5 path 2)
    /// instead of the in-process LAN listener. Mirrors `runPairingFlow` but swaps
    /// the transport for `URLSessionPairingHTTP(baseURL: relayURL)` and persists
    /// the relay URL as `hubURL`, so the live link can ride the Hub leg when the
    /// two devices are on different networks. The iPhone counterpart
    /// (`startHubPairing`) is already built and persists its own `hubURL`, so one
    /// handshake puts BOTH ends on the relay.
    private func runRelayPairingFlow(relayURL: URL) async {
        await MainActor.run {
            model.pairingPhase = .generatingCode
            refreshMenuState()
        }

        let http = URLSessionPairingHTTP(baseURL: relayURL)
        let client = PairingClient(http: http)

        do {
            let pairing = try await client.runHost(
                onInvitation: { [weak self] invitation in
                    FileHandle.standardError.write(Data("""

                    ┌─────────────────────────────────────┐
                    │                                     │
                    │   Pairing code: \(invitation.pairingCode)                   │
                    │                                     │
                    │   Enter this code + the relay URL   │
                    │   on your iPhone (any network)      │
                    │                                     │
                    └─────────────────────────────────────┘

                    Relay: \(relayURL.absoluteString)
                    Room:  \(invitation.roomID.uuidString)
                    """.utf8))
                    Task { @MainActor in
                        guard let self else { return }
                        self.model.pairingPhase = .awaitingPhone(
                            code: invitation.pairingCode,
                            roomID: invitation.roomID.uuidString
                        )
                        self.refreshMenuState()
                    }
                },
                onFingerprintReady: { [weak self] words in
                    guard let self else { return false }
                    return await self.awaitFingerprintConfirmation(words: words)
                }
            )

            let persisted = MacPersistedPairing(
                pairingID: pairing.pairingID,
                roomID: pairing.roomID,
                kPair: pairing.kPair,
                token: pairing.token,
                side: pairing.side,
                fingerprintWords: pairing.fingerprintWords,
                hubURL: relayURL.absoluteString   // relay endpoint → lights the Hub leg
            )
            persisted.save()

            await MainActor.run {
                isPaired = true
                model.pairingPhase = .completed
                startLANHost(persisted)        // now also dials the Hub (hubURL set)
                refreshMenuState()
            }
        } catch PairingError.userCancelled {
            await MainActor.run {
                model.pairingPhase = .idle
                refreshMenuState()
            }
        } catch {
            await MainActor.run {
                model.pairingPhase = .failed(error.localizedDescription)
                refreshMenuState()
            }
        }
    }

    private func runPairingFlow() async {
        await MainActor.run {
            model.pairingPhase = .generatingCode
            refreshMenuState()
        }

        // Stand up a local pairing room and serve its four /pair/* routes over
        // the LAN (Bonjour `_control-tower-pair._tcp`). The Host drives its OWN
        // side of the handshake in-process via `LocalPairingHTTP` (no socket
        // loopback); the iPhone reaches the same room over HTTP after Bonjour
        // discovery. No relay, no internet (docs/design/pairing.md §5.5 path 1).
        let room = PairingRoom()
        let server = LANPairingServer(room: room)
        do {
            try await server.start()
        } catch {
            await MainActor.run {
                model.pairingPhase = .failed("Couldn't start the LAN pairing listener: \(error.localizedDescription)")
                refreshMenuState()
            }
            return
        }

        let http = LocalPairingHTTP(room: room)
        let client = PairingClient(http: http)

        do {
            let pairing = try await client.runHost(
                onInvitation: { [weak self] invitation in
                    // Print to stderr so the code is visible in the terminal
                    // where the user launched the app.
                    FileHandle.standardError.write(Data("""

                    ┌─────────────────────────────────────┐
                    │                                     │
                    │   Pairing code: \(invitation.pairingCode)                   │
                    │                                     │
                    │   Enter this code on your iPhone    │
                    │   (both devices on the same Wi-Fi)  │
                    │                                     │
                    └─────────────────────────────────────┘

                    Room: \(invitation.roomID.uuidString)
                    """.utf8))
                    Task { @MainActor in
                        guard let self else { return }
                        self.model.pairingPhase = .awaitingPhone(
                            code: invitation.pairingCode,
                            roomID: invitation.roomID.uuidString
                        )
                        self.refreshMenuState()
                    }
                },
                onFingerprintReady: { [weak self] words in
                    guard let self else { return false }
                    return await self.awaitFingerprintConfirmation(words: words)
                }
            )

            let persisted = MacPersistedPairing(
                pairingID: pairing.pairingID,
                roomID: pairing.roomID,
                kPair: pairing.kPair,
                token: pairing.token,
                side: pairing.side,
                fingerprintWords: pairing.fingerprintWords,
                hubURL: ""                     // LAN pairing — no relay endpoint
            )
            persisted.save()

            // `runHost` returns the instant BOTH sides confirm, but the iPhone
            // still needs one more `/pair/confirm` poll to collect its own token
            // (it gets `awaitingPeer` until the Host confirms). Keep the pairing
            // server up for a short grace window so that final poll lands, then
            // retire it. Tracked so teardown can cancel it.
            pairingGraceTask = Task {
                try? await Task.sleep(nanoseconds: Self.pairingServerGraceNanos)
                await server.stop()
            }

            await MainActor.run {
                isPaired = true
                model.pairingPhase = .completed
                startLANHost(persisted)        // begin serving the just-paired iPhone over LAN
                refreshMenuState()
            }
        } catch PairingError.userCancelled {
            await server.stop()
            await MainActor.run {
                model.pairingPhase = .idle
                refreshMenuState()
            }
        } catch {
            await server.stop()
            await MainActor.run {
                model.pairingPhase = .failed(error.localizedDescription)
                refreshMenuState()
            }
        }
    }

    /// Show fingerprint words in the island and wait for user tap on
    /// Confirm/Cancel via CheckedContinuation.
    private func awaitFingerprintConfirmation(words: [String]) async -> Bool {
        await MainActor.run {
            model.pairingPhase = .verifyFingerprint(words: words)
            // Wire the model callback to resume the continuation
            model.onFingerprintConfirm = { [weak self] confirmed in
                self?.fingerprintContinuation?.resume(returning: confirmed)
                self?.fingerprintContinuation = nil
            }
            refreshMenuState()
        }
        return await withCheckedContinuation { continuation in
            fingerprintContinuation = continuation
        }
    }

    // MARK: - Listener

    private func startListening() {
        let listener = self.listener
        let state = self.monitorState
        let broker = self.broker
        let model = self.model
        let policyBox = self.policyBox
        let timeout = self.timeout

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try listener.serve { envelope in
                    guard case let .request(request) = envelope.payload else { return nil }
                    // `ingest` replicates the event to the paired iPhone via the
                    // ordered `onEvent` sink (wired in `start`), so it lands in
                    // source-of-truth order; no racing per-event Task here.
                    let (ledger, _) = state.ingest(request, requestID: envelope.id, at: envelope.ts)
                    let lastEvent = request.agentEvent
                    DispatchQueue.main.async { model.apply(ledger, lastEvent: lastEvent) }

                    guard request.expectsReply else { return nil }
                    // A question (AskUserQuestion) fires a PermissionRequest, but
                    // it's surfaced as a read-only choice — never gate the agent
                    // on it. Reply "defer" immediately (no Tink, no red blocking
                    // light, no 60s stall) so Claude shows the question in its own
                    // UI and the user answers it there; the island just mirrors it.
                    if request.agentPayload["tool_name"]?.stringValue == HookEventMapper.questionToolName {
                        let reply = MacSessionMonitor.reply(for: request, directive: .deferToAgent)
                        return HookEnvelope(
                            kind: .reply, id: ULID.generate(), ts: Date(),
                            replyTo: envelope.id, payload: .reply(reply))
                    }
                    let approvalID = envelope.id
                    let directive = Self.resolveDirective(
                        policy: policyBox.current, broker: broker, model: model,
                        approvalID: approvalID, timeout: timeout)
                    let reply = MacSessionMonitor.reply(for: request, directive: directive)
                    return HookEnvelope(
                        kind: .reply, id: ULID.generate(), ts: Date(),
                        replyTo: envelope.id, payload: .reply(reply))
                }
            } catch {
                DispatchQueue.main.async { model.lastEvent = "listener unavailable" }
            }
        }
    }

    // MARK: - LAN host (Bonjour)

    /// Builds and starts the LAN host bridge for `persisted`, so the paired
    /// iPhone discovers this Mac over Bonjour, sees its sessions live, and
    /// answers approvals. Replaces any prior bridge. A failure to bind the
    /// listener is non-fatal — the Mac keeps monitoring locally (invariant #1).
    /// Resolves the relay URL for the live link: the persisted `hubURL` (set by
    /// a relay pairing), or a `CONTROL_TOWER_HUB_URL` dev override, else `nil`
    /// (LAN-only). Returns `nil` for any unparseable value so a bad string can
    /// never accidentally dial somewhere — and `nil` keeps the Hub dark
    /// (invariant #5).
    private static func resolveHubURL(persisted: MacPersistedPairing) -> URL? {
        if let override = ProcessInfo.processInfo.environment["CONTROL_TOWER_HUB_URL"],
           !override.isEmpty {
            return URL(string: override)
        }
        return persisted.hubURL.isEmpty ? nil : URL(string: persisted.hubURL)
    }

    /// Builds the off-by-default notify-nudge coordinator from a config, or `nil`
    /// when the feature is disabled/unconfigured (then the whole path is a no-op —
    /// invariant #1, monitor never gate). The nudge `label` is the user-authored
    /// alias ONLY; it is NEVER the machine hostname or any `SessionIdentity`
    /// (privacy — `NudgeSignal`, `docs/design/notify-nudge.md` §5).
    private static func nudgeCoordinator(
        for cfg: NudgeConfig, pairing: EstablishedPairing
    ) -> NudgeCoordinator? {
        guard let notifier = cfg.makeNotifier() else { return nil }
        return NudgeCoordinator(
            pairingID: pairing.pairingID, notifier: notifier, label: cfg.sessionAlias)
    }

    // MARK: - Notify-nudge settings (free off-LAN wake)

    /// Toggles the nudge, persists to the Keychain, and hot-swaps the coordinator
    /// on the live bridge (no leg restart). On the first enable with no topic yet,
    /// mints a fresh CSPRNG ntfy topic and reflects it into the Settings window.
    private func setNudgeEnabled(_ enabled: Bool) {
        var cfg = NudgeConfig.load()
        cfg.enabled = enabled
        if enabled, (cfg.ntfyTopic ?? "").isEmpty {
            cfg.ntfyTopic = NudgeConfig.randomTopic()
        }
        // Persist FIRST: a failed Keychain write must not leave the live bridge
        // nudging (or the window showing a topic the user subscribes to) while
        // durable state stays `.disabled` — which would orphan that subscription
        // on the next launch. Only reflect/apply a config that actually survives.
        guard cfg.save() else { return }
        settingsState?.nudgeTopic = cfg.ntfyTopic ?? ""
        applyNudgeConfig(cfg)
    }

    /// Persists a new (or cleared) user-authored alias and re-applies it. An
    /// empty/whitespace alias maps back to `nil` (content-free).
    private func setNudgeAlias(_ alias: String) {
        var cfg = NudgeConfig.load()
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        cfg.sessionAlias = trimmed.isEmpty ? nil : trimmed
        guard cfg.save() else { return }
        applyNudgeConfig(cfg)
    }

    /// Rotates the ntfy topic (a bearer secret) — e.g. if the user thinks it
    /// leaked — and reflects the new value into the Settings window.
    private func regenerateNudgeTopic() {
        var cfg = NudgeConfig.load()
        cfg.ntfyTopic = NudgeConfig.randomTopic()
        // Only surface (and subscribe the phone to) a topic that actually persisted.
        guard cfg.save() else { return }
        settingsState?.nudgeTopic = cfg.ntfyTopic ?? ""
        applyNudgeConfig(cfg)
    }

    /// Rebuilds the coordinator from `cfg` and swaps it onto the live bridge; a
    /// disabled/unconfigured `cfg` yields `nil`, clearing it back to a no-op.
    /// Harmless with no live pairing (nothing to swap onto).
    private func applyNudgeConfig(_ cfg: NudgeConfig) {
        guard let persisted = MacPersistedPairing.load(),
              let bridge = lanBridgeBox.current else { return }
        let coordinator = Self.nudgeCoordinator(
            for: cfg, pairing: persisted.makeEstablishedPairing())
        Task { await bridge.setNudgeCoordinator(coordinator) }
    }

    private func startLANHost(_ persisted: MacPersistedPairing) {
        let pairing = persisted.makeEstablishedPairing()
        guard pairing.side == .host else { return }

        if let old = lanBridgeBox.current {
            Task { await old.stop() }
        }
        // Light the off-LAN Hub leg when the pairing carries a relay URL (a
        // relay pairing). An empty `hubURL` (every LAN pairing) ⇒ nil ⇒ the Hub
        // is never dialed and the Mac stays LAN-only (invariant #5). A
        // `CONTROL_TOWER_HUB_URL` env override lets a LAN pairing reach a local
        // `wrangler dev` relay for testing without re-pairing.
        let hubURL = Self.resolveHubURL(persisted: persisted)
        let bridge = HostLANBridge(
            pairing: pairing, hubURL: hubURL,
            nudgeCoordinator: Self.nudgeCoordinator(for: NudgeConfig.load(), pairing: pairing))
        lanBridgeBox.set(bridge)

        let state = self.monitorState
        let broker = self.broker
        let model = self.model
        let box = self.lanBridgeBox
        Task {
            do {
                try await bridge.start(
                    // Catch a freshly-attached phone up on existing sessions.
                    snapshot: { state.snapshotEvents(at: Date()) },
                    // A decision tapped on the phone gates the agent + converges
                    // both ledgers.
                    onDecision: { event in
                        Self.applyCompanionDecision(event, state: state, broker: broker, model: model)
                    }
                )
            } catch {
                // Listener failed to bind — tear the wedged instance down so a
                // later pairing/launch can rebind, and keep monitoring locally
                // (fail-open, invariant #1).
                await bridge.stop()
                box.set(nil)
                DispatchQueue.main.async { model.lastEvent = "LAN host unavailable" }
            }
        }
    }

    /// Folds a companion's resolution into the source of truth, gates the
    /// parked agent (for an approval), and updates the island. Invoked from the
    /// bridge actor (off the main thread); only the model touch hops to main.
    private static func applyCompanionDecision(
        _ event: ControlEvent, state: MonitorState, broker: DecisionBroker, model: IslandModel
    ) {
        let ledger = state.apply(event, at: Date())
        var resolvedApprovalID: String?
        if case let .approvalResolved(payload) = event {
            resolvedApprovalID = payload.approvalID
            // Unblock the parked PermissionRequest listener thread (no-op if
            // none is waiting — e.g. monitor mode or it already timed out).
            if let directive = MacSessionMonitor.directive(
                for: payload.outcome, denyReason: "denied from iPhone") {
                broker.resolve(id: payload.approvalID, directive)
            }
        }
        DispatchQueue.main.async {
            model.apply(ledger, lastEvent: "resolved on iPhone")
            if let resolvedApprovalID { model.endDecision(resolvedApprovalID) }
        }
    }

    /// Resolves a live approval the Mac user answered in the island: unblocks
    /// the parked agent AND replicates an `approval_resolved` to the paired
    /// iPhone so its card clears too (the reducer clears a pending approval
    /// ONLY on `approval_resolved`, never on later activity). Runs on the main
    /// thread (invoked from the SwiftUI decision buttons).
    private func resolveLocally(approvalID: String, decision: IslandDecision) {
        let directive: MacSessionMonitor.Directive
        let outcome: ApprovalOutcome
        switch decision {
        case .allowOnce:   directive = .allow;                                  outcome = .allowOnce
        case .allowAlways: directive = .allowAlways();                          outcome = .allowAlways
        case .deny:        directive = .deny(reason: "denied from the island"); outcome = .deny
        }
        broker.resolve(id: approvalID, directive)

        // Express the local answer as the same event the phone would have sent,
        // so the source of truth and the companion mirror both converge.
        if let sessionID = monitorState.sessionID(forApprovalID: approvalID) {
            let now = Date()
            let event = ControlEvent.approvalResolved(ApprovalResolvedPayload(
                sessionID: sessionID, approvalID: approvalID, outcome: outcome,
                summary: "Resolved on Mac"))
            let ledger = monitorState.apply(event, at: now)
            model.apply(ledger, lastEvent: model.lastEvent)
            lanBridgeBox.current?.replicate(event, at: now)   // tell the phone so its card clears too
        }
        model.endDecision(approvalID)
    }

    // MARK: - Reflective-grace reaper (Issue 2)

    /// Periodically sweeps `completed` sessions that have been visible for
    /// their grace window, so finished rows linger briefly (you see them
    /// finish) then auto-clean instead of stacking forever. The sweep runs on
    /// a background queue; eviction goes through the single reducer surface
    /// under `MonitorState`'s lock, and the re-projection hops to the main
    /// thread (the same path as the listener). It runs even while the island is
    /// hidden — cleanup is about state, not visibility — and preserves the
    /// status line (`lastEvent`) so a silent reap doesn't flash text.
    private func startReaper() {
        let state = self.monitorState
        let model = self.model
        let grace = self.reapGrace
        // Tick at a fraction of the grace so cleanup latency stays bounded,
        // floored at 1s and capped at 5s so tiny/huge graces still behave.
        let interval = max(1.0, min(grace / 4, 5.0))

        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler {
            guard let ledger = state.reapCompleted(olderThan: grace, now: Date()) else { return }
            DispatchQueue.main.async { model.apply(ledger, lastEvent: model.lastEvent) }
        }
        timer.resume()
        reapTimer = timer
    }

    /// Resolve a round-trip hook to a directive per policy. In `ask` mode this
    /// blocks the calling listener thread until the island answers or the
    /// timeout fires — other hooks keep flowing on their own threads.
    private static func resolveDirective(
        policy: DecisionPolicy, broker: DecisionBroker, model: IslandModel,
        approvalID: String, timeout: TimeInterval
    ) -> MacSessionMonitor.Directive {
        switch policy {
        case .allow: return .allow
        case .deny: return .deny(reason: "denied on the Mac")
        case .monitor: return .deferToAgent
        case .ask:
            DispatchQueue.main.async { model.beginDecision(approvalID) }
            let directive = broker.awaitDecision(id: approvalID, timeout: timeout)
            DispatchQueue.main.async { model.endDecision(approvalID) }
            return directive
        }
    }

    func stop() {
        reapTimer?.cancel()
        reapTimer = nil
        pairingGraceTask?.cancel()
        pairingGraceTask = nil
        listener.stop()
        if let bridge = lanBridgeBox.current {
            Task { await bridge.stop() }
            lanBridgeBox.set(nil)
        }
    }
}

/// An `NSTextField` that handles the standard editing shortcuts (⌘C/⌘V/⌘X/⌘A/⌘Z)
/// itself. Reviewer 2 runs as an `.accessory` (LSUIElement) app with no Edit menu,
/// and AppKit normally routes those key equivalents through the Edit menu — so in a
/// plain `NSTextField` (e.g. inside an `NSAlert.accessoryView`) paste silently does
/// nothing. Forwarding the selectors to the first responder (the field editor)
/// restores copy/paste without us having to install a whole menu bar.
final class PasteableTextField: NSTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
        else { return super.performKeyEquivalent(with: event) }

        switch event.charactersIgnoringModifiers {
        case "x": return NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: self)
        case "c": return NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: self)
        case "v": return NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: self)
        case "a": return NSApp.sendAction(#selector(NSResponder.selectAll(_:)), to: nil, from: self)
        case "z": return NSApp.sendAction(Selector(("undo:")), to: nil, from: self)
        default:  return super.performKeyEquivalent(with: event)
        }
    }
}

/// App lifecycle. Holds the controller strongly and starts it once AppKit is up.
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = AppController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }
}

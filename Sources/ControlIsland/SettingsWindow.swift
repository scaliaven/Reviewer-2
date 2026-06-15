import AppKit
import SwiftUI
import ControlCore

/// Live-bound settings the SwiftUI window edits. `AppController` owns one
/// instance and keeps it in sync with the menu-bar menu; every edit routes
/// back through the `on…` callbacks so there's still a single place that
/// actually applies a change (UserDefaults + status-icon / island refresh).
final class SettingsState: ObservableObject {
    @Published var policy: DecisionPolicy
    @Published var iconStyle: MenuBarIconStyle
    @Published var islandVisible: Bool

    /// Notify-nudge (free off-LAN wake). `nudgeTopic` is a bearer secret shown so
    /// the user can subscribe in the ntfy app; `nudgeAlias` is the optional,
    /// user-authored label (never a hostname). See `docs/design/notify-nudge.md`.
    @Published var nudgeEnabled: Bool
    @Published var nudgeTopic: String
    @Published var nudgeAlias: String

    var onPolicy: ((DecisionPolicy) -> Void)?
    var onIconStyle: ((MenuBarIconStyle) -> Void)?
    var onIslandVisible: ((Bool) -> Void)?
    var onGeneratePairing: (() -> Void)?
    var onNudgeEnabled: ((Bool) -> Void)?
    var onNudgeAlias: ((String) -> Void)?
    var onRegenerateNudgeTopic: (() -> Void)?

    init(
        policy: DecisionPolicy, iconStyle: MenuBarIconStyle, islandVisible: Bool,
        nudgeEnabled: Bool = false, nudgeTopic: String = "", nudgeAlias: String = ""
    ) {
        self.policy = policy
        self.iconStyle = iconStyle
        self.islandVisible = islandVisible
        self.nudgeEnabled = nudgeEnabled
        self.nudgeTopic = nudgeTopic
        self.nudgeAlias = nudgeAlias
    }
}

/// The Settings window content — the accessory app's only real window. Mirrors
/// the menu-bar menu so there's a discoverable place to configure everything.
struct SettingsView: View {
    @ObservedObject var settings: SettingsState
    @ObservedObject var model: IslandModel

    var body: some View {
        Form {
            Section("Decisions") {
                Picker("When Claude asks permission", selection: $settings.policy) {
                    Text("Ask me in the island").tag(DecisionPolicy.ask)
                    Text("Monitor only (don't gate)").tag(DecisionPolicy.monitor)
                }
                .pickerStyle(.radioGroup)
                .onChange(of: settings.policy) { _, value in settings.onPolicy?(value) }
                Text("“Ask” pops the approval card under the notch with the full command/diff to expand. “Monitor only” never gates — Claude keeps its own prompt.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Menu Bar Icon") {
                Picker("Appearance", selection: $settings.iconStyle) {
                    ForEach(MenuBarIconStyle.allCases, id: \.self) { style in
                        Text(style.menuTitle).tag(style)
                    }
                }
                .onChange(of: settings.iconStyle) { _, value in settings.onIconStyle?(value) }
                Text("Use Light/Dark or a filled badge if the auto glyph blends into your menu bar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Island") {
                Toggle("Show the island under the notch", isOn: $settings.islandVisible)
                    .onChange(of: settings.islandVisible) { _, value in settings.onIslandVisible?(value) }
                Text("When off, monitoring continues from the menu bar.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("iPhone Pairing") {
                LabeledContent("Status", value: pairingStatus)
                Button("Generate Pairing Code…") { settings.onGeneratePairing?() }
                    .disabled(model.pairingActive)
                Text("The six-digit code appears under the notch. Enter it on your iPhone, then confirm the matching fingerprint words.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Off-LAN Nudge (free)") {
                Toggle("Buzz my phone when it isn't connected", isOn: $settings.nudgeEnabled)
                    .onChange(of: settings.nudgeEnabled) { _, value in settings.onNudgeEnabled?(value) }
                if settings.nudgeEnabled {
                    LabeledContent("Subscribe to") {
                        Text(settings.nudgeTopic.isEmpty ? "—" : "ntfy.sh/\(settings.nudgeTopic)")
                            .textSelection(.enabled)
                            .font(.system(.body, design: .monospaced))
                    }
                    Button("Generate New Topic…") { settings.onRegenerateNudgeTopic?() }
                    TextField("Label (optional)", text: $settings.nudgeAlias,
                              prompt: Text("e.g. work laptop"))
                        .onSubmit { settings.onNudgeAlias?(settings.nudgeAlias) }
                }
                Text("When your iPhone isn't connected and a session needs approval, Reviewer 2 sends a **content-free** push to ntfy.sh — no Apple Developer account, no relay. Install the free **ntfy** app, subscribe to the topic above, then open Reviewer 2 to approve. The topic is a secret — don't share it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 480)
    }

    private var pairingStatus: String {
        switch model.pairingPhase {
        case .completed:        return "Paired"
        case .awaitingPhone:    return "Showing code…"
        case .verifyFingerprint: return "Verifying fingerprint…"
        case .generatingCode:   return "Connecting to Hub…"
        case .failed, .idle:    return "Not paired"
        }
    }
}

/// Hosts `SettingsView` in a standard titled window. Kept alive by
/// `AppController` (not released on close) so reopening is instant and the
/// bound `SettingsState` survives.
final class SettingsWindowController: NSWindowController {
    convenience init(settings: SettingsState, model: IslandModel) {
        let hosting = NSHostingController(rootView: SettingsView(settings: settings, model: model))
        let window = NSWindow(contentViewController: hosting)
        window.title = "Reviewer 2 Settings"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        self.init(window: window)
    }

    /// Brings the window to the front. The app is `.accessory`, so it needs an
    /// explicit activate to take focus.
    func present() {
        guard let window else { return }
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}

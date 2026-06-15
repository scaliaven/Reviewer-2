import Foundation

// iOS-only. Everything in this file is guarded so `swift build` /
// `swift test` on the macOS CI runner compile it OUT cleanly. Note the
// guard combines `os(iOS)` with `canImport(ActivityKit)`: on a macOS host
// `ActivityKit` *is* importable, but its `ActivityAttributes` protocol is
// marked `@available(macOS, unavailable)`, so `canImport` alone is not
// enough — the `os(iOS)` term is what actually compiles this out on the
// macOS CI runner. The SwiftUI Live Activity widget chrome
// (`ActivityConfiguration`, dynamic-island regions) only exists in the
// WidgetKit/ActivityKit world. The shape here is the testable contract; the
// real `.app` + widget-extension Xcode target that hosts and starts the
// Activity is a thin adapter built outside SwiftPM (see deferred
// integration notes).
//
// Design note (docs/design/pairing.md §5.5 path 3 + §5.8): the Live Activity
// is how a backgrounded Companion shows "this session needs you" after an
// APNs wake. Its ContentState is a pure projection of the Host's session
// state — the iPhone is a leaf (protocol invariant: Mac is the only source
// of truth), so this never mutates a ledger; it only renders one session's
// title, phase, and pending-approval summary.

#if os(iOS) && canImport(ActivityKit)
import ActivityKit

/// ActivityKit attributes for a single Control Tower session's Live Activity.
///
/// `ActivityAttributes` splits into:
///   - the *static* attributes fixed for the activity's lifetime (here: the
///     session's composite id string and its display title), and
///   - the dynamic `ContentState`, pushed/updated as the session advances.
///
/// We key the Activity on the session's `SessionIdentity.stringValue` so an
/// APNs update (which carries only `pairing_id` + event-class, never
/// plaintext — §5.5) can be correlated to the right Activity once the app
/// pulls the encrypted backlog.
public struct ControlActivityAttributes: ActivityAttributes {

    /// The dynamic, updatable content of the Live Activity. A pure
    /// projection of the session record — no behaviour, just the fields the
    /// Lock Screen / Dynamic Island render.
    public struct ContentState: Codable, Hashable, Sendable {
        /// Coarse session phase the widget renders (running / waiting on the
        /// user / done). Mirrors `ControlCore.SessionStage` but is declared
        /// locally so the widget-extension target can depend on this file
        /// without linking the whole core.
        public enum Phase: String, Codable, Hashable, Sendable {
            case running
            case awaitingApproval
            case awaitingChoice
            case completed
        }

        /// The current phase.
        public var phase: Phase
        /// One-line summary of what the session is doing / waiting on
        /// (e.g. the approval prompt title). Empty when nothing is pending.
        public var pendingSummary: String
        /// Human label for the pending approval's primary action
        /// ("Allow once"), shown on the action affordance. `nil` when no
        /// approval is pending.
        public var primaryActionLabel: String?
        /// Count of sibling sessions also needing attention, so the Activity
        /// can show a "+N more" badge. Zero when this is the only one.
        public var additionalAttentionCount: Int

        public init(
            phase: Phase,
            pendingSummary: String = "",
            primaryActionLabel: String? = nil,
            additionalAttentionCount: Int = 0
        ) {
            self.phase = phase
            self.pendingSummary = pendingSummary
            self.primaryActionLabel = primaryActionLabel
            self.additionalAttentionCount = additionalAttentionCount
        }

        /// Whether the session is blocking on the user right now — drives
        /// the urgent presentation (tint, action button).
        public var needsAttention: Bool {
            phase == .awaitingApproval || phase == .awaitingChoice
        }
    }

    /// The session's composite identity, as its canonical
    /// `host:agent:agent_local_id` string (stable for the Activity's life).
    public var sessionID: String
    /// The session title shown as the Activity's headline.
    public var title: String

    public init(sessionID: String, title: String) {
        self.sessionID = sessionID
        self.title = title
    }
}
#endif

// MARK: - SwiftUI Live Activity view (iOS-only)

#if os(iOS) && canImport(ActivityKit) && canImport(WidgetKit) && canImport(SwiftUI)
import SwiftUI
import WidgetKit

/// The Lock Screen / banner presentation of a Control Tower session Live
/// Activity. Minimal on purpose: headline title, a phase line, and — when
/// the session is waiting on the user — the pending summary plus the
/// primary action label.
///
/// This is the *content* view. The widget-extension target wires it into an
/// `ActivityConfiguration` (with the Dynamic Island regions) in its own
/// `@main` widget bundle; that bundle is an Xcode target, not a SwiftPM
/// product, and is listed as deferred integration.
public struct ControlActivityLockScreenView: View {
    public let attributes: ControlActivityAttributes
    public let state: ControlActivityAttributes.ContentState

    public init(
        attributes: ControlActivityAttributes,
        state: ControlActivityAttributes.ContentState
    ) {
        self.attributes = attributes
        self.state = state
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(attributes.title)
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Text(phaseLabel)
                    .font(.caption)
                    .foregroundStyle(state.needsAttention ? .orange : .secondary)
            }
            if !state.pendingSummary.isEmpty {
                Text(state.pendingSummary)
                    .font(.subheadline)
                    .lineLimit(2)
            }
            if state.needsAttention, let action = state.primaryActionLabel {
                HStack {
                    Text(action)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.orange.opacity(0.2), in: Capsule())
                    if state.additionalAttentionCount > 0 {
                        Text("+\(state.additionalAttentionCount) more")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding()
    }

    private var phaseLabel: String {
        switch state.phase {
        case .running: return "Running"
        case .awaitingApproval: return "Needs approval"
        case .awaitingChoice: return "Needs a choice"
        case .completed: return "Done"
        }
    }
}
#endif

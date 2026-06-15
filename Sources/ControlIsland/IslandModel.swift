import Foundation
import Combine
import AppKit
import ControlCore

/// The pairing flow state for the Generate Pairing Code flow.
enum PairingPhase {
    case idle
    case generatingCode
    case awaitingPhone(code: String, roomID: String)
    case verifyFingerprint(words: [String])
    case completed
    case failed(String)
}

/// A decision the user taps in the island for a live (blocking) approval.
/// Mirrors the answerable subset of the Claude hook contract
/// (docs/spec/hooks.md §4.3): allow once, allow + switch the session to a
/// no-ask mode ("don't ask again"), or deny.
enum IslandDecision {
    case allowOnce
    case allowAlways
    case deny
}

/// A flattened, UI-friendly projection of one `SessionRecord` — the only thing
/// the notch view binds to. Pure value type so it crosses the listener thread →
/// main thread boundary cleanly.
struct SessionRow: Identifiable, Equatable {
    let id: String
    let title: String
    let agent: String          // display label, e.g. "Claude"
    let host: String           // session's originating host
    let isRemote: Bool         // host != this Mac → arrived over the SSH bridge
    let stage: SessionStage
    let isRunning: Bool
    let requiresAttention: Bool
    /// Activity summary, or the approval's command when one is pending.
    let detail: String
    /// True when this row is parked on a permission prompt.
    let isApproval: Bool
    /// The in-flight approval id (== hook envelope id), to resolve it live.
    let approvalID: String?
    let approvalTitle: String?
    /// Full, capped command/diff for the expanded "what you're approving" view.
    let approvalBody: String?
    /// True when the row is parked on a multi-option question (Claude's
    /// `AskUserQuestion`) rather than a yes/no approval — rendered as the
    /// question + its options, never as Allow/Deny.
    let isChoice: Bool
    let choiceTitle: String?
    let choiceOptions: [String]
}

/// The notch island's observable state. A pure projection of the live
/// `SessionLedger` (invariant #3: the reducer is the source of truth; the UI
/// never mutates session state, it only renders it). `@unchecked Sendable` is
/// sound because every mutation happens on the main thread — the socket
/// listener hands ledgers and decision events over via `DispatchQueue.main`.
final class IslandModel: ObservableObject, @unchecked Sendable {
    @Published var rows: [SessionRow] = []
    @Published var lastEvent: String = ""
    /// Hover drives expansion; a live approval pins it open regardless.
    @Published var hovering: Bool = false
    /// Pairing flow state.
    @Published var pairingPhase: PairingPhase = .idle

    /// Approval ids currently blocking a hook, waiting for a tap.
    @Published private(set) var liveDecisions: Set<String> = []
    /// Rows the user manually expanded (chevron) to read the full command/diff.
    /// A live decision auto-expands regardless; this is for peeking at a
    /// recorded-but-not-blocking approval.
    @Published private(set) var expandedRows: Set<String> = []

    /// Sessions already chimed as completed (so the done-sound fires once).
    private var completedSeen: Set<String> = []

    /// This Mac's hostname; a session whose host differs arrived over the SSH
    /// bridge (docs/guides/ssh-setup.md) and is badged "remote".
    private let localHost = ProcessInfo.processInfo.hostName

    /// The island is open when hovered OR when something needs a decision OR
    /// when a question is waiting to be read OR when pairing is in progress.
    /// A question auto-expands (unlike a non-blocking recorded approval) because
    /// it can't be answered from the island — you must read it and reply where
    /// it lives; the open card surfaces it. It clears when the agent's next
    /// action supersedes the choice (`preservedStage`/turn end), so it can't
    /// wedge the card open.
    var expanded: Bool {
        hovering || !liveDecisions.isEmpty || pairingActive || hasPendingChoice
    }

    /// Any row currently parked on a multi-option question.
    var hasPendingChoice: Bool { rows.contains(where: \.isChoice) }

    var pairingActive: Bool {
        switch pairingPhase {
        case .idle, .completed: return false
        default: return true
        }
    }

    var attentionCount: Int { rows.lazy.filter(\.requiresAttention).count }
    var hasAttention: Bool { attentionCount > 0 || !liveDecisions.isEmpty }
    var sessionCount: Int { rows.count }

    /// True when a given row has a *live* (still-blocking) approval the user
    /// can actually answer — vs. one merely recorded in the ledger.
    func isLive(_ row: SessionRow) -> Bool {
        guard row.isApproval, let id = row.approvalID else { return false }
        return liveDecisions.contains(id)
    }

    /// Re-project the ledger into rows. `orderedRecords` already sorts
    /// attention-first (docs/design/protocol.md §2.4).
    func apply(_ ledger: SessionLedger, lastEvent: String) {
        self.lastEvent = lastEvent
        self.rows = ledger.orderedRecords.map { record in
            let approval = record.pendingApproval
            let choice = record.pendingChoice
            let isChoice = record.stage == .awaitingChoice && choice != nil
            let detail: String
            if let choice, isChoice {
                detail = choice.summary
            } else if let approval, !approval.summary.isEmpty {
                detail = approval.summary
            } else {
                detail = record.summary
            }
            return SessionRow(
                id: String(describing: record.id),
                title: record.title.isEmpty ? "session" : record.title,
                agent: Self.agentLabel(record.id.agent),
                host: record.id.host,
                isRemote: record.id.host.caseInsensitiveCompare(localHost) != .orderedSame,
                stage: record.stage,
                isRunning: record.stage == .running,
                requiresAttention: record.requiresAttention,
                detail: detail,
                isApproval: record.stage == .awaitingApproval && approval != nil,
                approvalID: record.pendingApprovalID,
                approvalTitle: approval?.title,
                approvalBody: approval?.body,
                isChoice: isChoice,
                choiceTitle: isChoice ? choice?.title : nil,
                choiceOptions: isChoice ? (choice?.options ?? []) : [])
        }
        pruneExpanded()
        chimeOnNewlyCompleted(ledger)
    }

    /// Drop manual-expansion flags for rows that no longer have a pending
    /// approval body, so the set can't grow unbounded as sessions churn.
    private func pruneExpanded() {
        let live = Set(rows.compactMap { $0.approvalBody == nil ? nil : $0.id })
        expandedRows.formIntersection(live)
    }

    /// Play a short sound the first time each session reaches `completed`.
    private func chimeOnNewlyCompleted(_ ledger: SessionLedger) {
        let done = Set(ledger.orderedRecords
            .filter { $0.stage == .completed }
            .map { String(describing: $0.id) })
        let newlyDone = done.subtracting(completedSeen)
        if !newlyDone.isEmpty { NSSound(named: "Glass")?.play() }
        // A session that left `completed` (resumed) may chime again later.
        completedSeen.subtract(completedSeen.subtracting(done))
        completedSeen.formUnion(newlyDone)
    }

    /// A blocking approval just arrived — surface it (pins the island open) and
    /// chime once.
    func beginDecision(_ approvalID: String) {
        let wasEmpty = liveDecisions.isEmpty
        liveDecisions.insert(approvalID)
        if wasEmpty { NSSound(named: "Tink")?.play() }
    }

    /// The approval was answered (or timed out) — stop showing its buttons.
    func endDecision(_ approvalID: String) {
        liveDecisions.remove(approvalID)
    }

    /// Callback set by AppController to receive fingerprint confirmation from
    /// the island view's Confirm/Cancel buttons.
    var onFingerprintConfirm: (@Sendable (Bool) -> Void)?

    func resolveFingerprint(_ confirmed: Bool) {
        onFingerprintConfirm?(confirmed)
        onFingerprintConfirm = nil
    }

    /// Toggle the manual command/diff expansion for a row.
    func toggleRowExpanded(_ id: String) {
        if expandedRows.contains(id) { expandedRows.remove(id) } else { expandedRows.insert(id) }
    }

    static func agentLabel(_ agent: AgentKind) -> String {
        switch agent {
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        case .gemini: return "Gemini"
        case .kimi: return "Kimi"
        case .openCode: return "OpenCode"
        }
    }
}

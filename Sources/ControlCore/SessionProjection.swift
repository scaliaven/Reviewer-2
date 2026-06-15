import Foundation

// Read-only projection conveniences over the session-stage algebra and the
// `SessionRecord` value type. These are *pure derivations* — they never
// mutate ledger state. All session mutation continues to flow through the
// single reducer surface `SessionLedger.apply(_:at:)` /
// `applying(_:at:)` (docs/design/protocol.md §5.5: "There is no second
// mutation surface").

extension SessionStage {
    /// True for the two stages that need the user to act before the agent
    /// can proceed: `awaitingApproval` and `awaitingChoice`.
    ///
    /// Mirrors the prior art's `requiresAttention` predicate described in
    /// docs/design/protocol.md §2.4 ("`requiresAttention` is true for the
    /// two `waiting*` phases"), re-expressed against our four-value
    /// `SessionStage` algebra (§5.4).
    public var requiresAttention: Bool {
        switch self {
        case .awaitingApproval, .awaitingChoice:
            return true
        case .running, .completed:
            return false
        }
    }
}

extension SessionRecord {
    /// True when this record's stage is blocking on the user. Pure
    /// projection of `stage.requiresAttention` (docs/design/protocol.md
    /// §2.4 / §5.4).
    public var requiresAttention: Bool {
        stage.requiresAttention
    }
}

extension Sequence where Element == SessionRecord {
    /// Deterministic display ordering for a session list, per the
    /// attention-first projection borrowed in docs/design/protocol.md
    /// §2.4: records that `requiresAttention` sort ahead of the rest, and
    /// within each group the most recently updated record sorts first
    /// (`updatedAt` descending).
    ///
    /// A final tie-break on the composite identity string makes the order
    /// total and stable across equal timestamps, so the same ledger always
    /// projects to the same list (the determinism property required of any
    /// projection over the reducer, §5.5).
    public func attentionOrdered() -> [SessionRecord] {
        sorted { lhs, rhs in
            if lhs.requiresAttention != rhs.requiresAttention {
                // Attention-needing records first.
                return lhs.requiresAttention && !rhs.requiresAttention
            }
            if lhs.updatedAt != rhs.updatedAt {
                // More recent first.
                return lhs.updatedAt > rhs.updatedAt
            }
            // Total, stable tie-break.
            return lhs.id.stringValue < rhs.id.stringValue
        }
    }
}

extension SessionLedger {
    /// The ledger's records in deterministic display order
    /// (`attentionOrdered`). A read-only projection; does not mutate.
    public var orderedRecords: [SessionRecord] {
        records.values.attentionOrdered()
    }

    /// The subset of `orderedRecords` that currently needs the user — the
    /// "needs you" list the Companion surfaces first
    /// (docs/design/protocol.md §2.4).
    public var attentionRecords: [SessionRecord] {
        orderedRecords.filter(\.requiresAttention)
    }

    /// Ids of `completed` records last touched before `cutoff` — the
    /// reflective-grace reaper's eviction set (§5.4 ‡). A pure projection: the
    /// caller (the Mac's app-layer timer) supplies the clock-derived `cutoff`
    /// so the reducer/ledger stays clock-free (§5.5). A row that resumed leaves
    /// `completed` (and refreshes `updatedAt`), so it is excluded on two
    /// independent grounds.
    public func staleCompletedIDs(before cutoff: Date) -> [SessionIdentity] {
        records.values
            .filter { $0.stage == .completed && $0.updatedAt < cutoff }
            .map(\.id)
    }
}

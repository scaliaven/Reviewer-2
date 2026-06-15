#if os(iOS) && canImport(ActivityKit)
import Foundation
import ActivityKit
import ControlCore

/// Drives a single Control Tower Live Activity from the Companion's attention
/// list. Best-effort: starting an Activity needs `NSSupportsLiveActivities`
/// in the app Info.plist *and* a widget-extension target to render the lock
/// screen — that extension is the deferred integration step, so every call
/// here is wrapped so a missing extension or disabled Activities is a silent
/// no-op rather than a crash. The `ContentState` it pushes is a pure
/// projection of the top attention session (docs/design/pairing.md §5.5
/// path 3: the Activity is how a backgrounded Companion shows "needs you").
@MainActor
final class LiveActivityController {

    private var current: Activity<ControlActivityAttributes>?

    /// Reconcile the Activity with the current attention list: start/update
    /// one for the first attention session, or end it when nothing needs the
    /// user.
    func sync(attention: [SessionRecord], total: Int) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let top = attention.first else {
            end()
            return
        }
        let state = contentState(for: top, others: max(0, attention.count - 1))
        if let current {
            Task { await current.update(ActivityContent(state: state, staleDate: nil)) }
        } else {
            start(for: top, state: state)
        }
    }

    /// End any running Activity.
    func end() {
        guard let current else { return }
        self.current = nil
        Task { await current.end(nil, dismissalPolicy: .immediate) }
    }

    // MARK: - Helpers

    private func start(for record: SessionRecord, state: ControlActivityAttributes.ContentState) {
        let attributes = ControlActivityAttributes(
            sessionID: record.id.stringValue,
            title: record.title)
        do {
            current = try Activity.request(
                attributes: attributes,
                content: ActivityContent(state: state, staleDate: nil),
                pushType: nil)
        } catch {
            // No widget extension / Activities disabled — leave it unstarted.
            current = nil
        }
    }

    private func contentState(
        for record: SessionRecord,
        others: Int
    ) -> ControlActivityAttributes.ContentState {
        let phase: ControlActivityAttributes.ContentState.Phase
        switch record.stage {
        case .running: phase = .running
        case .awaitingApproval: phase = .awaitingApproval
        case .awaitingChoice: phase = .awaitingChoice
        case .completed: phase = .completed
        }
        let summary = record.pendingApproval?.summary
            ?? record.pendingChoice?.title
            ?? record.summary
        return ControlActivityAttributes.ContentState(
            phase: phase,
            pendingSummary: summary,
            primaryActionLabel: record.pendingApproval?.primaryLabel,
            additionalAttentionCount: others)
    }
}
#endif

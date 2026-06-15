import Foundation
import ControlCore

/// The scripted session set the demo loopback seeds into the Companion mirror
/// so the simulator shows a realistic "needs you" list straight away: a
/// couple of running sessions, one blocked on an approval, one blocked on a
/// multiple-choice question. Pure data — the events are fed through the same
/// `FrameLink`/reducer path real Host events use.
public enum DemoScenario {

    /// The host string the demo sessions are scoped under.
    public static let host = "alex-mbp"

    public static func sessionID(_ local: String) -> SessionIdentity {
        SessionIdentity(host: host, agent: .claudeCode, agentLocalID: local)
    }

    /// The ordered (event, timestamp) script. Timestamps are derived from
    /// `now` so the attention-first / most-recent ordering is sensible in the
    /// list. Feed each event as a Host→Companion frame in order.
    public static func script(now: Date) -> [(event: ControlEvent, at: Date)] {
        func ago(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(-seconds) }

        let refactor = sessionID("refactor-auth")
        let tests = sessionID("write-tests")
        let deploy = sessionID("deploy-staging")

        return [
            (.sessionStarted(SessionStartedPayload(
                sessionID: refactor, agent: .claudeCode,
                title: "refactor-auth",
                summary: "Splitting the session token store out of AuthManager",
                initialStage: .running)), ago(300)),

            (.sessionStarted(SessionStartedPayload(
                sessionID: tests, agent: .claudeCode,
                title: "write-tests",
                summary: "Adding coverage for the pairing handshake",
                initialStage: .running)), ago(240)),

            (.sessionStarted(SessionStartedPayload(
                sessionID: deploy, agent: .claudeCode,
                title: "deploy-staging",
                summary: "Preparing the staging rollout",
                initialStage: .running)), ago(180)),

            (.activityProgressed(ActivityPayload(
                sessionID: tests,
                summary: "Running ControlCoreTests… 148 passing",
                stage: .running)), ago(90)),

            (.approvalRequested(ApprovalRequestPayload(
                sessionID: refactor, approvalID: "ap-refactor-1",
                prompt: ApprovalPrompt(
                    title: "Run shell command",
                    summary: "wants to run `rm -rf .build/` to force a clean rebuild",
                    affectedPath: ".build/",
                    body: """
                    $ rm -rf .build/
                    cwd: ~/Desktop/vibe/control-tower

                    Removes all cached build artifacts (412 files, ~860 MB)
                    so the next `swift build` is a clean rebuild. This cannot
                    be undone, but only touches generated output under .build/.
                    """,
                    primaryLabel: "Allow once",
                    secondaryLabel: "Deny",
                    suggestions: ["Always allow `rm` in this project"]))), ago(60)),

            (.approvalRequested(ApprovalRequestPayload(
                sessionID: tests, approvalID: "ap-tests-1",
                prompt: ApprovalPrompt(
                    title: "Edit file",
                    summary: "wants to write changes to PairingClientTests.swift",
                    affectedPath: "Tests/ControlCoreTests/PairingClientTests.swift",
                    body: """
                    @@ -41,6 +41,14 @@ struct PairingClientTests {
                         #expect(established.side == .companion)
                     }

                    +    @Test
                    +    func rejectsMalformedPeerKey() async throws {
                    +        let http = MockPairingHTTP(claimed: .badPeerKey)
                    +        let client = PairingClient(http: http)
                    +        await #expect(throws: PairingError.malformedPeerKey) {
                    +            try await client.runCompanion(pairingCode: "000000")
                    +        }
                    +    }
                    """,
                    primaryLabel: "Allow once",
                    secondaryLabel: "Deny",
                    suggestions: ["Always allow edits under Tests/"]))), ago(45)),

            (.choiceRequested(ChoiceRequestPayload(
                sessionID: deploy, choiceID: "ch-deploy-1",
                prompt: ChoicePrompt(
                    title: "Which environment?",
                    summary: "Pick the target for this rollout",
                    options: ["staging", "staging-eu", "cancel"]))), ago(30)),
        ]
    }
}

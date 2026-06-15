import Foundation
import Testing
@testable import ControlCore

/// Coverage for the `<host>:<agent>:<agent_local_id>` composite identity
/// defined in docs/design/protocol.md §5.6.
@Suite("SessionIdentity parse & serialize")
struct SessionIdentityTests {

    @Test
    func parsesWellFormedComposite() throws {
        let parsed = try #require(
            SessionIdentity("alex-mbp:claude_code:c3a1e6e2-1234")
        )
        #expect(parsed.host == "alex-mbp")
        #expect(parsed.agent == .claudeCode)
        #expect(parsed.agentLocalID == "c3a1e6e2-1234")
    }

    @Test
    func roundTripsToCanonicalString() {
        let id = SessionIdentity(
            host: "alex-mbp",
            agent: .codex,
            agentLocalID: "ABCD"
        )
        #expect(id.stringValue == "alex-mbp:codex:ABCD")
    }

    @Test
    func tolerantOfColonsInAgentLocalID() throws {
        // Cursor uses two-part IDs like `conversation:generation`. Only
        // the first two colons are separators per §5.6.
        let parsed = try #require(
            SessionIdentity("alex-mbp:cursor:conv-1:gen-7")
        )
        #expect(parsed.host == "alex-mbp")
        #expect(parsed.agent == .cursor)
        #expect(parsed.agentLocalID == "conv-1:gen-7")
        #expect(parsed.stringValue == "alex-mbp:cursor:conv-1:gen-7")
    }

    @Test
    func rejectsEmptyHost() {
        #expect(SessionIdentity(":claude_code:id") == nil)
    }

    @Test
    func rejectsEmptyAgentLocalID() {
        #expect(SessionIdentity("host:claude_code:") == nil)
    }

    @Test
    func rejectsUnknownAgent() {
        #expect(SessionIdentity("host:not-a-real-agent:id") == nil)
    }

    @Test
    func rejectsTooFewComponents() {
        #expect(SessionIdentity("host:claude_code") == nil)
        #expect(SessionIdentity("just-host") == nil)
        #expect(SessionIdentity("") == nil)
    }

    @Test
    func codableRoundtripUsesSingleString() throws {
        let id = SessionIdentity(
            host: "alex-mbp",
            agent: .claudeCode,
            agentLocalID: "session-1"
        )
        let encoded = try JSONEncoder().encode(id)
        let raw = String(decoding: encoded, as: UTF8.self)
        // Single-value container: a bare quoted string.
        #expect(raw == "\"alex-mbp:claude_code:session-1\"")
        let decoded = try JSONDecoder().decode(SessionIdentity.self, from: encoded)
        #expect(decoded == id)
    }
}

import Foundation
import Testing
@testable import ControlCore

/// Coverage for the `ApprovalOutcome` snake_case wire form referenced
/// in docs/design/protocol.md §5.3 and exercised in spec/hooks.md §4.3.
@Suite("ApprovalOutcome wire form")
struct ApprovalOutcomeTests {

    @Test
    func encodesAllowOnce() throws {
        try expectRoundtrip(.allowOnce, expectedRaw: "\"allow_once\"")
    }

    @Test
    func encodesAllowAlways() throws {
        try expectRoundtrip(.allowAlways, expectedRaw: "\"allow_always\"")
    }

    @Test
    func encodesDeny() throws {
        try expectRoundtrip(.deny, expectedRaw: "\"deny\"")
    }

    @Test
    func encodesResolvedElsewhere() throws {
        try expectRoundtrip(.resolvedElsewhere, expectedRaw: "\"resolved_elsewhere\"")
    }

    @Test
    func rejectsUnknownRawValue() {
        let json = Data("\"allow_sometimes\"".utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(ApprovalOutcome.self, from: json)
        }
    }

    @Test
    func choiceSelectionEncodesAsTaggedUnion() throws {
        // selected
        let selectedJSON = try JSONEncoder().encode(ChoiceSelection.selected(2))
        let selectedString = String(decoding: selectedJSON, as: UTF8.self)
        #expect(selectedString.contains("\"kind\":\"selected\""))
        #expect(selectedString.contains("\"index\":2"))

        // resolved_elsewhere
        let resolvedJSON = try JSONEncoder().encode(ChoiceSelection.resolvedElsewhere)
        let resolvedString = String(decoding: resolvedJSON, as: UTF8.self)
        #expect(resolvedString.contains("\"kind\":\"resolved_elsewhere\""))
    }

    // MARK: - Helpers

    private func expectRoundtrip(
        _ outcome: ApprovalOutcome,
        expectedRaw: String,
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let data = try JSONEncoder().encode(outcome)
        let raw = String(decoding: data, as: UTF8.self)
        #expect(raw == expectedRaw, sourceLocation: sourceLocation)
        let decoded = try JSONDecoder().decode(ApprovalOutcome.self, from: data)
        #expect(decoded == outcome, sourceLocation: sourceLocation)
    }
}

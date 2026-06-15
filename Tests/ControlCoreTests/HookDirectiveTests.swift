import Foundation
import Testing
@testable import ControlCore

/// Tests `HookDirective.shape` — the normalized-decision → Claude-stdout
/// shaper the hook CLI uses. Mirrors the Python edge's `_shape_directive`
/// cases so both runtimes render a decision identically (docs/spec/hooks.md §4).
@Suite("Hook directive shaper")
struct HookDirectiveTests {

    @Test
    func permissionRequestAllowBecomesPattern3() {
        let out = HookDirective.shape(
            agentEvent: "PermissionRequest",
            body: .object(["behavior": .string("allow")]))
        #expect(out == .object([
            "hookSpecificOutput": .object([
                "hookEventName": .string("PermissionRequest"),
                "decision": .object(["behavior": .string("allow")]),
            ]),
        ]))
    }

    @Test
    func permissionRequestDenyCarriesReason() {
        let out = HookDirective.shape(
            agentEvent: "PermissionRequest",
            body: .object(["behavior": .string("deny"), "reason": .string("blocked")]))
        guard case let .object(obj)? = out,
              case let .object(wrapper)? = obj["hookSpecificOutput"],
              case let .object(decision)? = wrapper["decision"] else {
            Issue.record("unexpected shape"); return
        }
        #expect(decision["behavior"] == .string("deny"))
        #expect(decision["reason"] == .string("blocked"))
    }

    @Test
    func permissionRequestAllowCarriesUpdatedPermissions() {
        // "Allow & don't ask again" (Issue 3): the normalized allow body
        // carries `updatedPermissions`, which the shaper passes through into
        // the PermissionRequest decision (hooks.md §4.3 Pattern 3).
        let perms: JSONValue = .array([
            .object([
                "type": .string("setMode"),
                "mode": .string("acceptEdits"),
                "destination": .string("session"),
            ])
        ])
        let out = HookDirective.shape(
            agentEvent: "PermissionRequest",
            body: .object(["behavior": .string("allow"), "updatedPermissions": perms]))
        #expect(out == .object([
            "hookSpecificOutput": .object([
                "hookEventName": .string("PermissionRequest"),
                "decision": .object([
                    "behavior": .string("allow"),
                    "updatedPermissions": perms,
                ]),
            ]),
        ]))
    }

    @Test
    func preToolUseAllowBecomesPattern2() {
        let out = HookDirective.shape(
            agentEvent: "PreToolUse",
            body: .object(["behavior": .string("allow")]))
        #expect(out == .object([
            "hookSpecificOutput": .object([
                "hookEventName": .string("PreToolUse"),
                "permissionDecision": .string("allow"),
            ]),
        ]))
    }

    @Test
    func deferEmitsNothing() {
        #expect(HookDirective.shape(
            agentEvent: "PermissionRequest",
            body: .object(["directive": .string("defer")])) == nil)
    }

    @Test
    func preShapedWrapperForwardsVerbatim() {
        let wrapper: JSONValue = .object([
            "hookSpecificOutput": .object([
                "hookEventName": .string("PermissionRequest"),
                "decision": .object(["behavior": .string("allow")]),
            ]),
        ])
        #expect(HookDirective.shape(agentEvent: "PermissionRequest", body: wrapper) == wrapper)
    }

    @Test
    func mismatchedWrapperEventIsDropped() {
        let wrapper: JSONValue = .object([
            "hookSpecificOutput": .object([
                "hookEventName": .string("PreToolUse"),
                "decision": .object(["behavior": .string("allow")]),
            ]),
        ])
        #expect(HookDirective.shape(agentEvent: "PermissionRequest", body: wrapper) == nil)
    }

    @Test
    func unusableBodyFailsOpen() {
        #expect(HookDirective.shape(agentEvent: "PermissionRequest", body: .object(["x": .string("y")])) == nil)
        #expect(HookDirective.shape(agentEvent: "PermissionRequest", body: .string("nope")) == nil)
    }
}

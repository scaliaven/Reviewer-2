#if os(macOS)
import Foundation

/// Resolves the Mac's local hook socket path. The listener (`ControlMac`) and
/// the hook CLI (`ControlHookMac`) MUST agree, so both call this.
public enum MacSocketPath {
    /// `$CONTROL_TOWER_MAC_SOCKET` if set, else
    /// `~/.control-tower/mac-hooks.sock`.
    public static func resolve() -> String {
        if let override = ProcessInfo.processInfo.environment["CONTROL_TOWER_MAC_SOCKET"],
           !override.isEmpty {
            return override
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return home + "/.control-tower/mac-hooks.sock"
    }
}

/// Shapes the app's normalized directive into the exact stdout JSON Claude
/// Code expects (docs/spec/hooks.md §4). Byte-for-byte the same policy as the
/// Python edge's `_shape_directive`, so a directive resolved on the Mac and
/// one relayed from a remote render identically.
///
/// Input `body` is a `reply.agent_payload`: either already Claude-shaped
/// (forwarded verbatim) or the normalized decision the monitor emits
/// (`{"behavior": …}` / `{"directive": "defer"}`). Returns the JSON to print,
/// or `nil` meaning "emit nothing" — which makes Claude fall back to its own
/// behaviour (the fail-open path).
public enum HookDirective {

    public static func shape(agentEvent: String, body: JSONValue) -> JSONValue? {
        guard case let .object(obj) = body else { return nil }

        // Already a Claude-shaped wrapper — forward verbatim, but drop it if
        // its hookEventName disagrees with the inbound event (that would
        // confuse the agent).
        if obj["hookSpecificOutput"] != nil || obj["continue"] != nil || obj["decision"] != nil {
            if case let .object(wrapper)? = obj["hookSpecificOutput"],
               case let .string(named)? = wrapper["hookEventName"],
               named != agentEvent {
                return nil
            }
            return body
        }

        // Explicit "defer to the agent" — emit nothing.
        if case .string("defer")? = obj["directive"] { return nil }

        // Normalized decision body.
        if case let .string(behavior)? = obj["behavior"], behavior == "allow" || behavior == "deny" {
            if agentEvent == "PermissionRequest" {
                var decision: [String: JSONValue] = ["behavior": .string(behavior)]
                if let updated = obj["updatedInput"] { decision["updatedInput"] = updated }
                if let perms = obj["updatedPermissions"] { decision["updatedPermissions"] = perms }
                if let reason = obj["reason"] { decision["reason"] = reason }
                return .object([
                    "hookSpecificOutput": .object([
                        "hookEventName": .string("PermissionRequest"),
                        "decision": .object(decision),
                    ]),
                ])
            }
            // PreToolUse Pattern 2.
            var output: [String: JSONValue] = [
                "hookEventName": .string(agentEvent),
                "permissionDecision": .string(behavior),
            ]
            if case let .string(reason)? = obj["reason"] {
                output["permissionDecisionReason"] = .string(reason)
            }
            return .object(["hookSpecificOutput": .object(output)])
        }

        // No usable decision — fail open (emit nothing).
        return nil
    }
}
#endif

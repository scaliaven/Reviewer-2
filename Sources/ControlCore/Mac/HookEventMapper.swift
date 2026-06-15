#if os(macOS)
import Foundation

/// Maps one Claude Code hook delivery (`HookRequest`) onto a `ControlEvent`
/// the reducer understands. This is the agent-specific adapter the protocol
/// keeps at the edges (docs/design/protocol.md §5.3): the wire/reducer layer
/// stays agent-agnostic, and all knowledge of Claude's hook taxonomy +
/// payload shapes (docs/spec/hooks.md §2–§3) lives here.
///
/// Pure and platform-neutral so it is exercised by `swift test` on macOS;
/// the socket I/O that feeds it lives in `HookSocketListener`.
public enum HookEventMapper {

    /// The Claude hook events that block the agent for a decision
    /// (docs/spec/hooks.md §2; mirrors the Python shim's `ROUND_TRIP_EVENTS`).
    /// Everything else is fire-and-forget monitoring.
    public static let roundTripEvents: Set<String> = ["PermissionRequest"]

    /// The Claude tool that poses a multi-option question. It fires a
    /// `PermissionRequest` (a round-trip event), but it is NOT a yes/no
    /// permission — we surface it as a `choice` and never gate the agent on it
    /// (the listener replies "defer" immediately so Claude shows the question in
    /// its own UI). Shared so the mapper and the reply path can't disagree.
    public static let questionToolName = "AskUserQuestion"

    /// Whether a hook event expects a directive back (blocks the agent).
    public static func expectsReply(_ agentEvent: String) -> Bool {
        roundTripEvents.contains(agentEvent)
    }

    /// Translates a hook delivery into a `ControlEvent`, or `nil` for events
    /// we don't surface. `requestID` (the hook envelope id, unique per
    /// delivery) is used as the `approval_id` so the decision binds back to
    /// the exact in-flight approval (docs/design/protocol.md §5.8).
    public static func controlEvent(
        for request: HookRequest,
        requestID: String,
        at now: Date
    ) -> ControlEvent? {
        let id = request.sessionID
        let payload = request.agentPayload

        switch request.agentEvent {
        case "SessionStart":
            let source = payload["source"]?.stringValue
            let project = projectName(from: payload)
            return .sessionStarted(SessionStartedPayload(
                sessionID: id,
                agent: request.agent,
                title: sessionTitle(from: payload, fallbackID: id.agentLocalID),
                summary: project.map { "started in \($0)" }
                    ?? (source.map { "started (\($0))" } ?? "started"),
                initialStage: .running))

        case "PreToolUse", "PermissionRequest":
            let tool = payload["tool_name"]?.stringValue ?? "a tool"
            let input = payload["tool_input"]
            // A multi-option question (Claude's `AskUserQuestion` tool) is NOT a
            // yes/no permission — routing it through the approval card would show
            // Allow/Deny, which can't answer a "diverse options" question. Surface
            // it as a `choice` instead, so the island shows the real question +
            // its options and the user answers it where it lives (their terminal).
            // See docs/design/protocol.md §5.3 (`choice_requested`).
            if tool == questionToolName {
                return .choiceRequested(ChoiceRequestPayload(
                    sessionID: id,
                    choiceID: requestID,
                    prompt: questionPrompt(from: input)))
            }
            return .approvalRequested(ApprovalRequestPayload(
                sessionID: id,
                approvalID: requestID,
                prompt: ApprovalPrompt(
                    title: "Run \(tool)",
                    summary: toolSummary(tool: tool, input: input),
                    affectedPath: affectedPath(from: input),
                    body: toolBody(tool: tool, input: input),
                    primaryLabel: "Allow once",
                    secondaryLabel: "Deny")))

        case "PostToolUse", "PostToolUseFailure":
            let tool = payload["tool_name"]?.stringValue ?? "tool"
            let ok = request.agentEvent == "PostToolUse"
            return .activityProgressed(ActivityPayload(
                sessionID: id,
                summary: "\(tool) \(ok ? "finished" : "failed")",
                stage: .running))

        case "UserPromptSubmit":
            return .activityProgressed(ActivityPayload(
                sessionID: id, summary: "Prompt submitted", stage: .running))

        case "Notification":
            let message = payload["message"]?.stringValue ?? "Notification"
            return .activityProgressed(ActivityPayload(
                sessionID: id, summary: message, stage: .running))

        case "Stop", "SubagentStop", "StopFailure":
            return .sessionCompleted(SessionCompletedPayload(
                sessionID: id, summary: "Turn ended", kind: .turn))

        case "SessionEnd":
            return .sessionCompleted(SessionCompletedPayload(
                sessionID: id, summary: "Session ended", kind: .session))

        default:
            // Unknown / unsurfaced events (PreCompact, WorktreeCreate, …).
            return nil
        }
    }

    // MARK: - Question (AskUserQuestion) → choice prompt

    /// Build a `ChoicePrompt` from an `AskUserQuestion` tool input, whose shape
    /// is `{ questions: [{ question, header, options: [{label, …}], … }] }`
    /// (docs/spec/hooks.md §3). We surface the first question's text + option
    /// labels (the island is a glance surface, not a multi-question form);
    /// additional questions are noted but not expanded. Every field is
    /// best-effort with a safe fallback so a shape we haven't seen still yields a
    /// usable "Claude is asking…" prompt rather than crashing the mapping.
    static func questionPrompt(from input: JSONValue?) -> ChoicePrompt {
        let questions = arrayChildren(input?["questions"]) ?? []
        let first = questions.first
        let header = first?["header"]?.stringValue
        let question = first?["question"]?.stringValue
        let options = (arrayChildren(first?["options"]) ?? []).compactMap {
            $0["label"]?.stringValue ?? $0.stringValue
        }
        var summary = question ?? "Claude is asking a question"
        let extra = questions.count - 1
        if extra > 0 {
            summary += "  (+\(extra) more question\(extra == 1 ? "" : "s"))"
        }
        return ChoicePrompt(
            title: (header?.isEmpty == false) ? header! : "Question",
            summary: summary,
            options: options)
    }

    // MARK: - Payload summarisation helpers

    /// A one-line human summary of a tool call from its `tool_input`.
    /// Recognises the common shapes (Bash command, file path); falls back to
    /// the tool name.
    static func toolSummary(tool: String, input: JSONValue?) -> String {
        if let command = input?["command"]?.stringValue {
            return "`\(command)`"
        }
        if let path = input?["file_path"]?.stringValue {
            return "\(tool) \(path)"
        }
        if let url = input?["url"]?.stringValue {
            return "\(tool) \(url)"
        }
        return "wants to run \(tool)"
    }

    /// The filesystem path a tool call touches, when discernible.
    static func affectedPath(from input: JSONValue?) -> String? {
        input?["file_path"]?.stringValue
            ?? input?["path"]?.stringValue
            ?? input?["notebook_path"]?.stringValue
    }

    // MARK: - Session naming (Issue 1)

    /// A human-meaningful session title from the hook payload. Fallback chain
    /// (all fields documented in docs/spec/hooks.md §2–§3):
    ///   1. `session_title` — the existing/renamed title, when Claude supplies
    ///      one ("Optional, when applicable" on `SessionStart`). This is the
    ///      "renamed name" the user expects to see.
    ///   2. the `cwd` basename — the project folder (a common field present on
    ///      every event including `SessionStart`).
    ///   3. `fallbackID` — the raw agent-local id; never empty, last resort
    ///      (a bare id is acceptable when the session has no name).
    static func sessionTitle(from payload: JSONValue?, fallbackID: String) -> String {
        if let title = payload?["session_title"]?.stringValue, !title.isEmpty {
            return title
        }
        if let project = projectName(from: payload) {
            return project
        }
        return fallbackID
    }

    /// The project folder name (last path component of `cwd`), when present.
    /// `cwd` is a documented common field on every hook event
    /// (docs/spec/hooks.md §2) including `SessionStart`.
    static func projectName(from payload: JSONValue?) -> String? {
        guard let cwd = payload?["cwd"]?.stringValue, !cwd.isEmpty else { return nil }
        let name = (cwd as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }

    // MARK: - Expanded "what you're approving" body (Issue 4)

    // Display caps. The body is a glance-and-decide aid in a tiny notch
    // surface, never a full code viewer — a Write `content` or a large diff is
    // intentionally clipped (privacy + layout). The `tool_input` shapes are
    // Claude's documented tool inputs (docs/spec/hooks.md §3) — the same
    // command/file_path/old_string/new_string/content/url set the one-line
    // summary already relies on.
    static let bodyMaxLines = 20
    static let bodyMaxChars = 2_000
    static let bodyLineChars = 200
    static let bodyMaxEdits = 3

    /// A bounded, multi-line detail of a tool call for the expanded view, or
    /// `nil` when the one-line summary already says everything.
    static func toolBody(tool: String, input: JSONValue?) -> String? {
        guard let input else { return nil }
        var lines: [String] = []

        if let command = input["command"]?.stringValue {            // Bash
            if let desc = input["description"]?.stringValue, !desc.isEmpty {
                lines.append("# \(desc)")
            }
            lines.append(contentsOf: splitLines(command))
        } else if let edits = arrayChildren(input["edits"]) {        // MultiEdit
            if let path = input["file_path"]?.stringValue { lines.append(path) }
            for (i, edit) in edits.prefix(bodyMaxEdits).enumerated() {
                if i > 0 { lines.append("") }
                lines.append(contentsOf: diffLines(
                    old: edit["old_string"]?.stringValue,
                    new: edit["new_string"]?.stringValue))
            }
            let extra = edits.count - min(edits.count, bodyMaxEdits)
            if extra > 0 { lines.append("… (+\(extra) more edits)") }
        } else if input["old_string"] != nil || input["new_string"] != nil {  // Edit
            if let path = input["file_path"]?.stringValue { lines.append(path) }
            lines.append(contentsOf: diffLines(
                old: input["old_string"]?.stringValue,
                new: input["new_string"]?.stringValue))
        } else if let content = (input["content"] ?? input["new_source"])?.stringValue {  // Write / NotebookEdit
            if let path = (input["file_path"] ?? input["notebook_path"])?.stringValue {
                lines.append(path)
            }
            lines.append(contentsOf: splitLines(content).map { "+ \($0)" })
        } else if let url = input["url"]?.stringValue {              // WebFetch
            lines.append(url)
            if let prompt = input["prompt"]?.stringValue { lines.append(prompt) }
        } else if let query = input["query"]?.stringValue {          // WebSearch
            lines.append(query)
        } else if let fields = input.objectValue {                   // Read, Glob, Grep, …
            // Generic fallback so EVERY tool has expandable detail — not just
            // the shapes above. Renders the tool_input's scalar fields as
            // `key: value` lines (e.g. Read's file_path/offset/limit), so the
            // user always sees exactly what they're approving.
            for key in fields.keys.sorted() {
                if let value = fields[key] { lines.append("\(key): \(compactValue(value))") }
            }
        }

        return clamp(lines)
    }

    /// A short one-line rendering of a `tool_input` value for the generic body.
    private static func compactValue(_ value: JSONValue) -> String {
        switch value {
        case .string(let s): return s
        case .integer(let i): return String(i)
        case .number(let n): return String(n)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        case .array(let a): return "[\(a.count) item\(a.count == 1 ? "" : "s")]"
        case .object(let o): return "{\(o.count) field\(o.count == 1 ? "" : "s")}"
        }
    }

    /// Split on newlines, keeping empty lines so blank lines in a diff/command
    /// survive (and a no-trailing-newline final line is kept).
    private static func splitLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// `- old` / `+ new` lines for an edit; blank halves skipped.
    private static func diffLines(old: String?, new: String?) -> [String] {
        var out: [String] = []
        if let old, !old.isEmpty { out += splitLines(old).map { "- \($0)" } }
        if let new, !new.isEmpty { out += splitLines(new).map { "+ \($0)" } }
        return out
    }

    /// Children of a `.array` JSONValue, else nil.
    private static func arrayChildren(_ value: JSONValue?) -> [JSONValue]? {
        if case let .array(items)? = value { return items }
        return nil
    }

    /// Apply the per-line, line-count, and total-char caps.
    private static func clamp(_ lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        var clipped = lines.prefix(bodyMaxLines).map { line -> String in
            line.count > bodyLineChars ? String(line.prefix(bodyLineChars)) + "…" : line
        }
        if lines.count > bodyMaxLines {
            clipped.append("… (+\(lines.count - bodyMaxLines) more lines)")
        }
        var text = clipped.joined(separator: "\n")
        if text.count > bodyMaxChars { text = String(text.prefix(bodyMaxChars)) + "…" }
        return text.isEmpty ? nil : text
    }
}
#endif

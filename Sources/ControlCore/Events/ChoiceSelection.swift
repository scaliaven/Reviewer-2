import Foundation

/// User's response to a `choice_requested` event: either a specific option
/// index (zero-based into `ChoicePrompt.options`) or "handled elsewhere".
///
/// Implements the selection enum named in
/// docs/design/protocol.md §5.3.
public enum ChoiceSelection: Codable, Sendable, Equatable {
    case selected(Int)
    case resolvedElsewhere

    // MARK: Codable
    //
    // Wire form:
    //   { "kind": "selected", "index": 0 }
    //   { "kind": "resolved_elsewhere" }

    private enum CodingKeys: String, CodingKey {
        case kind
        case index
    }

    private enum Kind: String, Codable {
        case selected
        case resolvedElsewhere = "resolved_elsewhere"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        switch kind {
        case .selected:
            let index = try container.decode(Int.self, forKey: .index)
            self = .selected(index)
        case .resolvedElsewhere:
            self = .resolvedElsewhere
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .selected(let index):
            try container.encode(Kind.selected, forKey: .kind)
            try container.encode(index, forKey: .index)
        case .resolvedElsewhere:
            try container.encode(Kind.resolvedElsewhere, forKey: .kind)
        }
    }
}

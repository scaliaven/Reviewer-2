#if os(macOS)
import Foundation

/// Small read-only accessors over `JSONValue` so adapter glue (the hook
/// mapper, agent payload inspection) can pull fields without re-deriving the
/// pattern match each time. Read-only on purpose — nothing here mutates the
/// opaque payload; the wire layer still treats it as an inspect-only blob
/// (docs/design/protocol.md §5.2.1).
extension JSONValue {

    /// The child value for `key` when this is an object, else `nil`.
    public subscript(_ key: String) -> JSONValue? {
        if case let .object(dict) = self { return dict[key] }
        return nil
    }

    /// The underlying string when this is a `.string`, else `nil`.
    public var stringValue: String? {
        if case let .string(value) = self { return value }
        return nil
    }

    /// The underlying object map when this is an `.object`, else `nil`.
    public var objectValue: [String: JSONValue]? {
        if case let .object(value) = self { return value }
        return nil
    }
}
#endif

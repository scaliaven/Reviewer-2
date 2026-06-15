#if os(macOS)
import Foundation
import Security

/// User-controlled nudge settings. **Default OFF** (invariant #1: monitor, never
/// gate — this is strictly opt-in). Persisted as a JSON blob in the macOS
/// Keychain via `MacKeychainStore`, because the ntfy topic / webhook URL is a
/// bearer secret and does not belong in `UserDefaults`.
public struct NudgeConfig: Codable, Sendable, Equatable {
    public enum Provider: String, Codable, Sendable { case ntfy, webhook }

    /// Master switch. No stored config ⇒ `.disabled` ⇒ the hook is a no-op.
    public var enabled: Bool
    public var provider: Provider
    public var ntfyBaseURL: String          // default https://ntfy.sh (or a self-hosted instance)
    public var ntfyTopic: String?           // long random, proposed on first enable
    public var webhookURL: String?
    public var webhookHeaders: [String: String]

    /// Optional, **user-authored** alias shown in the nudge (e.g. "work laptop").
    /// Default nil = content-free. The app must NOT auto-fill this from the
    /// machine hostname or any session identity (see `NudgeSignal`).
    public var sessionAlias: String?

    public init(
        enabled: Bool, provider: Provider, ntfyBaseURL: String,
        ntfyTopic: String?, webhookURL: String?, webhookHeaders: [String: String],
        sessionAlias: String?
    ) {
        self.enabled = enabled
        self.provider = provider
        self.ntfyBaseURL = ntfyBaseURL
        self.ntfyTopic = ntfyTopic
        self.webhookURL = webhookURL
        self.webhookHeaders = webhookHeaders
        self.sessionAlias = sessionAlias
    }

    public static let disabled = NudgeConfig(
        enabled: false, provider: .ntfy, ntfyBaseURL: "https://ntfy.sh",
        ntfyTopic: nil, webhookURL: nil, webhookHeaders: [:], sessionAlias: nil)

    private static let keychainAccount = "nudge.config"

    /// Loads config from the Keychain; absent/corrupt ⇒ `.disabled` (no-op).
    public static func load() -> NudgeConfig {
        guard let data = MacKeychainStore.get(account: keychainAccount),
              let cfg = try? JSONDecoder().decode(NudgeConfig.self, from: data)
        else { return .disabled }
        return cfg
    }

    @discardableResult
    public func save() -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        return MacKeychainStore.set(data, account: Self.keychainAccount) == errSecSuccess
    }

    /// Builds the live notifier, or nil when disabled / unconfigured ⇒ no-op.
    public func makeNotifier() -> NudgeNotifier? {
        guard enabled else { return nil }
        switch provider {
        case .ntfy:
            guard let topic = ntfyTopic, !topic.isEmpty,
                  let base = URL(string: ntfyBaseURL) else { return nil }
            return NtfyNudgeNotifier(baseURL: base, topic: topic)
        case .webhook:
            guard let raw = webhookURL, let url = URL(string: raw) else { return nil }
            return WebhookNudgeNotifier(endpoint: url, headers: webhookHeaders)
        }
    }

    /// A long random ntfy topic (a bearer secret). Drawn from
    /// `SystemRandomNumberGenerator` — a CSPRNG on Apple platforms — so the
    /// secret's strength cannot silently regress if a seeded RNG is injected
    /// elsewhere. 18 base62 chars ≈ 107 bits. Never log the result.
    public static func randomTopic() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var rng = SystemRandomNumberGenerator()
        let suffix = (0..<18).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &rng)] }
        return "ct-" + String(suffix)
    }
}
#endif

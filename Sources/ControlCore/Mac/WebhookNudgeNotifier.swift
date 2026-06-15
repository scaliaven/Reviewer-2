#if os(macOS)
import Foundation

/// Shared, short-timeout, ephemeral session so a hung sink cannot keep a socket
/// alive for long or pile up tasks. The 200 ms fail-open budget (invariant #1)
/// binds the *hook CLI / drain*, NOT this POST — the nudge is fully detached, so
/// this timeout governs only socket cleanup, not agent latency.
/// `waitsForConnectivity = false` makes "internet down" an immediate no-op
/// (invariant #5).
private let nudgeSession: URLSession = {
    let cfg = URLSessionConfiguration.ephemeral
    cfg.timeoutIntervalForRequest = 3
    cfg.timeoutIntervalForResource = 5
    cfg.waitsForConnectivity = false
    return URLSession(configuration: cfg)
}()

private func is2xx(_ response: URLResponse?) -> Bool {
    guard let http = response as? HTTPURLResponse else { return false }
    return (200..<300).contains(http.statusCode)
}

/// Default provider. Publishes a content-free nudge to `https://<host>/<topic>`
/// (ntfy.sh by default; the identical client works against a self-hosted ntfy).
///
/// The topic name is a **bearer secret** — anyone who knows it can publish and
/// subscribe — so it is never logged and is stored only in the Keychain
/// (`NudgeConfig`). Privacy rests on (a) a long random topic and (b) the nudge
/// being content-free; the paranoid can self-host or use ntfy's E2E topics.
public struct NtfyNudgeNotifier: NudgeNotifier {
    let baseURL: URL          // e.g. https://ntfy.sh
    let topic: String         // long random, e.g. ct-9xK2p7QrZ4Wm

    public init(baseURL: URL = URL(string: "https://ntfy.sh")!, topic: String) {
        self.baseURL = baseURL
        self.topic = topic
    }

    @discardableResult
    public func nudge(_ signal: NudgeSignal) async -> Bool {
        guard let url = URL(string: topic, relativeTo: baseURL) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("high", forHTTPHeaderField: "Priority")
        req.setValue("warning", forHTTPHeaderField: "Tags")
        // Title/body are generic + plaintext-free. The label, if present, is a
        // user-authored alias (never a hostname or path).
        req.setValue(signal.label.map { "Reviewer 2 — \($0)" } ?? "Reviewer 2",
                     forHTTPHeaderField: "Title")
        req.httpBody = Data(signal.body.utf8)
        // Fail-open: swallow EVERYTHING; never log url/topic. Return a 2xx hint
        // for the coordinator's backoff only.
        guard let (_, resp) = try? await nudgeSession.data(for: req) else { return false }
        return is2xx(resp)
    }
}

/// Generic escape hatch: POST a neutral content-free JSON body to a user-supplied
/// endpoint with optional headers. Covers ntfy-on-a-custom-host, Gotify, Apprise,
/// Pushcut, and any sink that accepts a plain JSON `{title, body, event_class}`.
///
/// PHASE-2: per-provider templating. Telegram wants `{chat_id, text}` and Discord
/// wants `{content}`; the neutral shape below will 4xx for those until named
/// presets are added (tracked in `docs/design/notify-nudge.md` §11). The §9
/// "covers Telegram/Discord" claim is therefore scoped to ntfy + generic-JSON
/// sinks for now.
public struct WebhookNudgeNotifier: NudgeNotifier {
    let endpoint: URL
    let headers: [String: String]

    public init(endpoint: URL, headers: [String: String] = [:]) {
        self.endpoint = endpoint
        self.headers = headers
    }

    @discardableResult
    public func nudge(_ signal: NudgeSignal) async -> Bool {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let payload: [String: Any] = [
            "title": signal.label ?? "Reviewer 2",
            "body": signal.body,
            "event_class": Int(signal.eventClass),
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        guard let (_, resp) = try? await nudgeSession.data(for: req) else { return false }
        return is2xx(resp)
    }
}
#endif

import Foundation

/// The production `PairingHTTP` adapter: maps the typed `PairingRequest` /
/// `PairingResponse` values to the relay's `/pair/*` JSON routes over
/// `URLSession`. Shared by both the Mac Host (`ControlMac` / `ControlIsland`)
/// and the iPhone Companion (`ControlPhone`) — the mapping is identical on both
/// sides, so it lives here in `ControlCore` (Foundation-only, no platform
/// guard) rather than being cloned per platform.
///
/// All protocol/handshake logic stays in `PairingClient`; this only carries one
/// request to one response.
public final class URLSessionPairingHTTP: PairingHTTP, @unchecked Sendable {
    private let baseURL: URL
    private let session: URLSession

    public init(baseURL: URL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    public func send(_ request: PairingRequest) async throws -> PairingResponse {
        switch request {
        case let .open(hostPublicKey):
            return try await post(
                path: "/pair/open",
                body: ["host_pubkey": hostPublicKey],
                map200: { json in
                    .opened(
                        roomID: json.string("room_id"),
                        pairingCode: json.string("pairing_code"),
                        expiresAt: json.string("expires_at"),
                        hostPollToken: json.string("host_poll_token")
                    )
                }
            )

        case let .claim(pairingCode, companionPublicKey):
            return try await post(
                path: "/pair/claim",
                body: [
                    "pairing_code": pairingCode,
                    "companion_pubkey": companionPublicKey,
                ],
                map200: { json in
                    .claimed(
                        roomID: json.string("room_id"),
                        hostPublicKey: json.string("host_pubkey")
                    )
                }
            )

        case let .poll(roomID, hostPollToken):
            var components = URLComponents(url: baseURL.appending(path: "/pair/poll"), resolvingAgainstBaseURL: false)
            components?.queryItems = [URLQueryItem(name: "room_id", value: roomID)]
            guard let url = components?.url else { return .failure(.other("bad_url")) }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("Bearer \(hostPollToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return .failure(.other("bad_http_response")) }
            switch http.statusCode {
            case 200:
                guard let json = asObject(data) else { return .failure(.other("bad_json")) }
                return .companionJoined(companionPublicKey: json.string("companion_pubkey"))
            case 202:
                return .awaitingClaim
            default:
                return .failure(mapFailure(from: data, status: http.statusCode))
            }

        case let .confirm(roomID, side, fpHash):
            var req = URLRequest(url: baseURL.appending(path: "/pair/confirm"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: [
                "room_id": roomID,
                "side": side.rawValue,
                "fp_hash": fpHash,
            ])
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return .failure(.other("bad_http_response")) }
            switch http.statusCode {
            case 200:
                guard let json = asObject(data) else { return .failure(.other("bad_json")) }
                return .confirmed(pairingID: json.string("pairing_id"), token: json.string("token"))
            case 202:
                return .awaitingPeer
            default:
                return .failure(mapFailure(from: data, status: http.statusCode))
            }
        }
    }

    private func post(
        path: String,
        body: [String: String],
        map200: ([String: Any]) -> PairingResponse
    ) async throws -> PairingResponse {
        var req = URLRequest(url: baseURL.appending(path: path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { return .failure(.other("bad_http_response")) }
        if http.statusCode == 200 {
            guard let json = asObject(data) else { return .failure(.other("bad_json")) }
            return map200(json)
        }
        return .failure(mapFailure(from: data, status: http.statusCode))
    }

    private func asObject(_ data: Data) -> [String: Any]? {
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              let obj = raw as? [String: Any]
        else { return nil }
        return obj
    }

    private func mapFailure(from data: Data, status: Int) -> PairingFailure {
        let errorString = asObject(data)?["error"] as? String
        switch errorString {
        case "bad_code": return .badCode
        case "code_already_used", "code_expired", "unknown_or_expired_code": return .codeUsedOrExpired
        case "rate_limited": return .rateLimited
        case "forbidden", "pairing_revoked": return .forbidden
        case "fingerprint_mismatch": return .fingerprintMismatch
        case let some?: return .other(some)
        case nil:
            if status == 401 { return .badCode }
            if status == 403 { return .forbidden }
            if status == 410 { return .codeUsedOrExpired }
            if status == 429 { return .rateLimited }
            return .other("http_\(status)")
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String {
        self[key] as? String ?? ""
    }
}

#if os(macOS)
import Foundation
import Network

/// Bonjour-advertised LAN HTTP server that lets a Companion run the six-digit
/// pairing handshake against this Mac with **no relay and no internet**
/// (docs/design/pairing.md §5.5 path 1 / the local-first invariant #5 in the
/// README "Hard invariants").
///
/// The handshake (pairing.md §5.2) is four HTTP routes — `/pair/open`,
/// `/pair/claim`, `/pair/poll`, `/pair/confirm` — which the Cloudflare relay
/// normally serves (relay/src/pairRoom.ts). This type serves those exact four
/// routes itself over the LAN, so the iPhone's `URLSessionPairingHTTP` can point
/// its `baseURL` at `http://<this-mac>.local:<port>/` (discovered via Bonjour)
/// and drive an *identical* handshake state machine, byte-for-byte, against a
/// local `PairingRoom` instead of the Hub. All protocol/state logic lives in
/// `PairingRoom` (the local mirror of the relay's room reducer); this type is a
/// pure HTTP shim:
///
///   1. accept a TCP connection,
///   2. parse exactly one HTTP/1.1 request,
///   3. decode it into a `PairingRequest`,
///   4. `await room.handle(request)`,
///   5. encode the `PairingResponse` back as an HTTP/1.1 response,
///   6. send `Connection: close` and cancel the connection.
///
/// One request per connection keeps the parser trivial — `URLSession` opens a
/// fresh TCP connection per request anyway, so there is nothing to gain from
/// keep-alive here. The listener stays up across connections so the Companion
/// can run `open → poll… → confirm` (Host side) or `claim → confirm…`
/// (Companion side) as a sequence of independent requests.
///
/// Wire compatibility is the whole point: the status codes and JSON field names
/// emitted here MUST round-trip through `URLSessionPairingHTTP` (the Companion's
/// production adapter). The mapping below cites that adapter's parser inline.
///
/// Thread safety: this is an `actor`, so all mutable state is isolated.
/// Network.framework callbacks fire on a private serial queue and hop back onto
/// the actor via `Task { await self?… }` (the same pattern as
/// `LANSocketServer`).
public actor LANPairingServer {

    /// Bonjour service type for the pairing surface. **Deliberately DISTINCT**
    /// from `LANSocketServer.serviceType` (`_control-tower._tcp`): that one is
    /// the post-pairing frame transport advertised under the room id, this one
    /// is the *pre-pairing* HTTP handshake advertised under the Mac's host name
    /// (the Companion has no room id yet, so it browses by host/name).
    public static let serviceType = "_control-tower-pair._tcp"

    /// The Bonjour service name. Defaults to the Mac's host name so a user can
    /// recognise "MyMacBook" in the Companion's discovery list before any room
    /// exists.
    private let serviceName: String

    /// When `true` (production) the listener registers a Bonjour service so the
    /// Companion's `NWBrowser` can find this Mac. When `false` the listener is a
    /// plain TCP socket with no mDNS registration — used by tests that connect
    /// directly to `127.0.0.1:<port>` (mDNS is not reliably available under CI
    /// sandboxes). Mirrors `LANSocketServer`'s `advertiseBonjour` flag.
    private let advertiseBonjour: Bool

    /// The local pairing-room reducer (mirror of relay/src/pairRoom.ts). Every
    /// decoded `PairingRequest` is handed to `room.handle(_:)`; this server adds
    /// no protocol logic of its own.
    private let room: PairingRoom

    /// A dedicated serial queue for Network.framework callbacks. Deliberately
    /// NOT `.main`: the listener must work both inside the AppKit app (where a
    /// main run loop exists) and under `swift test` (where it does not), and a
    /// private queue is serviced in both. Same rationale as `LANSocketServer`.
    private let queue = DispatchQueue(label: "control-tower.lan-pairing-server")

    private var listener: NWListener?
    private var isRunning = false

    /// Connections currently being served, keyed by identity. Tracked so `stop()`
    /// can cancel in-flight legs (each is one-shot and normally self-cancels, but
    /// a peer that stalls mid-request would otherwise linger). Added when a
    /// connection starts being served, removed when its serve task finishes.
    private var liveConnections: [ObjectIdentifier: NWConnection] = [:]

    /// Wall-clock budget for reading + answering ONE request. The four handshake
    /// requests are a few hundred bytes and complete in milliseconds, so a peer
    /// that hasn't finished sending within this window is a stall (slow-loris or
    /// a half-open client): the connection is cancelled, which unblocks the
    /// parked receive so the leg drops instead of pinning a task forever.
    private static let requestTimeout: TimeInterval = 10

    /// The port the listener bound to, once it reaches `.ready`. Exposed so a
    /// caller (and tests) can connect directly by port without relying on
    /// Bonjour/mDNS discovery, which is environment-dependent.
    private var boundPort: UInt16?
    private var portWaiters: [CheckedContinuation<UInt16?, Never>] = []

    /// Hard cap on bytes buffered per connection (header + body). A request that
    /// exceeds this is dropped — the four handshake bodies are a few hundred
    /// bytes at most, so 64 KB is generous headroom while still bounding the
    /// memory a malformed/hostile client can pin.
    private static let maxRequestBytes = 64 * 1024

    /// - Parameters:
    ///   - room: the local `PairingRoom` reducer this server exposes.
    ///   - serviceName: the Bonjour service name (default: the Mac's host name).
    ///   - advertiseBonjour: register an mDNS service (default `true`); pass
    ///     `false` in tests to bind a plain loopback socket.
    public init(
        room: PairingRoom,
        serviceName: String = ProcessInfo.processInfo.hostName,
        advertiseBonjour: Bool = true
    ) {
        self.room = room
        self.serviceName = serviceName
        self.advertiseBonjour = advertiseBonjour
    }

    // MARK: - Start / stop

    /// Starts the listener and begins accepting handshake connections.
    /// Idempotent: a second `start` while already running is a no-op.
    ///
    /// - Throws: `NWError`-wrapped failures if the listener cannot be created.
    public func start() throws {
        guard !isRunning else { return }
        isRunning = true
        do {
            try beginListening()
        } catch {
            // Don't leave the actor wedged (isRunning == true, no listener):
            // reset so a later `start` can retry and `port()` callers don't hang
            // waiting for a port that will never bind. Mirrors LANSocketServer.
            isRunning = false
            listener = nil
            resumePortWaiters(with: nil)
            throw error
        }
    }

    /// Stops the listener and cancels every in-flight connection, so a stalled
    /// request can't outlive the server.
    public func stop() {
        isRunning = false
        listener?.cancel()
        listener = nil
        for connection in liveConnections.values { connection.cancel() }
        liveConnections.removeAll()
        // Unblock anyone awaiting the port — it will never arrive now.
        resumePortWaiters(with: boundPort)
    }

    /// Awaits the bound TCP port, returning `nil` if the listener fails or is
    /// stopped before binding. Returns immediately if already bound. Used by
    /// tests to connect to `127.0.0.1:<port>` without mDNS.
    public func port() async -> UInt16? {
        if let boundPort { return boundPort }
        if !isRunning && listener == nil { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            portWaiters.append(continuation)
        }
    }

    // MARK: - Listen / accept

    private func beginListening() throws {
        let listener = try NWListener(using: .tcp)
        if advertiseBonjour {
            listener.service = NWListener.Service(name: serviceName, type: Self.serviceType)
        }
        listener.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleListenerState(state) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { await self?.accept(connection) }
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            // `port` is populated once the listener is ready.
            if let rawPort = listener?.port?.rawValue {
                boundPort = rawPort
                resumePortWaiters(with: rawPort)
            }
        case .failed:
            // Listener-level failure: nobody will ever bind. Unblock port
            // waiters and tear the listener down so a later `start` can retry.
            resumePortWaiters(with: nil)
            isRunning = false
            listener?.cancel()
            listener = nil
        case .cancelled:
            resumePortWaiters(with: nil)
        case .setup, .waiting:
            break
        @unknown default:
            break
        }
    }

    /// Accepts a freshly-arrived connection. Unlike `LANSocketServer` (which
    /// keeps a single long-lived companion link), each pairing connection is
    /// one-shot: we read one request, answer it, and cancel. Multiple sequential
    /// connections are accepted concurrently — there is no shared per-connection
    /// state, so they don't interfere.
    private func accept(_ connection: NWConnection) {
        guard isRunning else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Task { await self?.serveOneRequest(on: connection) }
            case .failed, .cancelled:
                // Nothing to clean up — the serve task owns teardown.
                break
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: - Serve one HTTP request/response

    /// Reads exactly one HTTP/1.1 request from `connection`, dispatches it to
    /// `room.handle(_:)`, writes the HTTP response, and cancels the connection.
    /// Any error (read failure, oversized request, unparseable head) cancels
    /// *this* connection only and never touches the listener.
    private func serveOneRequest(on connection: NWConnection) async {
        let key = ObjectIdentifier(connection)
        liveConnections[key] = connection
        // Arm a wall-clock deadline: a stalled read (slow-loris, half-open peer)
        // would otherwise park `receiveChunk` forever. Cancelling the connection
        // when the deadline fires unblocks that receive so the leg drops cleanly.
        let deadline = Task {
            try? await Task.sleep(nanoseconds: UInt64(Self.requestTimeout * 1_000_000_000))
            if !Task.isCancelled { connection.cancel() }
        }
        defer {
            deadline.cancel()
            liveConnections[key] = nil
        }

        do {
            let request = try await readRequest(on: connection)
            let response: HTTPResponse
            if let pairingRequest = request.pairingRequest {
                let pairingResponse = await room.handle(pairingRequest)
                response = Self.encode(pairingResponse)
            } else if request.isKnownRoute {
                // Known method+path but unparseable / wrong-shaped body → 400
                // bad_body, matching the relay's per-route body validation.
                response = HTTPResponse(status: 400, statusText: "Bad Request", json: ["error": "bad_body"])
            } else {
                // Truly unknown method+path → 404, like the relay's default arm
                // (pairRoom.ts fetch()).
                response = HTTPResponse(status: 404, statusText: "Not Found", json: ["error": "unknown_route"])
            }
            try await send(response, on: connection)
        } catch {
            // Read/parse/send failure (or the deadline cancelled us mid-read):
            // drop just this leg. The listener stays up so the Companion can
            // retry on a fresh connection.
        }
        connection.cancel()
    }

    // MARK: - HTTP request parsing

    /// A parsed HTTP request reduced to what the four pairing routes need.
    private struct ParsedRequest {
        let method: String
        /// Path WITHOUT the query string, e.g. `/pair/poll`.
        let path: String
        /// Decoded query items (only `/pair/poll?room_id=…` uses these).
        let query: [String: String]
        /// Case-insensitively-keyed headers (lowercased names).
        let headers: [String: String]
        let body: Data

        /// The bearer token from `Authorization: Bearer <token>`, if present.
        var bearer: String? {
            guard let value = headers["authorization"] else { return nil }
            // Strip a leading "Bearer " (any case) — same shape the relay's
            // `auth.replace(/^[Bb]earer\s+/, "")` accepts (pairRoom.ts).
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()
            if lower.hasPrefix("bearer ") {
                return String(trimmed.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespaces)
            }
            return trimmed
        }

        /// Whether the method+path matches one of the four handshake routes,
        /// regardless of body validity. Lets the server answer a *known* route
        /// carrying a bad body with `400 bad_body` (the relay's shape) rather
        /// than conflating it with a `404` for a genuinely unknown route.
        var isKnownRoute: Bool {
            switch (method, path) {
            case ("POST", "/pair/open"), ("POST", "/pair/claim"),
                 ("GET", "/pair/poll"), ("POST", "/pair/confirm"):
                return true
            default:
                return false
            }
        }

        /// Maps this request onto a `PairingRequest`, or `nil` for an unknown
        /// route / malformed body. The body shapes are exactly those
        /// `URLSessionPairingHTTP.send(_:)` emits.
        var pairingRequest: PairingRequest? {
            switch (method, path) {
            case ("POST", "/pair/open"):
                // body {"host_pubkey": S}
                guard let json = jsonObject, let hostPubkey = json["host_pubkey"] as? String else { return nil }
                return .open(hostPublicKey: hostPubkey)

            case ("POST", "/pair/claim"):
                // body {"pairing_code": C, "companion_pubkey": K}
                guard let json = jsonObject,
                      let code = json["pairing_code"] as? String,
                      let companionPubkey = json["companion_pubkey"] as? String
                else { return nil }
                return .claim(pairingCode: code, companionPublicKey: companionPubkey)

            case ("GET", "/pair/poll"):
                // ?room_id=R with header "Authorization: Bearer T"; no body.
                guard let roomID = query["room_id"], let token = bearer else { return nil }
                return .poll(roomID: roomID, hostPollToken: token)

            case ("POST", "/pair/confirm"):
                // body {"room_id": R, "side": S, "fp_hash": F}
                guard let json = jsonObject,
                      let roomID = json["room_id"] as? String,
                      let sideRaw = json["side"] as? String,
                      let side = PairingSide(rawValue: sideRaw),
                      let fpHash = json["fp_hash"] as? String
                else { return nil }
                return .confirm(roomID: roomID, side: side, fpHash: fpHash)

            default:
                return nil
            }
        }

        /// The body parsed as a JSON object via `JSONSerialization`, or `nil`.
        private var jsonObject: [String: Any]? {
            guard !body.isEmpty,
                  let raw = try? JSONSerialization.jsonObject(with: body),
                  let obj = raw as? [String: Any]
            else { return nil }
            return obj
        }
    }

    /// Errors internal to request reading. Each just cancels the one connection.
    private enum RequestError: Error {
        /// The peer closed before a full header block arrived.
        case connectionClosed
        /// Header + body exceeded `maxRequestBytes`.
        case tooLarge
        /// The request line / headers could not be parsed.
        case malformed
    }

    /// Reads bytes until the `CRLF CRLF` header terminator, parses the request
    /// line and headers, then reads exactly `Content-Length` more body bytes.
    private func readRequest(on connection: NWConnection) async throws -> ParsedRequest {
        let headerSeparator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // "\r\n\r\n"
        var buffer = Data()

        // 1. Accumulate until we see the end of the header block. Rescan only the
        //    tail near the newly appended bytes (the 4-byte separator can straddle
        //    a chunk boundary by at most 3 bytes), not the whole buffer each time
        //    — so a byte-at-a-time dribble stays O(n) instead of O(n^2).
        var headerEnd: Int?
        while headerEnd == nil {
            if buffer.count > Self.maxRequestBytes { throw RequestError.tooLarge }
            let priorCount = buffer.count
            let chunk = try await receiveChunk(on: connection)
            buffer.append(chunk)
            let from = max(0, priorCount - (headerSeparator.count - 1))
            if let range = buffer.range(of: headerSeparator, in: from..<buffer.count) {
                headerEnd = range.lowerBound
            }
        }
        guard let headerBlockEnd = headerEnd else { throw RequestError.malformed }

        // 2. Parse the head (everything before CRLF CRLF). HTTP heads are
        //    ASCII/Latin-1; decode leniently so a stray byte doesn't abort us.
        let headData = buffer.prefix(headerBlockEnd)
        guard let headString = String(data: headData, encoding: .utf8)
                ?? String(data: headData, encoding: .isoLatin1)
        else { throw RequestError.malformed }
        let (method, path, query, headers) = try Self.parseHead(headString)

        // 3. Read exactly Content-Length more body bytes. GET /pair/poll has no
        //    body (Content-Length absent or 0).
        let bodyStart = headerBlockEnd + headerSeparator.count
        let contentLength = headers["content-length"].flatMap { Int($0) } ?? 0
        if contentLength < 0 || bodyStart + contentLength > Self.maxRequestBytes {
            throw RequestError.tooLarge
        }
        var body = buffer.suffix(from: bodyStart)
        while body.count < contentLength {
            let chunk = try await receiveChunk(on: connection)
            body.append(chunk)
            if body.count > Self.maxRequestBytes { throw RequestError.tooLarge }
        }
        // Trim any bytes belonging to a (nonexistent, since we close) next
        // request; defensively cap to the declared length.
        let exactBody = Data(body.prefix(contentLength))

        return ParsedRequest(method: method, path: path, query: query, headers: headers, body: exactBody)
    }

    /// Parses the request line + header lines from the head string.
    /// - Returns: `(method, path, query, headers)` where header names are
    ///   lowercased for case-insensitive lookup.
    private static func parseHead(
        _ head: String
    ) throws -> (method: String, path: String, query: [String: String], headers: [String: String]) {
        // Split on CRLF; tolerate a bare LF just in case.
        let lines = head.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first else { throw RequestError.malformed }

        // "METHOD PATH HTTP/1.1"
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { throw RequestError.malformed }
        let method = String(parts[0])
        let rawTarget = String(parts[1])

        // Split path and query string.
        let path: String
        var query: [String: String] = [:]
        if let qIndex = rawTarget.firstIndex(of: "?") {
            path = String(rawTarget[rawTarget.startIndex..<qIndex])
            let queryString = String(rawTarget[rawTarget.index(after: qIndex)...])
            for pair in queryString.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let nameSub = kv.first else { continue }
                let name = String(nameSub).removingPercentEncoding ?? String(nameSub)
                let value = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
                query[name] = value
            }
        } else {
            path = rawTarget
        }

        // Header lines: "Name: value"; lowercase the name for case-insensitive
        // lookup (HTTP header names are case-insensitive, RFC 7230).
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        return (method, path, query, headers)
    }

    /// Receives one chunk from the connection, throwing on EOF/error. Mirrors
    /// `LANSocketServer.receiveChunk`.
    private func receiveChunk(on connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete {
                    continuation.resume(throwing: RequestError.connectionClosed)
                } else {
                    continuation.resume(throwing: RequestError.connectionClosed)
                }
            }
        }
    }

    // MARK: - HTTP response encoding

    /// A fully-formed HTTP response: status + JSON body.
    private struct HTTPResponse {
        let status: Int
        let statusText: String
        let json: [String: Any]
    }

    /// Maps a `PairingResponse` to its HTTP status + JSON body. The status codes
    /// and JSON keys here MUST be what `URLSessionPairingHTTP.send(_:)` parses
    /// back (cited per case), and the `error` strings MUST match that adapter's
    /// `mapFailure(from:status:)` switch.
    private static func encode(_ response: PairingResponse) -> HTTPResponse {
        switch response {
        case let .opened(roomID, pairingCode, expiresAt, hostPollToken):
            // 200 → URLSessionPairingHTTP map200 reads these four keys.
            return HTTPResponse(status: 200, statusText: "OK", json: [
                "room_id": roomID,
                "pairing_code": pairingCode,
                "expires_at": expiresAt,
                "host_poll_token": hostPollToken,
            ])

        case let .claimed(roomID, hostPublicKey):
            // 200 → map200 reads room_id + host_pubkey.
            return HTTPResponse(status: 200, statusText: "OK", json: [
                "room_id": roomID,
                "host_pubkey": hostPublicKey,
            ])

        case .awaitingClaim:
            // 202 → poll adapter maps any 202 to .awaitingClaim. Body is
            // informational only (relay sends {status:"awaiting_claim"}).
            return HTTPResponse(status: 202, statusText: "Accepted", json: ["status": "awaiting_claim"])

        case let .companionJoined(companionPublicKey):
            // 200 → poll adapter reads companion_pubkey.
            return HTTPResponse(status: 200, statusText: "OK", json: [
                "companion_pubkey": companionPublicKey,
            ])

        case .awaitingPeer:
            // 202 → confirm adapter maps any 202 to .awaitingPeer.
            return HTTPResponse(status: 202, statusText: "Accepted", json: ["status": "awaiting_peer"])

        case let .confirmed(pairingID, token):
            // 200 → confirm adapter reads pairing_id + token.
            return HTTPResponse(status: 200, statusText: "OK", json: [
                "pairing_id": pairingID,
                "token": token,
            ])

        case let .failure(failure):
            return encodeFailure(failure)
        }
    }

    /// Maps a `PairingFailure` to (status, error-string). The status+string pair
    /// must land on the matching `PairingFailure` after a round-trip through
    /// `URLSessionPairingHTTP.mapFailure(from:status:)`.
    private static func encodeFailure(_ failure: PairingFailure) -> HTTPResponse {
        switch failure {
        case .badCode:
            // 401 + "bad_code" → .badCode.
            return HTTPResponse(status: 401, statusText: "Unauthorized", json: ["error": "bad_code"])
        case .codeUsedOrExpired:
            // 410 + "code_expired" → .codeUsedOrExpired (also matched on 410).
            return HTTPResponse(status: 410, statusText: "Gone", json: ["error": "code_expired"])
        case .rateLimited:
            // 429 + "rate_limited" → .rateLimited.
            return HTTPResponse(status: 429, statusText: "Too Many Requests", json: ["error": "rate_limited"])
        case .forbidden:
            // 403 + "forbidden" → .forbidden.
            return HTTPResponse(status: 403, statusText: "Forbidden", json: ["error": "forbidden"])
        case .fingerprintMismatch:
            // 409 + "fingerprint_mismatch" → .fingerprintMismatch.
            return HTTPResponse(status: 409, statusText: "Conflict", json: ["error": "fingerprint_mismatch"])
        case let .other(message):
            // The error STRING is what URLSessionPairingHTTP.mapFailure keys on
            // first, so any of these round-trips to .other(message) regardless of
            // status. We still mirror the relay's REAL status per error string so
            // that a (hypothetical) body-less failure maps sensibly via the
            // adapter's status-only fallback (pairRoom.ts: 404 room_not_found,
            // 409 claim/fp/room-exists conflicts, 400 for malformed inputs).
            let status: Int
            switch message {
            case "room_not_found":
                status = 404
            case "claim_not_completed", "fp_hash_mismatch_with_prior", "room_already_exists":
                status = 409
            default:
                status = 400   // bad_host_pubkey / bad_companion_pubkey / bad_pairing_code / bad_fp_hash / unknown
            }
            return HTTPResponse(status: status, statusText: statusText(status), json: ["error": message])
        }
    }

    /// Reason phrase for the status codes this server emits.
    private static func statusText(_ status: Int) -> String {
        switch status {
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 409: return "Conflict"
        default: return "Error"
        }
    }

    /// Serialises and writes an `HTTPResponse` as HTTP/1.1, then completes. The
    /// caller cancels the connection afterwards (`Connection: close` semantics).
    private func send(_ response: HTTPResponse, on connection: NWConnection) async throws {
        // JSON body. Fall back to an empty object if serialization somehow fails
        // (it won't for our String-only dictionaries) so we still send a valid
        // framed response rather than hanging the client.
        let bodyData = (try? JSONSerialization.data(withJSONObject: response.json)) ?? Data("{}".utf8)

        var head = "HTTP/1.1 \(response.status) \(response.statusText)\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(bodyData.count)\r\n"
        head += "Connection: close\r\n"
        head += "\r\n"

        var wire = Data(head.utf8)
        wire.append(bodyData)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(
                content: wire,
                contentContext: .defaultMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            )
        }
    }

    // MARK: - Port-waiter plumbing

    private func resumePortWaiters(with port: UInt16?) {
        let waiters = portWaiters
        portWaiters = []
        for waiter in waiters { waiter.resume(returning: port) }
    }
}
#endif

#if os(macOS)
import Foundation

/// The Host's leg of a Hub (Cloudflare relay) room — the off-LAN counterpart to
/// `LANSocketServer`. It carries the SAME opaque `FrameCodec` wire bytes the LAN
/// leg does; the relay reads only wire byte 0 (event_class) for routing and never
/// decrypts (invariant #4). `K_pair` is never sent — sealing happens in
/// `HostLANBridge` before a frame reaches this client.
///
/// Abstracted behind `HubFrameTransport` so `HostLANBridge` can be driven by an
/// in-memory loopback in tests (no real socket), matching the repo's headless
/// protocol-test style.
public protocol HubFrameTransport: Sendable {
    /// Opens the websocket and starts the receive loop. `onFrame` is invoked for
    /// every inbound binary frame (companion→host); `onClose` fires once when the
    /// socket drops so the caller can schedule a reconnect.
    func connect(
        onFrame: @escaping @Sendable (Data) async -> Void,
        onClose: @escaping @Sendable (String) async -> Void
    ) async throws
    /// Sends one sealed binary frame (host→companion) over the socket.
    func send(frame: Data) async throws
    /// Cancels the receive loop and closes the socket. Idempotent.
    func disconnect() async
}

/// Minimal Host-side websocket client for a paired Hub room. A near-verbatim
/// mirror of the iPhone `HubSocketClient` (`Sources/ControlPhone/Networking`),
/// which uses nothing iOS-only — kept as a separate macOS type so the shipping
/// iPhone transport isn't touched by this change.
///
// TODO: unify with the ControlPhone `HubSocketClient` by promoting one shared
// implementation into `ControlCore` (no `#if`); the signatures are identical so
// that is a rename. Kept separate here to avoid changing the iPhone build.
public actor HostHubSocketClient: HubFrameTransport {
    private let baseURL: URL
    private let roomID: UUID
    private let token: String
    private let session: URLSession

    private var task: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?

    public init(baseURL: URL, roomID: UUID, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.roomID = roomID
        self.token = token
        self.session = session
    }

    public func connect(
        onFrame: @escaping @Sendable (Data) async -> Void,
        onClose: @escaping @Sendable (String) async -> Void
    ) async throws {
        let url = try socketURL()
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let task = session.webSocketTask(with: request)
        self.task = task
        task.resume()

        receiveTask = Task { [weak task] in
            guard let task else { return }
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    switch message {
                    case let .data(data):
                        await onFrame(data)
                    case .string:
                        // The Host never expects text frames at this layer — RESUME/
                        // RESET ride as sealed *binary* control frames (event_class
                        // 0x01), not JSON text.
                        continue
                    @unknown default:
                        continue
                    }
                } catch {
                    await onClose("connection closed")
                    break
                }
            }
        }
    }

    public func send(frame: Data) async throws {
        guard let task else { return }
        try await task.send(.data(frame))
    }

    public func disconnect() {
        receiveTask?.cancel()
        receiveTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
    }

    /// Builds `wss://<base>/room/<room_id>/socket` — the live-traffic route in
    /// `relay/src/worker.ts`. Mirrors the iPhone client's mapping (https→wss,
    /// http→ws, trailing slash stripped, query cleared).
    private func socketURL() throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "ws", "wss": break
        default: throw URLError(.badURL)
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = "\(basePath)/room/\(roomID.uuidString)/socket"
        components.query = nil
        guard let url = components.url else { throw URLError(.badURL) }
        return url
    }
}
#endif

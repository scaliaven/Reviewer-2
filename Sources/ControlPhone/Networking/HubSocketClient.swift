#if os(iOS)
import Foundation

/// Minimal websocket client for a paired Hub room.
///
/// It sends/receives opaque encrypted frames (`FrameCodec` wire bytes). JSON
/// control text frames are ignored at this layer.
public actor HubSocketClient {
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
        onClose: @escaping @Sendable (String) async -> Void = { _ in }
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

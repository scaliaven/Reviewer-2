#if os(iOS)
import Foundation
import Network
import ControlCore

/// Bonjour-discovered LAN transport for the iPhone companion.
///
/// Discovers a Mac advertising `_control-tower._tcp` on the local Wi-Fi
/// network, connects via TCP, and exchanges `FrameCodec` frames wrapped in
/// `FrameStream` length-prefix framing (§5.5 path 1: LAN direct, relay
/// bypassed).
///
/// Thread safety: this is an `actor` so all state is isolated.
public actor LANSocketClient {

    public static let serviceType = "_control-tower._tcp"

    private let roomID: UUID
    private let serviceName: String

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var streamDecoder = FrameStream.Decoder()
    private var receiveTask: Task<Void, Never>?
    private var isRunning = false
    private var isStopping = false

    private var onConnect: (() async -> Void)?
    private var onFrame: ((Data) async -> Void)?
    private var onClose: ((String) async -> Void)?

    public init(roomID: UUID) {
        self.roomID = roomID
        self.serviceName = roomID.uuidString
    }

    // MARK: - Start / stop

    public func start(
        onConnect: @escaping @Sendable () async -> Void,
        onFrame: @escaping @Sendable (Data) async -> Void,
        onClose: @escaping @Sendable (String) async -> Void
    ) {
        guard !isRunning else { return }
        isRunning = true
        isStopping = false
        self.onConnect = onConnect
        self.onFrame = onFrame
        self.onClose = onClose
        beginBrowsing()
    }

    public func stop() {
        isStopping = true
        isRunning = false
        browser?.cancel()
        browser = nil
        connection?.cancel()
        connection = nil
        receiveTask?.cancel()
        receiveTask = nil
        onConnect = nil
        onFrame = nil
        onClose = nil
    }

    // MARK: - Send

    public func send(frame: Data) async {
        guard let connection, connection.state == .ready else { return }
        let wire = FrameStream.encode(frame)
        // Surface a send failure directly rather than waiting for the read loop
        // to notice the broken pipe — fireClose tears the leg down so the
        // transport selector can fail over (e.g. LAN → Hub).
        connection.send(
            content: wire,
            contentContext: .defaultMessage,
            isComplete: false,
            completion: .contentProcessed { [weak self] error in
                guard let error else { return }
                Task { await self?.fireClose("LAN send error: \(error.localizedDescription)") }
            }
        )
    }

    // MARK: - Browse

    private func beginBrowsing() {
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: Self.serviceType, domain: "local."),
            using: .tcp
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { await self?.handleBrowseResults(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { await self?.fireClose("LAN browse failed: \(error.localizedDescription)") }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        guard isRunning, connection == nil else { return }
        for result in results {
            if case let .service(name, _, _, _) = result.endpoint,
               name == serviceName {
                connect(to: result.endpoint)
                return
            }
        }
    }

    // MARK: - Connect

    private func connect(to endpoint: NWEndpoint) {
        let connection = NWConnection(to: endpoint, using: .tcp)
        connection.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleConnectionState(state) }
        }
        self.connection = connection
        connection.start(queue: .main)
    }

    private func handleConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            Task { await onConnect?() }
            beginReceiveLoop()
        case .failed(let error):
            connection = nil
            fireClose("LAN connection failed: \(error.localizedDescription)")
        case .cancelled:
            connection = nil
            // Only fire onClose if this wasn't an intentional stop().
            if !isStopping {
                fireClose("LAN connection lost")
            }
        case .waiting, .preparing, .setup:
            break
        @unknown default:
            break
        }
    }

    // MARK: - Receive loop

    private func beginReceiveLoop() {
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, await self.receiveAndDispatch() else { return }
            }
        }
    }

    /// Receives one chunk on the actor, decodes any whole frames it
    /// completes, and dispatches them. Returns `false` when the loop should
    /// stop (connection gone, receive error, or decode error).
    private func receiveAndDispatch() async -> Bool {
        guard let connection, connection.state == .ready else { return false }
        let chunk: Data
        do {
            chunk = try await receiveChunk(on: connection)
        } catch {
            fireClose("LAN receive error: \(error.localizedDescription)")
            return false
        }
        do {
            let frames = try streamDecoder.feed(chunk)
            for frame in frames {
                await onFrame?(frame)
            }
        } catch {
            fireClose("LAN frame decode error: \(error.localizedDescription)")
            return false
        }
        return true
    }

    private func receiveChunk(on connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: URLError(.networkConnectionLost))
                }
            }
        }
    }

    private func fireClose(_ reason: String) {
        isRunning = false
        isStopping = false
        connection?.cancel()
        connection = nil
        receiveTask?.cancel()
        receiveTask = nil
        Task { await onClose?(reason) }
    }
}
#endif

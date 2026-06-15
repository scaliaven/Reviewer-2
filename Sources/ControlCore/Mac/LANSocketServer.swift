#if os(macOS)
import Foundation
import Network

/// Bonjour-advertised LAN transport for the Mac Host — the host-side mirror of
/// the iPhone companion's `LANSocketClient`.
///
/// Listens on a TCP port, advertises `_control-tower._tcp` under the room id so
/// the paired companion's `NWBrowser` finds exactly this Mac, accepts the
/// inbound connection, and exchanges `FrameCodec` frames wrapped in
/// `FrameStream` length-prefix framing (docs/design/pairing.md §5.5 path 1:
/// LAN direct, relay bypassed entirely).
///
/// This type is a pure transport: it never opens, inspects, or alters the
/// sealed frame bytes — that is `FrameLink`'s job (see `HostLANBridge`). It
/// only re-imposes message boundaries on the byte stream and surfaces whole
/// frames to its `onFrame` callback. Symmetry with `LANSocketClient` is
/// deliberate: the same service type, the same room-id service name, the same
/// `FrameStream` framing, so the two ends interoperate byte-for-byte.
///
/// Thread safety: this is an `actor`, so all state is isolated.
public actor LANSocketServer {

    /// Bonjour service type — MUST match `LANSocketClient.serviceType` so the
    /// companion's browser discovers this Host (pairing.md §5.5).
    public static let serviceType = "_control-tower._tcp"

    private let roomID: UUID
    private let serviceName: String
    private let advertiseBonjour: Bool

    /// A dedicated serial queue for Network.framework callbacks. Deliberately
    /// NOT `.main`: the listener must work both inside the AppKit app (where a
    /// main run loop exists) and under `swift test` (where it does not), and a
    /// private queue is serviced in both.
    private let queue = DispatchQueue(label: "control-tower.lan-server")

    private var listener: NWListener?
    /// The single active companion connection. A fresh connection (e.g. the
    /// companion reconnecting after a network blip) supersedes the previous
    /// one — latest companion wins.
    private var connection: NWConnection?
    private var streamDecoder = FrameStream.Decoder()
    private var receiveTask: Task<Void, Never>?
    private var isRunning = false
    private var isStopping = false

    /// The port the listener bound to, once it reaches `.ready`. Exposed so a
    /// caller (and tests) can connect directly by port without relying on
    /// Bonjour/mDNS discovery, which is environment-dependent.
    private var boundPort: UInt16?
    private var portWaiters: [CheckedContinuation<UInt16?, Never>] = []

    private var onConnect: (() async -> Void)?
    private var onFrame: ((Data) async -> Void)?
    private var onClose: ((String) async -> Void)?

    /// - Parameters:
    ///   - roomID: the pairing's room id; advertised as the Bonjour service
    ///     name so the companion connects to the right Host.
    ///   - advertiseBonjour: when `true` (production) the listener registers a
    ///     `_control-tower._tcp` Bonjour service so the companion can discover
    ///     it. When `false` the listener is a plain TCP socket with no mDNS
    ///     registration — used by tests that connect directly by port (mDNS is
    ///     not reliably available under CI sandboxes).
    public init(roomID: UUID, advertiseBonjour: Bool = true) {
        self.roomID = roomID
        self.serviceName = roomID.uuidString
        self.advertiseBonjour = advertiseBonjour
    }

    // MARK: - Start / stop

    /// Starts the listener and begins accepting the companion connection.
    /// Idempotent: a second `start` while already running is a no-op.
    ///
    /// - Throws: `NWError`-wrapped failures if the listener cannot be created.
    public func start(
        onConnect: @escaping @Sendable () async -> Void,
        onFrame: @escaping @Sendable (Data) async -> Void,
        onClose: @escaping @Sendable (String) async -> Void
    ) throws {
        guard !isRunning else { return }
        isRunning = true
        isStopping = false
        self.onConnect = onConnect
        self.onFrame = onFrame
        self.onClose = onClose
        do {
            try beginListening()
        } catch {
            // Don't leave the actor wedged (isRunning == true, no listener):
            // reset so a later `start` can retry and `port()` callers don't
            // hang waiting for a port that will never bind.
            isRunning = false
            listener = nil
            resumePortWaiters(with: nil)
            throw error
        }
    }

    public func stop() {
        isStopping = true
        isRunning = false
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
        receiveTask?.cancel()
        receiveTask = nil
        onConnect = nil
        onFrame = nil
        onClose = nil
        // Unblock anyone awaiting the port — it will never arrive now.
        resumePortWaiters(with: boundPort)
    }

    /// Awaits the bound TCP port, returning `nil` if the listener fails or is
    /// stopped before binding. Returns immediately if already bound.
    public func port() async -> UInt16? {
        if let boundPort { return boundPort }
        if !isRunning && listener == nil { return nil }
        return await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            portWaiters.append(continuation)
        }
    }

    // MARK: - Send

    /// Wraps `frame` in its length prefix and writes it to the active
    /// connection. A send error tears the leg down (so the Host's transport
    /// selector can fail over) rather than waiting for the read loop to notice.
    public func send(frame: Data) {
        guard let connection, connection.state == .ready else { return }
        let wire = FrameStream.encode(frame)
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
            Task { await self?.adopt(connection) }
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
        case .failed(let error):
            resumePortWaiters(with: nil)
            fireClose("LAN listener failed: \(error.localizedDescription)")
        case .cancelled:
            resumePortWaiters(with: nil)
        case .setup, .waiting:
            break
        @unknown default:
            break
        }
    }

    /// Adopts a freshly-accepted connection as the active companion link,
    /// replacing (and cancelling) any previous one.
    private func adopt(_ connection: NWConnection) {
        guard isRunning else { connection.cancel(); return }
        // A new companion connection supersedes the previous one.
        self.connection?.cancel()
        receiveTask?.cancel()
        receiveTask = nil
        streamDecoder = FrameStream.Decoder()
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            Task { await self?.handleConnectionState(state, connection) }
        }
        connection.start(queue: queue)
    }

    private func handleConnectionState(_ state: NWConnection.State, _ connection: NWConnection) {
        // Ignore state callbacks from a connection we've already replaced.
        guard connection === self.connection else { return }
        switch state {
        case .ready:
            Task { await onConnect?() }
            beginReceiveLoop()
        case .failed(let error):
            self.connection = nil
            fireConnectionClosed("LAN connection failed: \(error.localizedDescription)")
        case .cancelled:
            self.connection = nil
            if !isStopping {
                fireConnectionClosed("LAN connection lost")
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

    /// Receives one chunk, decodes any whole frames it completes, and
    /// dispatches them. Returns `false` when the loop should stop (connection
    /// gone, receive error, or unrecoverable decode error).
    private func receiveAndDispatch() async -> Bool {
        guard let connection, connection.state == .ready else { return false }
        let chunk: Data
        do {
            chunk = try await receiveChunk(on: connection)
        } catch {
            // Only tear down if THIS is still the active connection. A reconnect
            // (`adopt`) cancels the old connection, which resumes this parked
            // receive with an error — but `self.connection` is already the new
            // one, so an unconditional teardown would cancel the freshly-adopted
            // peer. Guard on identity (mirrors `handleConnectionState`).
            if connection === self.connection {
                fireConnectionClosed("LAN receive error: \(error.localizedDescription)")
            }
            return false
        }
        // A newer connection was adopted while we were parked — this loop is
        // stale; stop without touching the current connection or its decoder.
        guard connection === self.connection else { return false }
        do {
            let frames = try streamDecoder.feed(chunk)
            for frame in frames {
                await onFrame?(frame)
            }
        } catch {
            // A bad length prefix means the stream can't resync — drop the leg.
            if connection === self.connection {
                fireConnectionClosed("LAN frame decode error: \(error.localizedDescription)")
            }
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

    // MARK: - Teardown helpers

    /// Tears down the *connection* (companion dropped) while keeping the
    /// listener up so the companion can reconnect. Fires `onClose` once.
    private func fireConnectionClosed(_ reason: String) {
        connection?.cancel()
        connection = nil
        receiveTask?.cancel()
        receiveTask = nil
        streamDecoder = FrameStream.Decoder()
        let onClose = self.onClose
        Task { await onClose?(reason) }
    }

    /// Tears down the *whole server* (a listener-level failure). Fires
    /// `onClose` once and stops accepting.
    private func fireClose(_ reason: String) {
        isRunning = false
        connection?.cancel()
        connection = nil
        listener?.cancel()
        listener = nil
        receiveTask?.cancel()
        receiveTask = nil
        let onClose = self.onClose
        Task { await onClose?(reason) }
    }

    private func resumePortWaiters(with port: UInt16?) {
        let waiters = portWaiters
        portWaiters = []
        for waiter in waiters { waiter.resume(returning: port) }
    }
}
#endif

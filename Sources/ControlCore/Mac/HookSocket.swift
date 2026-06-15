#if os(macOS)
import Foundation
import Darwin

/// The Mac's local Unix-domain-socket endpoint: a `HookSocketListener`
/// (server) that the hook CLI connects to, and a `HookSocketClient` the CLI
/// uses. This is the macOS sibling of the Python edge daemon's local loopback
/// (`controlbridge.daemon` / `controlbridge.hook`) — same shape: bind a 0600
/// socket in a 0700 dir, greet, read one request envelope, hand it to a
/// handler, reply, close. Fail-open everywhere (invariant #1): an unreachable
/// listener or a malformed frame never blocks or crashes the agent.
///
/// Guarded `#if os(macOS)` — this is the Mac Host's job; the iOS build of
/// ControlCore excludes it.

// One-time process-wide SIGPIPE ignore. Writing to a socket whose peer
// closed first otherwise raises SIGPIPE and kills the process; `SO_NOSIGPIPE`
// covers each fd, and this is the belt-and-suspenders backstop so a broken
// pipe always surfaces as an `EPIPE` write error instead. Swift guarantees
// lazy global initialisation runs exactly once, thread-safely.
private let installSIGPIPEIgnore: Void = {
    signal(SIGPIPE, SIG_IGN)
}()

// MARK: - Low-level helpers

enum UnixSocket {

    /// Builds a `sockaddr_un` for `path`, or `nil` if the path is too long
    /// for `sun_path`.
    static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)   // 104 on macOS
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { tuplePtr in
            tuplePtr.withMemoryRebound(to: UInt8.self, capacity: capacity) { dst in
                for (i, byte) in bytes.enumerated() { dst[i] = byte }
                dst[bytes.count] = 0
            }
        }
        return addr
    }

    static let addressLen = socklen_t(MemoryLayout<sockaddr_un>.size)

    /// Writes all of `data` to `fd`, looping over short writes. Returns
    /// `false` on any error.
    @discardableResult
    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base + sent, data.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    /// Reads one `\n`-delimited frame (without the newline). Returns `nil` on
    /// EOF / error / receive-timeout before a newline arrives, or if the
    /// frame exceeds `maxBytes` (a desync guard).
    ///
    /// Single-shot: any bytes past the first newline are discarded. Safe only
    /// when exactly one frame is expected on the fd (e.g. the listener reading
    /// one request). A reader that consumes *multiple* frames from the same fd
    /// must use `FrameReader`, which preserves the leftover bytes.
    static func readFrame(_ fd: Int32, maxBytes: Int = 1 << 20) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 4096) }
            if n <= 0 { return nil }
            buffer.append(contentsOf: chunk[0..<n])
            if let idx = buffer.firstIndex(of: 0x0A) {
                return buffer.subdata(in: buffer.startIndex..<idx)
            }
            if buffer.count > maxBytes { return nil }
        }
    }

    /// A stateful `\n`-delimited frame reader that **retains** bytes left after
    /// a newline for the next call. This matters when several frames arrive in
    /// one `read()`: e.g. the listener writes its greeting and then the reply
    /// back-to-back, and the OS hands the client `greeting\nreply\n` in a
    /// single read. A single-shot reader would return the greeting and drop the
    /// reply (then hit EOF) — a timing-dependent lost reply. This keeps the
    /// remainder buffered so every frame is returned in order.
    final class FrameReader {
        private let fd: Int32
        private var buffer = Data()
        private var chunk = [UInt8](repeating: 0, count: 4096)

        init(fd: Int32) { self.fd = fd }

        /// Next frame (without the newline), or `nil` on EOF / error /
        /// receive-timeout before a newline, or if one frame exceeds `maxBytes`.
        func next(maxBytes: Int = 1 << 20) -> Data? {
            while true {
                if let idx = buffer.firstIndex(of: 0x0A) {
                    let frame = buffer.subdata(in: buffer.startIndex..<idx)
                    buffer.removeSubrange(buffer.startIndex...idx)
                    return frame
                }
                let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, 4096) }
                if n <= 0 { return nil }
                buffer.append(contentsOf: chunk[0..<n])
                if buffer.count > maxBytes { return nil }
            }
        }
    }

    /// Disables `SIGPIPE` for `fd` (`SO_NOSIGPIPE`), so writing to a peer that
    /// closed first returns `EPIPE` (a clean `writeAll` failure) instead of
    /// killing the process. Essential for fire-and-forget hooks: the client
    /// closes right after writing, so the listener's greeting write can race a
    /// closed socket.
    static func setNoSigPipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Sets a receive timeout on `fd` (`SO_RCVTIMEO`).
    static func setReceiveTimeout(_ fd: Int32, seconds: Double) {
        var tv = timeval(
            tv_sec: Int(seconds),
            tv_usec: __darwin_suseconds_t((seconds - Double(Int(seconds))) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
}

// MARK: - Listener (server)

/// A local hook listener. `serve` binds and runs the accept loop until
/// `stop()`, dispatching each connection to a background thread so a parked
/// round-trip approval never freezes other hooks (mirrors the edge daemon's
/// thread-per-connection serve loop).
public final class HookSocketListener: @unchecked Sendable {

    public enum ListenerError: Error, Equatable {
        case socketFailed(Int32)
        case bindFailed(Int32)
        case listenFailed(Int32)
        case pathTooLong
    }

    public static let defaultGreeting = HookGreeting(
        schemaVersion: HookEnvelope.currentSchemaVersion,
        server: "control-tower-mac",
        capabilities: ["events", "approval-round-trip"])

    /// Seconds the per-connection read waits for the request frame.
    public static let readRequestTimeout: Double = 5.0
    private static let listenBacklog: Int32 = 16

    private let socketPath: String
    private let greeting: HookGreeting
    private var listenFD: Int32 = -1
    private let stopped = ManagedAtomicFlag()

    public init(socketPath: String, greeting: HookGreeting = HookSocketListener.defaultGreeting) {
        self.socketPath = socketPath
        self.greeting = greeting
    }

    /// Signals the accept loop to exit and closes the listen socket so a
    /// parked `accept` returns.
    public func stop() {
        stopped.set()
        if listenFD >= 0 {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
            listenFD = -1
        }
    }

    /// Binds the socket and runs the accept loop. Blocks the caller until
    /// `stop()`. `onReady` fires once bound (tests use it to unblock).
    ///
    /// `handle` maps a received request envelope to an optional reply
    /// envelope. It may be invoked concurrently from connection threads — the
    /// caller is responsible for serialising any shared state it mutates.
    public func serve(
        onReady: (@Sendable () -> Void)? = nil,
        handle: @escaping @Sendable (HookEnvelope) -> HookEnvelope?
    ) throws {
        _ = installSIGPIPEIgnore
        try bind()
        onReady?()
        while !stopped.isSet {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if stopped.isSet { break }
                continue
            }
            UnixSocket.setNoSigPipe(clientFD)
            let greeting = self.greeting
            Thread.detachNewThread { [greeting] in
                HookSocketListener.handleConnection(clientFD, greeting: greeting, handle: handle)
            }
        }
    }

    private func bind() throws {
        let parent = (socketPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(
            atPath: parent, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ListenerError.socketFailed(errno) }
        guard var addr = UnixSocket.address(socketPath) else {
            Darwin.close(fd); throw ListenerError.pathTooLong
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, UnixSocket.addressLen)
            }
        }
        guard bound == 0 else { Darwin.close(fd); throw ListenerError.bindFailed(errno) }
        chmod(socketPath, 0o600)
        guard Darwin.listen(fd, Self.listenBacklog) == 0 else {
            Darwin.close(fd); throw ListenerError.listenFailed(errno)
        }
        listenFD = fd
    }

    private static func handleConnection(
        _ fd: Int32,
        greeting: HookGreeting,
        handle: @Sendable (HookEnvelope) -> HookEnvelope?
    ) {
        defer { Darwin.shutdown(fd, SHUT_RDWR); Darwin.close(fd) }

        // 1. Greet — best-effort. A fire-and-forget client may have already
        // closed its read side, so a failed greeting write must NOT abort the
        // connection: the request it wrote is still in the buffer to be read.
        let greetingEnvelope = HookEnvelope(
            kind: .greeting, id: ULID.generate(), ts: Date(),
            payload: .greeting(greeting))
        if let encoded = try? HookCodec.encode(greetingEnvelope) {
            _ = UnixSocket.writeAll(fd, encoded)
        }

        // 2. Read one request frame under the read budget.
        UnixSocket.setReceiveTimeout(fd, seconds: readRequestTimeout)
        guard let line = UnixSocket.readFrame(fd),
              let request = try? HookCodec.decode(line)
        else { return }

        // 3. Hand to the handler; reply if it produced one.
        if let reply = handle(request), let encoded = try? HookCodec.encode(reply) {
            UnixSocket.writeAll(fd, encoded)
        }
    }
}

// MARK: - Client

/// The hook CLI's side: connect within the budget, send a request, optionally
/// block for a directive reply. Every failure path is a clean `nil`/throw the
/// caller turns into a fail-open exit.
public enum HookSocketClient {

    public enum ClientError: Error, Equatable {
        case socketFailed(Int32)
        case connectFailed(Int32)
        case pathTooLong
    }

    /// Connects, sends `request`, and — when `awaitReplyTimeout` is non-nil —
    /// blocks until a `reply` envelope correlated by `reply_to == request.id`
    /// arrives or the deadline elapses. Returns the reply envelope, or `nil`
    /// if none was awaited / none arrived.
    ///
    /// A Unix-domain `connect` to a present listener returns effectively
    /// immediately (no network handshake), so the 200 ms connect budget is
    /// honoured by failing fast when the listener is absent rather than by a
    /// non-blocking connect dance.
    @discardableResult
    public static func send(
        _ request: HookEnvelope,
        to socketPath: String,
        awaitReplyTimeout: Double? = nil
    ) throws -> HookEnvelope? {
        _ = installSIGPIPEIgnore
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.socketFailed(errno) }
        UnixSocket.setNoSigPipe(fd)
        // Plain close (not shutdown): a graceful close flushes the written
        // request to the listener even on a fire-and-forget exit.
        defer { Darwin.close(fd) }

        guard var addr = UnixSocket.address(socketPath) else {
            throw ClientError.pathTooLong
        }
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, UnixSocket.addressLen)
            }
        }
        guard connected == 0 else { throw ClientError.connectFailed(errno) }

        let encoded = try HookCodec.encode(request)
        guard UnixSocket.writeAll(fd, encoded) else { return nil }

        guard let timeout = awaitReplyTimeout else { return nil }

        // Block for the correlated reply until the monotonic deadline. The
        // greeting and any unrelated frames are skipped. A single FrameReader
        // spans the whole loop so the reply isn't lost when it arrives in the
        // same read() as the greeting.
        let reader = UnixSocket.FrameReader(fd: fd)
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return nil }
            UnixSocket.setReceiveTimeout(fd, seconds: remaining)
            guard let line = reader.next() else { return nil }
            guard let envelope = try? HookCodec.decode(line) else { continue }
            if envelope.kind == .reply, envelope.replyTo == request.id {
                return envelope
            }
        }
    }
}

// MARK: - Tiny atomic flag (avoids a Foundation lock dance for one bool)

final class ManagedAtomicFlag: @unchecked Sendable {
    private var value = false
    private let lock = NSLock()
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
#endif

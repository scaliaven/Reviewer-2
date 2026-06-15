#if os(iOS)
import Foundation

/// iPhone-side Bonjour discovery for **relay-free LAN pairing**
/// (pairing.md §5.5 path 1: "LAN direct via Bonjour", applied to the
/// handshake itself rather than the post-pairing session transport).
///
/// ## Why this exists
///
/// The six-digit handshake (pairing.md §5.2: open → claim → poll → confirm)
/// is a sequence of HTTP round-trips. Historically those four routes only
/// existed on the Cloudflare relay's PairRoom Durable Object, so a first-time
/// pairing *required* the internet — violating the local-first invariant
/// (README "Hard invariants" #5: LAN pairing works with the internet down).
///
/// The fix is to have the Mac Host serve the same four `/pair/*` routes
/// itself over the LAN and advertise them via Bonjour. The Companion then
/// runs the *identical* `PairingClient.runCompanion(...)` state machine
/// against an `URLSessionPairingHTTP` pointed at the Mac instead of the
/// relay — no relay, no internet. This type is the Companion's half of that
/// bypass: it finds the advertised Mac and hands back a base `URL` the
/// existing `URLSessionPairingHTTP` can be constructed with.
///
/// ## Why classic `NetService`, not `NWBrowser`
///
/// `LANSocketClient` (the post-pairing session transport) uses `NWBrowser`,
/// which is the right tool there because it connects straight to the opaque
/// `NWEndpoint` it discovers. But `URLSessionPairingHTTP` needs a concrete
/// `http://host:port` URL, and `NWBrowser` deliberately does *not* surface
/// the resolved hostname/port — its endpoints are opaque by design. The
/// classic `NetServiceBrowser` / `NetService` API *does* expose
/// `NetService.hostName` + `NetService.port` after a resolve, which is
/// exactly the `URL` ingredients we need. So this discovery path uses the
/// older API on purpose; the two are not interchangeable for this job.
///
/// ## Service name
///
/// We browse `_control-tower-pair._tcp` (note the `-pair` suffix) rather than
/// the `_control-tower._tcp` that `LANSocketClient` browses. The pairing
/// service and the established-session service are deliberately distinct
/// Bonjour types: a Companion looking for a Mac to *pair with* must not
/// accidentally latch onto an already-paired Host's session socket, and a
/// Host only advertises the pairing service while a pairing window is open.
///
/// ## Concurrency model
///
/// `NetServiceBrowser` / `NetService` are run-loop driven Objective-C
/// objects with delegate callbacks; they are emphatically *not* Sendable and
/// expect to be driven from a single run loop. We therefore:
///
///   * keep all browser/service mutation main-isolated (scheduled on, and
///     touched only from, `RunLoop.main`), and
///   * expose a clean `async` surface from this `actor`, bridging the
///     delegate callbacks into a single `CheckedContinuation` that is
///     resumed *exactly once* (first success, first hard failure, or the
///     overall timeout — whichever happens first).
///
/// The delegate is a small `@unchecked Sendable` box (`Coordinator`) whose
/// internal mutation is confined to the main thread; the `@unchecked` is the
/// standard escape hatch for an Apple delegate object we promise to only
/// touch from one place.
public actor LANPairingDiscovery {

    /// The Bonjour service type the Mac advertises while a LAN pairing window
    /// is open. Distinct from `LANSocketClient.serviceType`
    /// (`_control-tower._tcp`) so pairing discovery never collides with the
    /// post-pairing session transport (see type doc).
    public static let serviceType = "_control-tower-pair._tcp"

    /// The Bonjour domain. `local.` is the link-local mDNS domain — the only
    /// one that works with the internet down, which is the whole point.
    public static let domain = "local."

    /// The active coordinator for an in-flight `discover(...)`, retained so
    /// `stop()` (or a fresh `discover`) can tear it down. `nil` when idle.
    private var coordinator: Coordinator?

    public init() {}

    // MARK: - Discover

    /// Browses for the first Mac advertising `_control-tower-pair._tcp` in
    /// `local.`, resolves it to a hostname + port, and returns
    /// `http://<hostName>:<port>` — the base `URL` to hand to
    /// `URLSessionPairingHTTP(baseURL:)`.
    ///
    /// Returns `nil` on timeout or any resolve/browse failure; the caller
    /// then falls back to the relay path (or simply retries). This call never
    /// hangs past `timeout`: an independent timer races the discovery and
    /// resumes the continuation if discovery is slow, so a Mac that never
    /// appears (e.g. wrong Wi-Fi, pairing window closed) fails cleanly.
    ///
    /// - Parameter timeout: overall budget for *browse + resolve* combined
    ///   (default 6 s). The internal `NetService.resolve(withTimeout:)` is
    ///   given the same budget so the resolve cannot outlive the call.
    public func discover(timeout: TimeInterval = 6) async -> URL? {
        // A second concurrent discover would race two browsers over one
        // continuation; tear any prior one down first so this call owns the
        // field cleanly.
        stop()

        let coordinator = Coordinator(serviceType: Self.serviceType, domain: Self.domain, timeout: timeout)
        self.coordinator = coordinator

        let url = await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            coordinator.start(resume: { result in
                continuation.resume(returning: result)
            })
        }

        // Whether we succeeded, timed out, or failed, the browser/service and
        // timer are now spent — release them so the actor returns to idle.
        if self.coordinator === coordinator {
            coordinator.cancel()
            self.coordinator = nil
        }
        return url
    }

    /// Cancels any in-flight discovery: stops the browser, aborts a pending
    /// resolve, and disarms the timeout timer. Safe to call when idle. If a
    /// `discover(...)` is currently suspended, its continuation is resumed
    /// with `nil` by the coordinator's cancel path so the awaiting caller
    /// unblocks instead of hanging.
    public func stop() {
        coordinator?.cancel()
        coordinator = nil
    }
}

// MARK: - Run-loop delegate coordinator

/// Bridges `NetServiceBrowser` / `NetService` delegate callbacks into a
/// single-shot completion. All mutable state is confined to the main thread
/// (the browser/service are scheduled on `RunLoop.main` and only touched from
/// main-dispatched work), which is why `@unchecked Sendable` is sound here:
/// we never mutate `Coordinator` from two threads at once.
///
/// Lifecycle: `start(resume:)` arms a timeout timer and kicks off browsing on
/// the main run loop. The first of {service resolved, hard failure, timeout,
/// external cancel} resumes the stored completion exactly once (guarded by
/// `didFinish`) and stops everything.
private final class Coordinator: NSObject, NetServiceBrowserDelegate, NetServiceDelegate, @unchecked Sendable {

    private let serviceType: String
    private let domain: String
    private let timeout: TimeInterval

    /// Resume closure for the awaiting `discover(...)`. Cleared after the
    /// single resume so a late delegate callback can't double-resume.
    private var resume: ((URL?) -> Void)?
    /// One-shot latch. Once `true`, every terminal path is a no-op.
    private var didFinish = false

    private var browser: NetServiceBrowser?
    /// The service currently being resolved. Retained because
    /// `NetService.resolve(withTimeout:)` is asynchronous — dropping the
    /// reference would cancel the resolve before its delegate fires.
    private var resolving: NetService?
    private var timeoutTimer: DispatchSourceTimer?

    init(serviceType: String, domain: String, timeout: TimeInterval) {
        self.serviceType = serviceType
        self.domain = domain
        self.timeout = timeout
    }

    /// Arms the timeout and starts browsing. Both the browser scheduling and
    /// the timer are set up on the main thread so the run-loop-driven Bonjour
    /// objects fire their delegate callbacks on a live run loop (`RunLoop.main`).
    func start(resume: @escaping (URL?) -> Void) {
        runOnMain { [self] in
            self.resume = resume

            // Race a hard timeout against discovery so `discover()` can never
            // outlive its budget — even if mDNS goes silent mid-resolve.
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak self] in
                self?.finish(with: nil)
            }
            timer.resume()
            self.timeoutTimer = timer

            let browser = NetServiceBrowser()
            browser.delegate = self
            // Bonjour callbacks need a run loop; pin to the main one so all
            // mutation stays on a single thread (see type doc).
            browser.schedule(in: .main, forMode: .common)
            browser.searchForServices(ofType: serviceType, inDomain: domain)
            self.browser = browser
        }
    }

    /// External cancel (from `LANPairingDiscovery.stop()` or a superseding
    /// `discover`). Resumes any pending continuation with `nil`.
    func cancel() {
        runOnMain { [self] in self.finish(with: nil) }
    }

    // MARK: NetServiceBrowserDelegate

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        // First service wins (per the contract: "resolve the FIRST service
        // found"). Ignore the rest; we only need one Mac to pair with.
        guard resolving == nil, !didFinish else { return }
        resolving = service
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        // Cap the resolve at the overall budget so it cannot outlive the call;
        // the outer timer is the real backstop, this just lets a dead resolve
        // surface `didNotResolve` promptly.
        service.resolve(withTimeout: timeout)
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        // Browsing itself failed (e.g. no network interface). Nothing left to
        // wait for — fail closed and let the caller fall back to the relay.
        finish(with: nil)
    }

    // MARK: NetServiceDelegate

    func netServiceDidResolveAddress(_ service: NetService) {
        // `hostName` is the mDNS name (e.g. "Macbook.local.") and `port` is
        // the TCP port the Host's pairing HTTP listener bound. Build the base
        // URL `URLSessionPairingHTTP` will append `/pair/*` onto. Trailing
        // dots in mDNS hostnames are legal in URLs, but trim defensively so
        // `URL(string:)` is never surprised.
        guard let host = service.hostName, service.port > 0 else {
            finish(with: nil)
            return
        }
        let trimmedHost = host.hasSuffix(".") ? String(host.dropLast()) : host
        let url = URL(string: "http://\(trimmedHost):\(service.port)")
        finish(with: url)
    }

    func netService(_ service: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // This service wouldn't resolve. We took the "first found" already, so
        // rather than juggle a candidate queue we fail this attempt; the caller
        // retries discovery if it wants another shot.
        finish(with: nil)
    }

    // MARK: - Single-shot completion

    /// Resumes the awaiting continuation exactly once and tears down all
    /// run-loop resources. Idempotent via the `didFinish` latch, so the
    /// timeout, a delegate callback, and an external `cancel()` can all race
    /// here harmlessly — the first wins, the rest are no-ops.
    private func finish(with url: URL?) {
        runOnMain { [self] in
            guard !didFinish else { return }
            didFinish = true

            timeoutTimer?.cancel()
            timeoutTimer = nil

            if let resolving {
                resolving.stop()
                resolving.delegate = nil
                resolving.remove(from: .main, forMode: .common)
                self.resolving = nil
            }
            if let browser {
                browser.stop()
                browser.delegate = nil
                browser.remove(from: .main, forMode: .common)
                self.browser = nil
            }

            let resume = self.resume
            self.resume = nil
            resume?(url)
        }
    }

    /// Runs `work` on the main thread synchronously when already there,
    /// otherwise hops via `DispatchQueue.main.async`. Keeps every touch of the
    /// non-Sendable Bonjour objects on a single thread.
    private func runOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
#endif

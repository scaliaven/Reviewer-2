import AppKit
import Combine
import SwiftUI

/// Notch + window geometry, computed once. The window is a FIXED-size
/// transparent panel pinned to the very top-center of the screen so its black
/// top edge merges with the physical notch; only the SwiftUI shape *inside* it
/// grows/shrinks on hover. Fixing the window is what kills the resize-feedback
/// jitter (hover → resize → cursor leaves → collapse → hover → …).
struct NotchMetrics: Equatable {
    var topInset: CGFloat      // notch height (0 on a notchless display)
    var notchWidth: CGFloat    // physical notch width (0 if none)
    var pillWidth: CGFloat     // collapsed island width
    var cardWidth: CGFloat     // expanded island + window width
    var cardHeight: CGFloat    // expanded content height below the notch

    var windowSize: CGSize { CGSize(width: cardWidth, height: topInset + cardHeight) }
}

/// Borderless window that can still become key, so the expanded island's
/// buttons receive clicks (a default borderless `NSWindow` cannot become key
/// and would swallow them).
final class NotchWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Single source of truth for the island's on-screen footprint, shared by the
/// SwiftUI view (what it draws) and the hosting view (what it makes clickable),
/// so the visible shape and the interactive region can never drift apart.
enum IslandLayout {
    /// Width of the small collapsed nub — grows with the number of status lights.
    static func collapsedPillWidth(rows: Int, hasNotch: Bool) -> CGFloat {
        let lights = max(min(rows, 3), 1)
        let base: CGFloat = hasNotch ? 30 : 64
        return base + CGFloat(lights - 1) * 13 + (rows > 3 ? 22 : 0)
    }

    /// The island's current (width, lipBelowNotch) for a given state. Total
    /// visible height is `metrics.topInset + lip`.
    static func footprint(metrics: NotchMetrics, expanded: Bool, active: Bool,
                          rows: Int) -> (width: CGFloat, lip: CGFloat) {
        if expanded { return (metrics.cardWidth, metrics.cardHeight) }
        // Notch present + nothing happening → hide inside the notch (no lip).
        if metrics.topInset > 0 && !active { return (max(metrics.notchWidth, 1), 0) }
        return (collapsedPillWidth(rows: rows, hasNotch: metrics.topInset > 0), 16)
    }
}

/// Hosting view that lets clicks fall through everywhere except the island's
/// actual footprint. A plain `NSHostingView` claims *every* point in its frame
/// at the AppKit level — so even though empty areas are `allowsHitTesting(false)`
/// in SwiftUI, the OS still counts the whole window rectangle as ours and
/// swallows clicks/hover over the desktop and menu bar. We instead test the
/// point against the island's current footprint (top-centered in the view) and
/// pass everything else through.
final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    weak var model: IslandModel?
    var metrics: NotchMetrics = NotchMetrics(topInset: 0, notchWidth: 0, pillWidth: 0,
                                             cardWidth: 0, cardHeight: 0)

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let model else { return super.hitTest(point) }
        let fp = IslandLayout.footprint(
            metrics: metrics, expanded: model.expanded,
            active: model.hasAttention || model.sessionCount > 0, rows: model.rows.count)
        let h = metrics.topInset + fp.lip
        let x = (bounds.width - fp.width) / 2
        // The island is anchored to the top edge of the view.
        let y = isFlipped ? bounds.minY : bounds.maxY - h
        let island = CGRect(x: x, y: y, width: fp.width, height: h)
        let local = convert(point, from: superview)
        return island.contains(local) ? super.hitTest(point) : nil
    }
}

/// Owns the floating notch window. Builds it once at a fixed size/position and
/// never resizes it — expansion is entirely a SwiftUI content change.
final class NotchController {
    private let window: NotchWindow
    private let model: IslandModel
    private let metrics: NotchMetrics
    private let notchCenterX: CGFloat
    private let screenTopY: CGFloat
    private var currentSize: CGSize = .zero
    private var shrinkWork: DispatchWorkItem?
    private var footprintObserver: AnyCancellable?
    private var mouseTimer: Timer?
    private var hidden = false

    init(model: IslandModel,
         onDecision: @escaping (String, IslandDecision) -> Void,
         onSettings: @escaping () -> Void,
         onTurnOff: @escaping () -> Void) {
        let screen = NotchController.targetScreen()
        let metrics = NotchController.metrics(for: screen)
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        self.model = model
        self.metrics = metrics
        self.notchCenterX = frame.midX
        self.screenTopY = frame.maxY

        let window = NotchWindow(
            contentRect: NSRect(origin: .zero, size: metrics.windowSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        // No window shadow: a transparent borderless window leaves a stale
        // shadow ghost (sized to the expanded card) hanging over the screen
        // after it collapses. The island draws its own shadow in SwiftUI.
        window.hasShadow = false
        // Just above the menu bar so the island can overlap the notch row.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.isMovable = false
        window.ignoresMouseEvents = false
        self.window = window

        let view = IslandView(model: model, metrics: metrics, onDecision: onDecision,
                              onSettings: onSettings,
                              onTurnOff: onTurnOff,
                              onQuit: { NSApp.terminate(nil) })
        let hosting = PassthroughHostingView(rootView: view)
        hosting.model = model
        hosting.metrics = metrics
        hosting.autoresizingMask = [.width, .height]
        window.contentView = hosting

        // The window is sized to the island's *actual* footprint — never a big
        // fixed panel — so it can't reserve screen space it isn't drawing on.
        // (macOS routes a click by the window's rendered pixel alpha *before*
        // hitTest runs, so a transparent overhang still swallows the region; the
        // only real fix is to not have the overhang.) Its top edge is pinned to
        // the screen top and it grows downward, keeping the collapsed pill under
        // the cursor as it expands — that's what avoids resize-feedback jitter.
        applyFootprint(animateShrink: false)
        window.orderFrontRegardless()

        footprintObserver = model.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.applyFootprint(animateShrink: true) }
        }
        startMouseTracking()
    }

    deinit { mouseTimer?.invalidate() }

    /// Show or hide the floating island without tearing down the app — the
    /// menu bar and socket monitor keep running while it's off.
    func setVisible(_ visible: Bool) {
        hidden = !visible
        if visible {
            applyFootprint(animateShrink: false)
            window.orderFrontRegardless()
        } else {
            window.orderOut(nil)
        }
    }

    // MARK: footprint sizing

    /// Window size for the current state = the visible island + a small
    /// transparent margin for the shadow (zero when idle and merged into the
    /// notch, so the idle window is exactly the notch and nothing more).
    private func footprintSize() -> CGSize {
        let expanded = model.expanded
        let active = model.hasAttention || model.sessionCount > 0
        let fp = IslandLayout.footprint(metrics: metrics, expanded: expanded,
                                        active: active, rows: model.rows.count)
        let merged = metrics.topInset > 0 && !expanded && !active
        let marginX: CGFloat = merged ? 0 : 16
        let marginBottom: CGFloat = merged ? 0 : 18
        return CGSize(width: fp.width + marginX * 2,
                      height: metrics.topInset + fp.lip + marginBottom)
    }

    private func applyFootprint(animateShrink: Bool) {
        guard !hidden else { return }
        let target = footprintSize()
        if target == currentSize { return }
        shrinkWork?.cancel()
        let growing = target.width > currentSize.width || target.height > currentSize.height
        if growing || !animateShrink {
            setWindowSize(target)
        } else {
            // Let the SwiftUI collapse animation finish before shrinking the
            // window, otherwise the card is clipped mid-animation.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.setWindowSize(self.footprintSize())
            }
            shrinkWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
        }
    }

    private func setWindowSize(_ size: CGSize) {
        guard !hidden else { return }
        currentSize = size
        let origin = NSPoint(x: notchCenterX - size.width / 2, y: screenTopY - size.height)
        window.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    // MARK: hover by cursor geometry (decoupled from the resizing view)
    //
    // Driving expansion from SwiftUI `.onHover` is unstable here: resizing the
    // window under the cursor re-fires hover and the island latches open. So we
    // poll the cursor against fixed screen rects with hysteresis — expand when
    // it enters the small collapsed rect, only collapse when it leaves the big
    // expanded rect. The window's size never feeds back into this decision.

    private func startMouseTracking() {
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.updateHoverFromCursor()
        }
        RunLoop.main.add(timer, forMode: .common)
        mouseTimer = timer
    }

    /// Screen rect of the collapsed island (notch or pill), padded slightly so
    /// it's easy to enter.
    private func collapsedRect() -> CGRect {
        let active = model.hasAttention || model.sessionCount > 0
        let fp = IslandLayout.footprint(metrics: metrics, expanded: false,
                                        active: active, rows: model.rows.count)
        let h = metrics.topInset + fp.lip
        return CGRect(x: notchCenterX - fp.width / 2, y: screenTopY - h,
                      width: fp.width, height: max(h, 4)).insetBy(dx: -8, dy: -6)
    }

    /// Screen rect of the expanded card, with a small tolerance margin.
    private func expandedRect() -> CGRect {
        let w = metrics.cardWidth, h = metrics.topInset + metrics.cardHeight
        return CGRect(x: notchCenterX - w / 2, y: screenTopY - h,
                      width: w, height: h).insetBy(dx: -8, dy: -8)
    }

    private func updateHoverFromCursor() {
        guard !hidden else { return }
        let p = NSEvent.mouseLocation
        if model.expanded {
            if !expandedRect().contains(p) { setHovering(false) }
        } else if collapsedRect().contains(p) {
            setHovering(true)
        }
    }

    private func setHovering(_ value: Bool) {
        guard model.hovering != value else { return }
        withAnimation(.easeOut(duration: 0.16)) { model.hovering = value }
    }

    // MARK: geometry

    static func targetScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    static func metrics(for screen: NSScreen?) -> NotchMetrics {
        let topInset = screen?.safeAreaInsets.top ?? 0
        var notchWidth: CGFloat = 0
        if let screen,
           let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            notchWidth = max(0, screen.frame.width - left.width - right.width)
        }
        let pillWidth = notchWidth > 60 ? notchWidth : 160
        return NotchMetrics(
            topInset: topInset,
            notchWidth: notchWidth,
            pillWidth: pillWidth,
            cardWidth: 400,
            // Tall enough that a live approval's expanded command/diff block
            // plus its three decision buttons fit without scrolling the card.
            cardHeight: 380)
    }
}

import Foundation
import ControlCore

/// Umbrella namespace for the iOS companion library — approval/choice cards, the
/// companion model, the seal/ingest engine, the Live Activity, and the LAN/Hub
/// transports. The SwiftUI/AppKit and ActivityKit surfaces are `#if os(iOS)`-
/// gated so this target still builds on macOS for `swift test`; the
/// cross-platform core (codecs, reducer) is re-exported from `ControlCore`.
public enum ControlPhone {
    /// Build-phase marker for diagnostics. Phases 3–4 — LAN pairing and the
    /// permission flow over the wire, including RESUME catch-up — are
    /// implemented; the off-LAN relay leg is phase 6.
    public static let phase: String = "phase-4-lan-companion"
}

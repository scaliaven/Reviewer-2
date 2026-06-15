import SwiftUI
import ControlPhone

/// The iPhone companion app shell. Everything of substance lives in the
/// `ControlPhone` Swift package (the round-trip engine, the view model, and
/// the SwiftUI views) so it stays headlessly testable on macOS; this target
/// is the thin `@main` host + iOS bundle that Xcode builds and runs on a
/// device/simulator.
///
/// **Two apps, one shell.** This file is shared by both app targets. The free
/// "Reviewer 2 Free" target defines `R2_LAN_ONLY` (in its build settings), which
/// is the *only* place the edition is chosen — that target's binary literally
/// never constructs `.full`. The paid "Reviewer 2" target leaves it undefined.
/// The edition then gates the relay/off-LAN path at multiple layers inside
/// `ControlPhone` (see `CompanionEdition`). No in-app paywall — the gate is which
/// app you installed.
@main
struct CompanionApp: App {
    var body: some Scene {
        WindowGroup {
            #if R2_LAN_ONLY
            CompanionRootView(edition: .lanOnly)
            #else
            CompanionRootView(edition: .full)
            #endif
        }
    }
}

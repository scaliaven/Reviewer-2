// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Reviewer-2",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "ControlCore", targets: ["ControlCore"]),
        .library(name: "ControlPhone", targets: ["ControlPhone"]),
        .executable(name: "ControlMac", targets: ["ControlMac"]),
        .executable(name: "ControlIsland", targets: ["ControlIsland"]),
        .executable(name: "ControlHookMac", targets: ["ControlHookMac"]),
    ],
    targets: [
        .target(
            name: "ControlCore",
            path: "Sources/ControlCore"
        ),
        // ControlPhone is intentionally a plain library target, not an
        // executableTarget, so `swift build` on macOS does not try to link
        // iOS-only frameworks (ActivityKit, etc.). UI code inside this
        // module must be wrapped in `#if os(iOS)` / `#if canImport(ActivityKit)`.
        .target(
            name: "ControlPhone",
            dependencies: ["ControlCore"],
            path: "Sources/ControlPhone",
            exclude: ["dev.md"]
        ),
        .executableTarget(
            name: "ControlMac",
            dependencies: ["ControlCore"],
            path: "Sources/ControlMac"
        ),
        // The notch island GUI (macOS only): an AppKit `.accessory` app with a
        // SwiftUI pill under the notch, bound to the same SessionLedger over the
        // same hook socket as ControlMac.
        .executableTarget(
            name: "ControlIsland",
            dependencies: ["ControlCore"],
            path: "Sources/ControlIsland"
        ),
        .executableTarget(
            name: "ControlHookMac",
            dependencies: ["ControlCore"],
            path: "Sources/ControlHookMac"
        ),
        .testTarget(
            name: "ControlCoreTests",
            dependencies: ["ControlCore"],
            path: "Tests/ControlCoreTests"
        ),
        .testTarget(
            name: "ControlPhoneTests",
            dependencies: ["ControlPhone", "ControlCore"],
            path: "Tests/ControlPhoneTests"
        ),
    ]
)

import AppKit

// Control Tower notch island — a menu-bar-less (`.accessory`) AppKit app whose
// only surface is a floating SwiftUI pill under the notch. Entry point lives in
// `main.swift` so SwiftPM treats it as the executable's top level.
let delegate = AppDelegate()
let application = NSApplication.shared
application.delegate = delegate
application.run()

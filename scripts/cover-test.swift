// Dev tool: covers the main display with a plain window for N seconds, to test
// "Pause When Covered". Usage:  swift scripts/cover-test.swift <mode> [seconds]
//   maximized   titled window filling the usable area (what the green "zoom" button does)
//   inset       large window with a desktop margin left visible (should NOT pause)
//   fullscreen  window in its own full-screen Space
//   borderless  borderless window exactly filling the usable area (Stage Manager
//               shifts titled windows right of its strip; this one isn't moved)
import AppKit

let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "maximized"
let seconds = args.count > 2 ? Double(args[2]) ?? 6 : 6

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let screen = NSScreen.main!
var frame = screen.visibleFrame
if mode == "inset" { frame = frame.insetBy(dx: 80, dy: 60) }

let style: NSWindow.StyleMask = mode == "borderless" ? [.borderless] : [.titled, .resizable, .closable]
let window = NSWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
window.title = "Loomwall cover test (\(mode)) — closes itself"
window.backgroundColor = .darkGray
window.collectionBehavior = [.fullScreenPrimary]
window.setFrame(frame, display: true)
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)

if mode == "fullscreen" {
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { window.toggleFullScreen(nil) }
}
DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
    if mode == "fullscreen" { window.toggleFullScreen(nil) }
    DispatchQueue.main.asyncAfter(deadline: .now() + (mode == "fullscreen" ? 1.5 : 0)) { exit(0) }
}
app.run()

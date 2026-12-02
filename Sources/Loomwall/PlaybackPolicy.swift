import AppKit
import CoreGraphics

enum PauseReason: String, CaseIterable, Hashable {
    case user = "paused"
    case battery = "on battery"
    case lowPower = "Low Power Mode"
    case covered = "covered by windows"
    case asleep = "display asleep"
    case locked = "screen locked"
}

/// The pause decision as a pure function, so it can be unit-tested.
enum PlaybackPolicy {
    struct Inputs: Equatable {
        var userPaused = false
        var pauseOnBattery = true
        var onBattery = false
        var lowPowerMode = false
        var pauseWhenCovered = true
        var covered = false
        var asleep = false
        var locked = false
    }

    static func reasons(_ i: Inputs) -> Set<PauseReason> {
        var r: Set<PauseReason> = []
        if i.userPaused { r.insert(.user) }
        if i.pauseOnBattery && i.onBattery { r.insert(.battery) }
        if i.lowPowerMode { r.insert(.lowPower) }
        if i.pauseWhenCovered && i.covered { r.insert(.covered) }
        if i.asleep { r.insert(.asleep) }
        if i.locked { r.insert(.locked) }
        return r
    }
}

/// Decides whether a display's wallpaper is hidden behind other apps' windows.
///
/// Why not just NSWindow.occlusionState? A desktop-level window is rarely
/// reported as fully occluded: a maximised window leaves the menu bar strip
/// (and often the Dock) uncovered, so macOS still calls the wallpaper "visible".
/// Instead we measure how much of the display's usable area (excluding menu
/// bar and Dock) other apps' windows cover.
enum Coverage {
    /// Fraction (0...1) of `area` covered by the union of `rects`, estimated on
    /// a `samples` × `samples` grid. All rects in the same coordinate space.
    static func fraction(of area: CGRect, coveredBy rects: [CGRect], samples: Int = 48) -> Double {
        guard area.width > 0, area.height > 0, samples > 0 else { return 0 }
        let relevant = rects.filter { $0.intersects(area) }
        guard !relevant.isEmpty else { return 0 }
        var hit = 0
        for row in 0..<samples {
            let y = area.minY + (Double(row) + 0.5) * area.height / Double(samples)
            for col in 0..<samples {
                let x = area.minX + (Double(col) + 0.5) * area.width / Double(samples)
                let p = CGPoint(x: x, y: y)
                if relevant.contains(where: { $0.contains(p) }) { hit += 1 }
            }
        }
        return Double(hit) / Double(samples * samples)
    }

    /// A display counts as covered when at least this share of its usable area is hidden.
    static let threshold = 0.97

    /// On-screen, normal-level windows of OTHER apps, in global Quartz
    /// coordinates (origin top-left of the primary display). Needs no permission:
    /// window bounds are available without Screen Recording access.
    static func otherAppWindowRects() -> [CGRect] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowOwnerPID as String] as? Int32) != me,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  rect.width > 50, rect.height > 50
            else { return nil }
            return rect
        }
    }

    /// The usable area of `screen` (visibleFrame: no menu bar, no Dock) in Quartz coordinates.
    @MainActor
    static func usableQuartzRect(of screen: NSScreen) -> CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let v = screen.visibleFrame
        return CGRect(x: v.minX, y: primaryHeight - v.maxY, width: v.width, height: v.height)
    }
}

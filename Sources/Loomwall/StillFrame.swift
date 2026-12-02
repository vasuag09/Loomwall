import AppKit
import AVFoundation

/// Writes the video's first frame to Application Support and sets it as the
/// system desktop picture, so whatever macOS shows when our window isn't
/// visible (Mission Control, Space transitions, after quitting) matches.
enum StillFrame {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Loomwall", isDirectory: true)
    }

    /// Never replace the system wallpaper while a Loomwall Aerial is installed:
    /// the lock screen shows whatever the system wallpaper is, so a still
    /// frame would silently switch the lock-screen video off.
    static func shouldApply(matchSetting: Bool, aerialActive: Bool) -> Bool {
        matchSetting && !aerialActive
    }

    static func apply(from videoURL: URL) async {
        do {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: videoURL))
            generator.appliesPreferredTrackTransform = true
            let (cgImage, _) = try await generator.image(at: .zero)

            guard let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
            else { return }

            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            // Remove old stills. A fresh filename each time is required because
            // macOS caches desktop pictures by URL.
            for old in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where old.lastPathComponent.hasPrefix("still-") {
                try? fm.removeItem(at: old)
            }
            let output = directory.appendingPathComponent("still-\(UUID().uuidString).png")
            try png.write(to: output)

            await MainActor.run {
                for screen in NSScreen.screens {
                    try? NSWorkspace.shared.setDesktopImageURL(output, for: screen, options: [:])
                }
            }
        } catch {
            NSLog("Loomwall: could not set still frame: \(error.localizedDescription)")
        }
    }
}

import Foundation

/// Persisted user preferences. Plain UserDefaults; the app is not sandboxed,
/// so a regular bookmark is enough to survive the video file being moved.
final class Settings {
    static let shared = Settings()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private enum Key {
        static let videoBookmark = "videoBookmark"
        static let isMuted = "isMuted"
        static let userPaused = "userPaused"
        static let pauseOnBattery = "pauseOnBattery"
        static let pauseWhenCovered = "pauseWhenCovered"
        static let matchDesktopPicture = "matchDesktopPicture"
        static let fillMode = "fillMode"
    }

    enum FillMode: String { case fill, fit }

    var isMuted: Bool {
        get { bool(Key.isMuted, default: true) }
        set { defaults.set(newValue, forKey: Key.isMuted) }
    }

    var userPaused: Bool {
        get { bool(Key.userPaused, default: false) }
        set { defaults.set(newValue, forKey: Key.userPaused) }
    }

    var pauseOnBattery: Bool {
        get { bool(Key.pauseOnBattery, default: true) }
        set { defaults.set(newValue, forKey: Key.pauseOnBattery) }
    }

    var pauseWhenCovered: Bool {
        get { bool(Key.pauseWhenCovered, default: true) }
        set { defaults.set(newValue, forKey: Key.pauseWhenCovered) }
    }

    /// Also set the system desktop picture to the video's first frame, so
    /// Mission Control, Spaces transitions and the post-quit desktop match.
    var matchDesktopPicture: Bool {
        get { bool(Key.matchDesktopPicture, default: true) }
        set { defaults.set(newValue, forKey: Key.matchDesktopPicture) }
    }

    var fillMode: FillMode {
        get { FillMode(rawValue: defaults.string(forKey: Key.fillMode) ?? "") ?? .fill }
        set { defaults.set(newValue.rawValue, forKey: Key.fillMode) }
    }

    func store(videoURL: URL) {
        defaults.set(try? videoURL.bookmarkData(), forKey: Key.videoBookmark)
    }

    func clearVideo() {
        defaults.removeObject(forKey: Key.videoBookmark)
    }

    func resolveVideoURL() -> URL? {
        guard let data = defaults.data(forKey: Key.videoBookmark) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                 bookmarkDataIsStale: &stale) else { return nil }
        if stale { store(videoURL: url) }
        return url
    }

    /// `bool(forKey:)` (not `as? Bool`) so command-line overrides such as
    /// `-pauseOnBattery NO`, which arrive as strings, are honoured.
    private func bool(_ key: String, default value: Bool) -> Bool {
        defaults.object(forKey: key) == nil ? value : defaults.bool(forKey: key)
    }
}

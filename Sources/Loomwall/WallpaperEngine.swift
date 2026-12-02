import AppKit
import AVFoundation
import os

private let log = Logger(subsystem: "io.github.vasuag09.loomwall", category: "playback")

/// Owns playback and the per-display windows.
///
/// Design choice: ONE AVQueuePlayer drives an AVPlayerLayer on every display.
/// The video is decoded once (in hardware for HEVC/H.264) no matter how many
/// screens are attached, instead of once per screen.
@MainActor
final class WallpaperEngine: NSObject {
    private(set) var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var windows: [CGDirectDisplayID: WallpaperWindow] = [:]
    private let power = PowerMonitor()
    private(set) var currentURL: URL?
    private(set) var pauseReasons: Set<PauseReason> = []

    private var isAsleep = false
    private var isLocked = false
    private var isCovered = false
    private var coverageTimer: Timer?
    private var lastLoggedState = ""

    var onStateChange: (() -> Void)?

    var isPlaying: Bool { player != nil && pauseReasons.isEmpty }

    override init() {
        super.init()
        power.onChange = { [weak self] in self?.applyPlaybackState() }

        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(didSleep), name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(didSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(didWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(windowsMayHaveMoved), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        ws.addObserver(self, selector: #selector(windowsMayHaveMoved), name: NSWorkspace.didActivateApplicationNotification, object: nil)

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(didLock), name: .init("com.apple.screenIsLocked"), object: nil)
        dnc.addObserver(self, selector: #selector(didUnlock), name: .init("com.apple.screenIsUnlocked"), object: nil)
    }

    // MARK: - Loading

    func load(url: URL) {
        stop()

        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        let queuePlayer = AVQueuePlayer()
        queuePlayer.isMuted = Settings.shared.isMuted
        // Critical: otherwise the display would never sleep while a wallpaper plays.
        queuePlayer.preventsDisplaySleepDuringVideoPlayback = false
        queuePlayer.allowsExternalPlayback = false

        looper = AVPlayerLooper(player: queuePlayer, templateItem: item) // gapless loop
        player = queuePlayer
        currentURL = url
        log.notice("loaded \(url.lastPathComponent, privacy: .public)")

        rebuildWindows()
        startCoverageTimer()
        updateCoverage()
        applyPlaybackState()
    }

    func stop() {
        coverageTimer?.invalidate()
        coverageTimer = nil
        player?.pause()
        looper?.disableLooping()
        looper = nil
        for window in windows.values {
            window.attach(nil, gravity: .resizeAspectFill)
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        player = nil
        currentURL = nil
        onStateChange?()
    }

    // MARK: - Controls

    func setMuted(_ muted: Bool) {
        Settings.shared.isMuted = muted
        player?.isMuted = muted
    }

    func setFillMode(_ mode: Settings.FillMode) {
        Settings.shared.fillMode = mode
        for window in windows.values { window.attach(player, gravity: gravity) }
    }

    func setUserPaused(_ paused: Bool) {
        Settings.shared.userPaused = paused
        applyPlaybackState()
    }

    // MARK: - Windows

    private var gravity: AVLayerVideoGravity {
        Settings.shared.fillMode == .fill ? .resizeAspectFill : .resizeAspect
    }

    private func rebuildWindows() {
        for window in windows.values {
            window.attach(nil, gravity: gravity)
            window.close()
        }
        windows.removeAll()
        guard let player else { return }

        for screen in NSScreen.screens {
            guard let id = screen.displayID else { continue }
            let window = WallpaperWindow(screen: screen, displayID: id)
            window.attach(player, gravity: gravity)
            window.orderFrontRegardless()
            NotificationCenter.default.addObserver(
                self, selector: #selector(windowsMayHaveMoved),
                name: NSWindow.didChangeOcclusionStateNotification, object: window)
            windows[id] = window
        }
    }

    // MARK: - Coverage ("Pause When Covered")

    /// Window moves and resizes don't post notifications we can observe, so
    /// re-check every 2 s while a wallpaper is loaded. One CGWindowList call is
    /// well under a millisecond.
    private func startCoverageTimer() {
        coverageTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowsMayHaveMoved() }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        coverageTimer = timer
    }

    @objc private func windowsMayHaveMoved() {
        let before = isCovered
        updateCoverage()
        if isCovered != before { applyPlaybackState() }
    }

    /// Covered = every display is either reported occluded by macOS or has
    /// ≥97% of its usable area under other apps' windows.
    private func updateCoverage() {
        guard !windows.isEmpty else { isCovered = false; return }
        let rects = Coverage.otherAppWindowRects()
        var allCovered = true
        for screen in NSScreen.screens {
            guard let id = screen.displayID, let window = windows[id] else { continue }
            let occluded = !window.occlusionState.contains(.visible)
            let fraction = Coverage.fraction(of: Coverage.usableQuartzRect(of: screen), coveredBy: rects)
            if !(occluded || fraction >= Coverage.threshold) { allCovered = false }
        }
        isCovered = allCovered
    }

    // MARK: - Playback policy

    func applyPlaybackState() {
        let s = Settings.shared
        let reasons = PlaybackPolicy.reasons(.init(
            userPaused: s.userPaused,
            pauseOnBattery: s.pauseOnBattery, onBattery: PowerMonitor.isOnBattery,
            lowPowerMode: PowerMonitor.isLowPowerMode,
            pauseWhenCovered: s.pauseWhenCovered, covered: isCovered,
            asleep: isAsleep, locked: isLocked))
        pauseReasons = reasons

        if let player {
            if reasons.isEmpty { player.play() } else { player.pause() }
        }

        let state = reasons.isEmpty ? "playing"
            : "paused (" + reasons.map(\.rawValue).sorted().joined(separator: ", ") + ")"
        if player != nil, state != lastLoggedState {
            log.notice("state: \(state, privacy: .public)")
            lastLoggedState = state
        }
        onStateChange?()
    }

    // MARK: - System events

    @objc private func screensChanged() {
        rebuildWindows()
        updateCoverage()
        applyPlaybackState()
    }

    @objc private func didSleep() { isAsleep = true; applyPlaybackState() }
    @objc private func didWake() { isAsleep = false; applyPlaybackState() }
    @objc private func didLock() { isLocked = true; applyPlaybackState() }
    @objc private func didUnlock() { isLocked = false; applyPlaybackState() }
}

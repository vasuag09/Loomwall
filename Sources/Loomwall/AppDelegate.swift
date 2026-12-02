import AppKit
import os
import ServiceManagement
import UniformTypeIdentifiers

private let log = Logger(subsystem: "io.github.vasuag09.loomwall", category: "ui")

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let engine = WallpaperEngine()
    private var statusItem: NSStatusItem!
    private var info: VideoInfo?

    // Background job (optimizing or preparing a lock screen video).
    private var job: Task<Void, Never>?
    private var jobTitle = ""
    private var jobPercent = 0
    private var lastResult: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateStatusButton()

        engine.onStateChange = { [weak self] in self?.updateStatusButton() }

        // `Loomwall /path/to/video.mp4` sets a video from the command line.
        let fm = FileManager.default
        if let path = CommandLine.arguments.dropFirst().first(where: { fm.fileExists(atPath: $0) }) {
            Task { await open(URL(fileURLWithPath: path), applyStill: true) }
        } else if let url = Settings.shared.resolveVideoURL() {
            Task { await open(url, applyStill: false) }
        }

        // macOS periodically replaces its Aerial catalog; put our lock screen videos back.
        Task.detached { AerialInstaller.reinjectIfNeeded() }
    }

    /// Finder "Open With", drag onto the app icon, or `open -a Loomwall video.mp4`.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        Task { await open(url, applyStill: true) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        job?.cancel()
        engine.stop()
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = Settings.shared

        if let url = engine.currentURL {
            menu.addItem(disabled(url.lastPathComponent))
            if let info { menu.addItem(disabled(info.summary)) }
            if let warning = info?.warning { menu.addItem(disabled("⚠︎ " + warning)) }
            if !engine.pauseReasons.isEmpty {
                let why = engine.pauseReasons.map(\.rawValue).sorted().joined(separator: ", ")
                menu.addItem(disabled("Paused: \(why)"))
            }
        } else {
            menu.addItem(disabled("No video selected"))
        }
        if job != nil {
            menu.addItem(disabled("\(jobTitle)… \(jobPercent)%"))
            menu.addItem(item("Cancel", #selector(cancelJob)))
        } else if let lastResult {
            menu.addItem(disabled(lastResult))
        }
        menu.addItem(.separator())

        menu.addItem(item("Choose Video…", #selector(chooseVideo), key: "o"))
        if engine.currentURL != nil {
            menu.addItem(item(s.userPaused ? "Resume" : "Pause", #selector(togglePause), key: "p"))
            menu.addItem(item("Mute", #selector(toggleMute), checked: s.isMuted))

            let scaling = NSMenuItem(title: "Scaling", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            sub.addItem(item("Fill Screen", #selector(setFill), checked: s.fillMode == .fill))
            sub.addItem(item("Fit to Screen", #selector(setFit), checked: s.fillMode == .fit))
            scaling.submenu = sub
            menu.addItem(scaling)
        }
        menu.addItem(.separator())

        // Optimizer
        if engine.currentURL != nil {
            // Only offer it when it helps: re-encoding an already-efficient file
            // just loses quality.
            if info?.needsOptimizing(forLongEdge: Self.nativeLongEdge) ?? false {
                let optimize = item("Optimize for This Display (\(Self.nativeLongEdge)px)", #selector(optimizeCurrent))
                optimize.isEnabled = job == nil
                menu.addItem(optimize)
            } else {
                menu.addItem(disabled("✓ Already optimized for this display"))
            }
        }

        // Lock screen / screen saver
        if AerialInstaller.isSupported {
            if engine.currentURL != nil {
                let lock = item("Use on Lock Screen & Screen Saver", #selector(installAerial))
                lock.isEnabled = job == nil
                menu.addItem(lock)
            }
            let installed = AerialInstaller.installed()
            if !installed.isEmpty {
                let manage = NSMenuItem(title: "Lock Screen Videos", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                for aerial in installed {
                    let row = item("Remove “\(aerial.name)”", #selector(removeAerial(_:)))
                    row.representedObject = aerial.id
                    sub.addItem(row)
                }
                sub.addItem(.separator())
                sub.addItem(item("Open Wallpaper Settings", #selector(openWallpaperSettings)))
                sub.addItem(item("Remove All", #selector(removeAllAerials)))
                manage.submenu = sub
                menu.addItem(manage)
            }
        }
        menu.addItem(.separator())

        menu.addItem(item("Pause on Battery", #selector(togglePauseOnBattery), checked: s.pauseOnBattery))
        menu.addItem(item("Pause When Covered", #selector(togglePauseWhenCovered), checked: s.pauseWhenCovered))
        let match = item("Match Desktop Picture", #selector(toggleMatchDesktop), checked: s.matchDesktopPicture)
        if AerialInstaller.overrideIsActive {
            match.toolTip = "Off while a Loomwall lock-screen video is installed, so it isn't replaced."
            match.isEnabled = false
        }
        menu.addItem(match)
        menu.addItem(item("Launch at Login", #selector(toggleLaunchAtLogin),
                          checked: SMAppService.mainApp.status == .enabled))
        menu.addItem(.separator())

        if engine.currentURL != nil {
            menu.addItem(item("Remove Wallpaper", #selector(removeWallpaper)))
        }
        menu.addItem(item("Quit Loomwall", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "", checked: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.state = checked ? .on : .off
        return item
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }
        let symbol = engine.isPlaying ? "play.rectangle.on.rectangle" : "pause.rectangle"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Loomwall")
        button.title = job != nil ? " \(jobPercent)%" : ""
    }

    // MARK: - Choosing and loading

    @objc private func chooseVideo() {
        let panel = NSOpenPanel()
        panel.title = "Choose a video wallpaper"
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { log.notice("choose video: cancelled"); return }
        log.notice("choose video: \(url.lastPathComponent, privacy: .public)")
        Task { await open(url, applyStill: true, offerOptimize: true) }
    }

    private func open(_ url: URL, applyStill: Bool, offerOptimize: Bool = false) async {
        do {
            let loaded = try await VideoInfo.load(from: url)
            info = loaded
            log.notice("opened \(url.lastPathComponent, privacy: .public): \(loaded.summary, privacy: .public), needs optimizing: \(loaded.needsOptimizing(forLongEdge: Self.nativeLongEdge))")
            engine.load(url: url)
            Settings.shared.store(videoURL: url)
            if applyStill, StillFrame.shouldApply(matchSetting: Settings.shared.matchDesktopPicture,
                                                  aerialActive: AerialInstaller.overrideIsActive) {
                await StillFrame.apply(from: url)
            }
            if offerOptimize, job == nil, loaded.needsOptimizing(forLongEdge: Self.nativeLongEdge) {
                askToOptimize(loaded)
            }
        } catch {
            showError("Couldn't use \(url.lastPathComponent)", error.localizedDescription)
        }
    }

    // MARK: - Optimizer

    /// Physical pixels on the largest attached display's long edge, capped at 4K.
    static var nativeLongEdge: Int {
        let edges = NSScreen.screens.map { Int(max($0.frame.width, $0.frame.height) * $0.backingScaleFactor) }
        return min(3840, max(1280, edges.max() ?? 3840))
    }

    private func askToOptimize(_ info: VideoInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Make a smaller copy sized for your display?"
        alert.informativeText = """
            This video is \(info.summary). Your display needs at most \(Self.nativeLongEdge)px. \
            Loomwall can make an HEVC copy at exactly that size, 30 fps, without audio. \
            The original file isn't changed.
            """
        alert.addButton(withTitle: "Optimize")
        alert.addButton(withTitle: "Use As Is")
        let choice = alert.runModal() == .alertFirstButtonReturn
        log.notice("optimize prompt: \(choice ? "Optimize" : "Use As Is", privacy: .public)")
        if choice { optimizeCurrent() }
    }

    @objc private func optimizeCurrent() {
        guard let source = engine.currentURL, job == nil else { return }
        let edge = Self.nativeLongEdge
        let dir = StillFrame.directory.appendingPathComponent("Optimized", isDirectory: true)
        let output = dir.appendingPathComponent(
            "\(Self.baseName(source))-\(edge)px.mp4")

        runJob(title: "Optimizing") { progress in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try await Transcoder.transcode(input: source, output: output,
                                           options: .wallpaper(longEdge: edge), progress: progress)
            let before = Self.fileSize(source), after = Self.fileSize(output)
            await self.open(output, applyStill: false)
            return "Optimized: \(before) → \(after)"
        }
    }

    // MARK: - Lock screen (native Aerial)

    @objc private func installAerial() {
        guard let source = engine.currentURL, job == nil else { return }
        runJob(title: "Preparing lock screen video") { progress in
            let installed = try await AerialInstaller.install(video: source, progress: progress)
            await MainActor.run { self.aerialInstalled(installed) }
            return "Lock screen video ready: \(installed.name)"
        }
    }

    private func aerialInstalled(_ item: AerialInstaller.Installed) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "“\(item.name)” is ready for your lock screen"
        alert.informativeText = """
            Open System Settings → Wallpaper, scroll to the Loomwall section and select it. \
            macOS will then play it on the lock screen and as the screen saver.
            """
        alert.addButton(withTitle: "Open Wallpaper Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn { AerialInstaller.openWallpaperSettings() }
    }

    @objc private func removeAerial(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        do { try AerialInstaller.remove(id: id) } catch {
            showError("Couldn't remove the lock screen video", error.localizedDescription)
        }
    }

    @objc private func removeAllAerials() {
        do { try AerialInstaller.removeAll() } catch {
            showError("Couldn't remove lock screen videos", error.localizedDescription)
        }
    }

    @objc private func openWallpaperSettings() { AerialInstaller.openWallpaperSettings() }

    // MARK: - Jobs

    private func runJob(title: String,
                        _ work: @escaping @Sendable (@escaping @Sendable (Double) -> Void) async throws -> String) {
        log.notice("job started: \(title, privacy: .public)")
        jobTitle = title
        jobPercent = 0
        lastResult = nil
        let progress: @Sendable (Double) -> Void = { [weak self] value in
            let percent = Int(value * 100)
            Task { @MainActor in
                guard let self, self.jobPercent != percent else { return }
                self.jobPercent = percent
                self.updateStatusButton()
            }
        }
        job = Task {
            do {
                let message = try await work(progress)
                lastResult = message
                log.notice("job finished: \(message, privacy: .public)")
            } catch is CancellationError {
                lastResult = "\(title) cancelled"
                log.notice("job cancelled: \(title, privacy: .public)")
            } catch Transcoder.TranscodeError.cancelled {
                lastResult = "\(title) cancelled"
                log.notice("job cancelled: \(title, privacy: .public)")
            } catch {
                lastResult = nil
                log.error("job failed: \(title, privacy: .public): \(error.localizedDescription, privacy: .public)")
                showError("\(title) failed", error.localizedDescription)
            }
            job = nil
            updateStatusButton()
        }
        updateStatusButton()
    }

    @objc private func cancelJob() { log.notice("cancel clicked"); job?.cancel() }

    /// "Clip-3024px" → "Clip", so re-optimizing never stacks suffixes.
    nonisolated static func baseName(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: #"(-\d{3,4}px)+$"#, with: "", options: .regularExpression)
    }

    nonisolated private static func fileSize(_ url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    // MARK: - Simple actions

    @objc private func togglePause() {
        engine.setUserPaused(!Settings.shared.userPaused)
        log.notice("menu: \(Settings.shared.userPaused ? "Pause" : "Resume", privacy: .public)")
    }
    @objc private func toggleMute() {
        engine.setMuted(!Settings.shared.isMuted)
        log.notice("menu: mute \(Settings.shared.isMuted ? "on" : "off", privacy: .public)")
    }
    @objc private func setFill() { engine.setFillMode(.fill); log.notice("menu: scaling fill") }
    @objc private func setFit() { engine.setFillMode(.fit); log.notice("menu: scaling fit") }

    @objc private func togglePauseOnBattery() {
        Settings.shared.pauseOnBattery.toggle()
        engine.applyPlaybackState()
    }

    @objc private func togglePauseWhenCovered() {
        Settings.shared.pauseWhenCovered.toggle()
        engine.applyPlaybackState()
    }

    @objc private func toggleMatchDesktop() {
        Settings.shared.matchDesktopPicture.toggle()
        if StillFrame.shouldApply(matchSetting: Settings.shared.matchDesktopPicture,
                                  aerialActive: AerialInstaller.overrideIsActive),
           let url = engine.currentURL {
            Task { await StillFrame.apply(from: url) }
        }
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            log.notice("launch at login: \(String(describing: SMAppService.mainApp.status), privacy: .public)")
        } catch {
            showError("Couldn't change Launch at Login",
                      "This only works when running the bundled Loomwall.app. \(error.localizedDescription)")
        }
    }

    @objc private func removeWallpaper() {
        engine.stop()
        info = nil
        Settings.shared.clearVideo()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func showError(_ title: String, _ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

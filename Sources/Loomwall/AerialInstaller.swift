import AppKit
import AVFoundation

/// Registers videos as native macOS Aerials so they play on the lock screen,
/// as the screen saver, and in System Settings → Wallpaper (macOS 26+).
///
/// How it works (macOS 27, undocumented, verified on 27.2):
/// - Apple's downloaded catalog `aerials/manifest/entries.json` is left untouched.
/// - Loomwall writes `aerials/custom/entries.json` = Apple's catalog + a
///   "Loomwall" category with your videos.
/// - Two hidden settings in the `com.apple.wallpaper.aerial` domain make the
///   Aerials extension load that file: `AerialManifestLocalPathOverride` (the
///   path) and `AerialManifestForceLocal` (use it instead of the download).
/// - Videos live where Apple keeps downloaded Aerials: `aerials/videos/<id>.mov`,
///   encoded as HEVC Main 10 with temporal layers (see Transcoder).
/// Removing the last video deletes the custom catalog and both settings, which
/// returns macOS to its normal behaviour. While installed, Apple's catalog does
/// not auto-update; Loomwall rebuilds its copy from Apple's file at launch.
enum AerialInstaller {
    // Fixed IDs so repeated installs update one "Loomwall" category.
    static let categoryID = "D21F7A11-0000-4D57-A11E-44524946574C"
    static let subcategoryID = "D21F7A11-0001-4D57-A11E-44524946574C"

    struct Installed: Codable, Equatable {
        let id: String
        let name: String
        let source: String
        let installedAt: Date
    }

    enum InstallError: LocalizedError {
        case unsupported, catalogMissing, catalogUnreadable
        var errorDescription: String? {
            switch self {
            case .unsupported:
                return "Lock screen videos need macOS 26 (Tahoe) or later."
            case .catalogMissing:
                return "macOS hasn't created its Aerial catalog yet. Open System Settings → Wallpaper once, then try again."
            case .catalogUnreadable:
                return "The Aerial catalog has a format Loomwall doesn't recognise. Nothing was changed."
            }
        }
    }

    // MARK: - Paths

    /// Tests point this at a temporary folder instead of the real system catalog.
    nonisolated(unsafe) static var rootOverride: URL?
    nonisolated(unsafe) static var supportOverride: URL?

    static var root: URL {
        rootOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.apple.wallpaper/aerials", isDirectory: true)
    }
    static var entriesURL: URL { root.appendingPathComponent("manifest/entries.json") }
    static var customEntriesURL: URL { root.appendingPathComponent("custom/entries.json") }
    static var backupURL: URL { root.appendingPathComponent("manifest/entries.json.loomwall-backup") }
    static var videosDir: URL { root.appendingPathComponent("videos", isDirectory: true) }
    static var thumbnailsDir: URL { root.appendingPathComponent("thumbnails", isDirectory: true) }
    static var supportDirectory: URL { supportOverride ?? StillFrame.directory }
    static var registryURL: URL { supportDirectory.appendingPathComponent("aerials.json") }

    // Hidden settings read by WallpaperAerialsExtension.
    nonisolated(unsafe) static var prefsDomainOverride: String?
    static var prefsDomain: String { prefsDomainOverride ?? "com.apple.wallpaper.aerial" }
    static let pathOverrideKey = "AerialManifestLocalPathOverride"
    static let forceLocalKey = "AerialManifestForceLocal"

    static var isSupported: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26
    }

    // MARK: - Public API

    /// Encodes `video` into Apple's Aerial format and registers it.
    @discardableResult
    static func install(video: URL, name: String? = nil,
                        progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Installed {
        guard isSupported else { throw InstallError.unsupported }
        guard FileManager.default.fileExists(atPath: entriesURL.path) else { throw InstallError.catalogMissing }
        _ = try readCatalog() // fail early, before a long encode, if the format changed

        let fm = FileManager.default
        try fm.createDirectory(at: videosDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: thumbnailsDir, withIntermediateDirectories: true)

        let id = UUID().uuidString
        let temp = fm.temporaryDirectory.appendingPathComponent("loomwall-\(id).mov")
        try await Transcoder.transcode(input: video, output: temp, options: .aerial, progress: progress)

        let finalVideo = videosDir.appendingPathComponent("\(id).mov")
        try? fm.removeItem(at: finalVideo)
        try fm.moveItem(at: temp, to: finalVideo)
        try await writeThumbnail(from: finalVideo, to: thumbnailsDir.appendingPathComponent("\(id).png"))

        let item = Installed(id: id, name: name ?? video.deletingPathExtension().lastPathComponent,
                             source: video.path, installedAt: Date())
        var registry = loadRegistry()
        registry.append(item)
        try saveRegistry(registry)
        try inject(registry)
        restartWallpaperAgent()
        return item
    }

    static func installed() -> [Installed] { loadRegistry() }

    static func remove(id: String) throws {
        var registry = loadRegistry()
        registry.removeAll { $0.id == id }
        deleteFiles(for: id)
        try saveRegistry(registry)
        try inject(registry)
        restartWallpaperAgent()
    }

    static func removeAll() throws {
        for item in loadRegistry() { deleteFiles(for: item.id) }
        try saveRegistry([])
        try inject([])
        restartWallpaperAgent()
    }

    /// Call at launch: rebuild the custom catalog if it, or the settings that
    /// point at it, went missing; clean up if nothing is installed any more.
    static func reinjectIfNeeded() {
        guard isSupported else { return }
        let registry = loadRegistry().filter {
            FileManager.default.fileExists(atPath: videosDir.appendingPathComponent("\($0.id).mov").path)
        }
        if registry.isEmpty {
            if overrideIsActive { try? inject([]); restartWallpaperAgent() }
            return
        }
        let custom = (try? readCatalog(at: customEntriesURL))?["assets"] as? [[String: Any]] ?? []
        let present = Set(custom.compactMap { $0["id"] as? String })
        if !overrideIsActive || !registry.allSatisfy({ present.contains($0.id) }) {
            try? inject(registry)
            restartWallpaperAgent()
        }
    }

    /// True when the extension is pointed at our custom catalog.
    static var overrideIsActive: Bool {
        (readPref(pathOverrideKey) as? String) == customEntriesURL.path
            && (readPref(forceLocalKey) as? Bool) == true
    }

    static func openWallpaperSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Wallpaper-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Catalog editing

    static func readCatalog(at url: URL = entriesURL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["assets"] is [[String: Any]], json["categories"] is [[String: Any]]
        else { throw InstallError.catalogUnreadable }
        return json
    }

    /// Points the Aerials extension at Apple's catalog + Loomwall's videos,
    /// or, with no items, removes the custom catalog and both settings.
    static func inject(_ items: [Installed]) throws {
        let apple = try readCatalog() // validate before touching anything
        let fm = FileManager.default

        // Builds before the custom-catalog approach wrote into Apple's own file.
        // Take those entries back out so Apple's catalog is pristine again.
        let clean = withoutLoomwall(apple)
        if !(clean as NSDictionary).isEqual(to: apple) {
            if !fm.fileExists(atPath: backupURL.path) { try? fm.copyItem(at: entriesURL, to: backupURL) }
            try write(clean, to: entriesURL)
        }

        guard let first = items.first else {
            try? fm.removeItem(at: customEntriesURL)
            let dir = customEntriesURL.deletingLastPathComponent()
            if (try? fm.contentsOfDirectory(atPath: dir.path))?.isEmpty == true {
                try? fm.removeItem(at: dir) // removeItem is recursive: only when empty
            }
            setPref(pathOverrideKey, nil)
            setPref(forceLocalKey, nil)
            return
        }

        var custom = clean
        var assets = custom["assets"] as? [[String: Any]] ?? []
        var categories = custom["categories"] as? [[String: Any]] ?? []
        let preview = thumbnailsDir.appendingPathComponent("\(first.id).png").absoluteString
        categories.append([
            "id": categoryID,
            "localizedNameKey": "Loomwall",
            "localizedDescriptionKey": "Your own videos, added with Loomwall.",
            "preferredOrder": 1000,
            "previewImage": preview,
            "representativeAssetID": first.id,
            "subcategories": [[
                "id": subcategoryID,
                "localizedNameKey": "Loomwall",
                "localizedDescriptionKey": "Your own videos, added with Loomwall.",
                "preferredOrder": 0,
                "previewImage": preview,
                "representativeAssetID": first.id,
            ]],
        ])
        for (index, item) in items.enumerated() {
            assets.append([
                "id": item.id,
                "accessibilityLabel": item.name,
                "localizedNameKey": item.name,
                "shotID": "LOOMWALL_\(index)",
                "categories": [categoryID],
                "subcategories": [subcategoryID],
                "includeInShuffle": false,
                "showInTopLevel": true,
                "preferredOrder": index,
                "pointsOfInterest": [String: Any](),
                "previewImage": thumbnailsDir.appendingPathComponent("\(item.id).png").absoluteString,
                "url-4K-SDR-240FPS": videosDir.appendingPathComponent("\(item.id).mov").absoluteString,
            ])
        }
        custom["assets"] = assets
        custom["categories"] = categories

        try fm.createDirectory(at: customEntriesURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try write(custom, to: customEntriesURL)
        setPref(pathOverrideKey, customEntriesURL.path as CFString)
        setPref(forceLocalKey, kCFBooleanTrue)
    }

    private static func withoutLoomwall(_ catalog: [String: Any]) -> [String: Any] {
        var out = catalog
        out["assets"] = (catalog["assets"] as? [[String: Any]] ?? []).filter {
            !(($0["categories"] as? [String])?.contains(categoryID) ?? false)
        }
        out["categories"] = (catalog["categories"] as? [[String: Any]] ?? []).filter {
            ($0["id"] as? String) != categoryID
        }
        return out
    }

    private static func write(_ catalog: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: catalog, options: [.withoutEscapingSlashes])
        try data.write(to: url, options: .atomic)
    }

    static func readPref(_ key: String) -> Any? {
        CFPreferencesCopyAppValue(key as CFString, prefsDomain as CFString)
    }

    private static func setPref(_ key: String, _ value: CFPropertyList?) {
        CFPreferencesSetAppValue(key as CFString, value, prefsDomain as CFString)
        CFPreferencesAppSynchronize(prefsDomain as CFString)
    }

    // MARK: - Helpers

    private static func writeThumbnail(from video: URL, to output: URL) async throws {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)
        let (image, _) = try await generator.image(at: .zero)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
        try png.write(to: output, options: .atomic)
    }

    private static func deleteFiles(for id: String) {
        let fm = FileManager.default
        try? fm.removeItem(at: videosDir.appendingPathComponent("\(id).mov"))
        try? fm.removeItem(at: thumbnailsDir.appendingPathComponent("\(id).png"))
    }

    private static func loadRegistry() -> [Installed] {
        guard let data = try? Data(contentsOf: registryURL) else { return [] }
        return (try? JSONDecoder().decode([Installed].self, from: data)) ?? []
    }

    private static func saveRegistry(_ items: [Installed]) throws {
        try FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(items).write(to: registryURL, options: .atomic)
    }

    /// WallpaperAgent and the Aerials extension cache the catalog; restarting
    /// them makes the change show up. launchd relaunches both immediately.
    static func restartWallpaperAgent() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        task.arguments = ["WallpaperAgent", "WallpaperAerialsExtension"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
        task.waitUntilExit()
    }
}

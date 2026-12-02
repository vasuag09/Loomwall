import Foundation
import Testing
@testable import Loomwall

/// Exercises catalog handling against a fake catalog in a temp folder and a
/// throwaway preferences domain. Never touches the real system catalog or settings.
@Suite("Aerial catalog", .serialized)
final class AerialCatalogTests {
    let root: URL
    let domain = "loomwall-tests-aerial-\(UUID().uuidString)"
    let appleCatalog: [String: Any] = [
        "version": 1, "localizationVersion": "22L-1", "initialAssetCount": 1,
        "categories": [["id": "APPLE-CAT", "localizedNameKey": "AerialCategoryLandscapes",
                        "subcategories": [["id": "APPLE-SUB", "localizedNameKey": "Tahoe"]]]],
        "assets": [["id": "APPLE-ASSET", "categories": ["APPLE-CAT"], "subcategories": ["APPLE-SUB"],
                    "url-4K-SDR-240FPS": "https://example.invalid/tahoe.mov"]],
    ]

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("loomwall-aerial-\(UUID().uuidString)")
        root = base.appendingPathComponent("aerials")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("manifest"), withIntermediateDirectories: true)
        AerialInstaller.rootOverride = root
        AerialInstaller.supportOverride = base.appendingPathComponent("support")
        AerialInstaller.prefsDomainOverride = domain
        try JSONSerialization.data(withJSONObject: appleCatalog).write(to: AerialInstaller.entriesURL)
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: domain)
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func item(_ id: String) -> AerialInstaller.Installed {
        .init(id: id, name: "Test \(id)", source: "/tmp/\(id).mp4", installedAt: Date())
    }

    func custom() throws -> [String: Any] { try AerialInstaller.readCatalog(at: AerialInstaller.customEntriesURL) }
    func ids(_ catalog: [String: Any], _ key: String) -> [String] {
        (catalog[key] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    @Test func installWritesCustomCatalogAndLeavesAppleUntouched() throws {
        let before = try Data(contentsOf: AerialInstaller.entriesURL)
        try AerialInstaller.inject([item("A"), item("B")])

        // Apple's downloaded catalog is byte-for-byte unchanged.
        #expect(try Data(contentsOf: AerialInstaller.entriesURL) == before)

        // Custom catalog = Apple's entries + ours.
        let c = try custom()
        #expect(ids(c, "categories") == ["APPLE-CAT", AerialInstaller.categoryID])
        #expect(ids(c, "assets") == ["APPLE-ASSET", "A", "B"])
        #expect(c["localizationVersion"] as? String == "22L-1")
        let ours = (c["assets"] as! [[String: Any]]).filter { ($0["id"] as! String) != "APPLE-ASSET" }
        for asset in ours {
            #expect((asset["url-4K-SDR-240FPS"] as? String)?.hasPrefix("file://") == true)
            #expect((asset["previewImage"] as? String)?.hasPrefix("file://") == true)
        }
    }

    @Test func installPointsTheExtensionAtTheCustomCatalog() throws {
        #expect(!AerialInstaller.overrideIsActive)
        try AerialInstaller.inject([item("A")])
        #expect(AerialInstaller.readPref(AerialInstaller.pathOverrideKey) as? String
                == AerialInstaller.customEntriesURL.path)
        #expect(AerialInstaller.readPref(AerialInstaller.forceLocalKey) as? Bool == true)
        #expect(AerialInstaller.overrideIsActive)
    }

    @Test func removingEverythingRestoresDefaults() throws {
        try AerialInstaller.inject([item("A")])
        try AerialInstaller.inject([])
        #expect(!FileManager.default.fileExists(atPath: AerialInstaller.customEntriesURL.path))
        #expect(AerialInstaller.readPref(AerialInstaller.pathOverrideKey) == nil)
        #expect(AerialInstaller.readPref(AerialInstaller.forceLocalKey) == nil)
        #expect(!AerialInstaller.overrideIsActive)
    }

    @Test func removingEverythingKeepsOtherFilesInCustomFolder() throws {
        try AerialInstaller.inject([item("A")])
        let other = AerialInstaller.customEntriesURL.deletingLastPathComponent().appendingPathComponent("someone-else.json")
        try Data("{}".utf8).write(to: other)
        try AerialInstaller.inject([])
        #expect(FileManager.default.fileExists(atPath: other.path))
    }

    @Test func injectIsIdempotent() throws {
        for _ in 0..<3 { try AerialInstaller.inject([item("A")]) }
        let c = try custom()
        #expect(ids(c, "categories").filter { $0 == AerialInstaller.categoryID }.count == 1)
        #expect(ids(c, "assets").filter { $0 == "A" }.count == 1)
    }

    /// Older builds wrote Loomwall entries straight into Apple's file.
    @Test func legacyEntriesAreRemovedFromAppleCatalog() throws {
        var polluted = appleCatalog
        polluted["categories"] = (appleCatalog["categories"] as! [[String: Any]]) + [["id": AerialInstaller.categoryID]]
        polluted["assets"] = (appleCatalog["assets"] as! [[String: Any]])
            + [["id": "OLD", "categories": [AerialInstaller.categoryID]]]
        try JSONSerialization.data(withJSONObject: polluted).write(to: AerialInstaller.entriesURL)

        try AerialInstaller.inject([item("A")])
        let apple = try AerialInstaller.readCatalog()
        #expect((apple as NSDictionary) == (appleCatalog as NSDictionary))
        #expect(FileManager.default.fileExists(atPath: AerialInstaller.backupURL.path))
    }

    @Test func unrecognisedCatalogIsRejectedAndNothingChanges() throws {
        let weird = Data(#"{"something":"else"}"#.utf8)
        try weird.write(to: AerialInstaller.entriesURL)
        #expect(throws: AerialInstaller.InstallError.self) { try AerialInstaller.inject([item("A")]) }
        #expect(try Data(contentsOf: AerialInstaller.entriesURL) == weird)
        #expect(!FileManager.default.fileExists(atPath: AerialInstaller.customEntriesURL.path))
        #expect(!AerialInstaller.overrideIsActive)
    }
}

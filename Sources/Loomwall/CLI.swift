import Foundation

/// Headless commands, for power users and for testing:
///
///   Loomwall --convert <in> <out> [--1080p | --4k | --long-edge N]
///   Loomwall --encode-aerial <in> <out.mov>      (encode only, no install)
///   Loomwall --install-aerial <in> [--name "My Video"]
///   Loomwall --list-aerials
///   Loomwall --refresh-aerials   (rebuild the custom catalog, e.g. after a macOS update)
///   Loomwall --remove-aerials
enum CLI {
    static let commands: Set<String> = ["--convert", "--encode-aerial", "--install-aerial",
                                         "--list-aerials", "--refresh-aerials", "--remove-aerials", "--help"]

    /// If the process was started with a CLI command, runs it and exits. Otherwise returns.
    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first, commands.contains(command) else { return }

        Task.detached {
            do {
                try await run(command, Array(args.dropFirst()))
                exit(0)
            } catch {
                FileHandle.standardError.write("error: \(error.localizedDescription)\n".data(using: .utf8)!)
                exit(1)
            }
        }
        RunLoop.main.run()
    }

    private static func run(_ command: String, _ args: [String]) async throws {
        let progress: @Sendable (Double) -> Void = { p in
            let pct = Int(p * 100)
            FileHandle.standardError.write("\r\(pct)%".data(using: .utf8)!)
        }

        switch command {
        case "--convert":
            guard args.count >= 2 else { throw usage() }
            var longEdge = 3840
            if args.contains("--1080p") { longEdge = 1920 }
            if let i = args.firstIndex(of: "--long-edge"), i + 1 < args.count, let n = Int(args[i + 1]) {
                longEdge = n
            }
            let start = Date()
            try await Transcoder.transcode(input: URL(fileURLWithPath: args[0]),
                                           output: URL(fileURLWithPath: args[1]),
                                           options: .wallpaper(longEdge: longEdge), progress: progress)
            print("\nconverted in \(String(format: "%.1f", Date().timeIntervalSince(start)))s → \(args[1])")

        case "--encode-aerial":
            guard args.count >= 2 else { throw usage() }
            let start = Date()
            try await Transcoder.transcode(input: URL(fileURLWithPath: args[0]),
                                           output: URL(fileURLWithPath: args[1]),
                                           options: .aerial, progress: progress)
            print("\nencoded in \(String(format: "%.1f", Date().timeIntervalSince(start)))s → \(args[1])")

        case "--install-aerial":
            guard let input = args.first else { throw usage() }
            var name: String?
            if let i = args.firstIndex(of: "--name"), i + 1 < args.count { name = args[i + 1] }
            let item = try await AerialInstaller.install(video: URL(fileURLWithPath: input), name: name,
                                                         progress: progress)
            print("\ninstalled \"\(item.name)\" as Aerial \(item.id)")
            print("Select it in System Settings → Wallpaper → Loomwall.")

        case "--list-aerials":
            let items = AerialInstaller.installed()
            if items.isEmpty { print("No Loomwall aerials installed.") }
            for item in items { print("\(item.id)  \(item.name)  ← \(item.source)") }

        case "--refresh-aerials":
            let items = AerialInstaller.installed()
            try AerialInstaller.inject(items)
            AerialInstaller.restartWallpaperAgent()
            print(items.isEmpty ? "No Loomwall aerials; system defaults restored."
                                : "Refreshed \(items.count) aerial(s). Override active: \(AerialInstaller.overrideIsActive)")

        case "--remove-aerials":
            try AerialInstaller.removeAll()
            print("Removed all Loomwall aerials.")

        default:
            throw usage()
        }
    }

    private static func usage() -> Error {
        NSError(domain: "Loomwall", code: 2, userInfo: [NSLocalizedDescriptionKey: """
            usage:
              Loomwall --convert <in> <out> [--1080p | --4k | --long-edge N]
              Loomwall --encode-aerial <in> <out.mov>
              Loomwall --install-aerial <in> [--name "Name"]
              Loomwall --list-aerials
              Loomwall --refresh-aerials
              Loomwall --remove-aerials
            """])
    }
}

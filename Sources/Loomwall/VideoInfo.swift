import AVFoundation
import CoreMedia

/// What we know about the chosen video, used for the menu header and for
/// warning about files that will cost a lot of power.
struct VideoInfo {
    let width: Int
    let height: Int
    let fps: Float
    let fourCC: String

    enum LoadError: LocalizedError {
        case notPlayable, noVideoTrack
        var errorDescription: String? {
            switch self {
            case .notPlayable: return "macOS can't play this file."
            case .noVideoTrack: return "This file has no video track."
            }
        }
    }

    static func load(from url: URL) async throws -> VideoInfo {
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable) else { throw LoadError.notPlayable }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw LoadError.noVideoTrack
        }
        let (size, transform, fps, formats) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions)
        let oriented = size.applying(transform)
        let code = formats.first.map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
        return VideoInfo(width: Int(abs(oriented.width)), height: Int(abs(oriented.height)),
                         fps: fps, fourCC: fourCCString(code))
    }

    var codecName: String {
        switch fourCC {
        case "hvc1", "hev1": return "HEVC"
        case "avc1", "avc3": return "H.264"
        case "ap4h", "ap4x", "apch", "apcn", "apcs", "apco": return "ProRes"
        case "av01": return "AV1"
        default: return fourCC
        }
    }

    /// "4K", "1080p" etc. only when the size really is that standard; otherwise
    /// the exact size (a 3024×1702 file is not "1440p").
    var resolutionName: String {
        let long = max(width, height)
        let named: [(Int, String)] = [(7680, "8K"), (3840, "4K"), (2560, "1440p"), (1920, "1080p"), (1280, "720p")]
        if let match = named.first(where: { abs($0.0 - long) <= $0.0 / 50 }) { return match.1 }
        return "\(width)×\(height)"
    }

    var summary: String {
        "\(resolutionName) · \(codecName) · \(Int(fps.rounded())) fps"
    }

    /// Advice for files that may fail to decode, or are much bigger than needed.
    var warning: String? {
        if fourCC == "hev1" {
            return "HEVC tagged 'hev1' can fail on macOS. Re-mux with: ffmpeg -i in.mp4 -c copy -tag:v hvc1 out.mp4"
        }
        if codecName == "ProRes" {
            return "ProRes is huge and heavy. Convert to HEVC for a wallpaper (see README)."
        }
        if codecName == "H.264" && max(width, height) >= 3840 {
            return "4K H.264 is large. An HEVC copy at your display's size is about half the size."
        }
        if fps > 30.5 {
            return "Over 30 fps means more frames to draw for little visible gain on a wallpaper."
        }
        return nil
    }

    /// True when re-encoding would meaningfully cut decode work on this display.
    func needsOptimizing(forLongEdge longEdge: Int) -> Bool {
        codecName != "HEVC" || fourCC == "hev1" || fps > 30.5
            || Double(max(width, height)) > Double(longEdge) * 1.1
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "?"
    }
}

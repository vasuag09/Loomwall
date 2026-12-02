import AVFoundation
import Foundation
import Testing
@testable import Loomwall

@Suite("Video info", .serialized)
struct VideoInfoTests {
    @Test func readsResolutionCodecAndFPS() async throws {
        let url = try await Fixtures.makeVideo(name: "h264-1080-30.mp4", width: 1920, height: 1080, fps: 30)
        let info = try await VideoInfo.load(from: url)
        #expect(info.width == 1920 && info.height == 1080)
        #expect(info.codecName == "H.264")
        #expect(info.resolutionName == "1080p")
        #expect(Int(info.fps.rounded()) == 30)
        #expect(info.summary == "1080p · H.264 · 30 fps")
    }

    @Test func warnsAboutHighFrameRate() async throws {
        let url = try await Fixtures.makeVideo(name: "h264-720-60.mp4", width: 1280, height: 720, fps: 60)
        let info = try await VideoInfo.load(from: url)
        #expect(info.warning?.contains("30 fps") == true)
    }

    @Test func optimizeDecision() {
        let hevc1080 = VideoInfo(width: 1920, height: 1080, fps: 30, fourCC: "hvc1")
        let h264_4k = VideoInfo(width: 3840, height: 2160, fps: 24, fourCC: "avc1")
        let hevc4k = VideoInfo(width: 3840, height: 2160, fps: 30, fourCC: "hvc1")
        let hev1 = VideoInfo(width: 1920, height: 1080, fps: 30, fourCC: "hev1")
        #expect(!hevc1080.needsOptimizing(forLongEdge: 3024))   // already ideal
        #expect(h264_4k.needsOptimizing(forLongEdge: 3024))     // wrong codec
        #expect(hevc4k.needsOptimizing(forLongEdge: 3024))      // bigger than the display
        #expect(!hevc4k.needsOptimizing(forLongEdge: 3840))     // matches a 4K display
        #expect(hev1.needsOptimizing(forLongEdge: 3024))        // bad tag
        #expect(h264_4k.warning?.contains("HEVC") == true)
        #expect(h264_4k.resolutionName == "4K")
        #expect(VideoInfo(width: 3024, height: 1702, fps: 24, fourCC: "hvc1").resolutionName == "3024×1702")
        #expect(VideoInfo(width: 1080, height: 1920, fps: 30, fourCC: "hvc1").resolutionName == "1080p") // portrait
        #expect(hev1.warning?.contains("hvc1") == true)
    }

    @Test func rejectsNonVideo() async throws {
        let url = Fixtures.url("not-a-video.mp4")
        try Data("hello".utf8).write(to: url)
        await #expect(throws: (any Error).self) { _ = try await VideoInfo.load(from: url) }
    }
}

@Suite("Transcoder", .serialized)
struct TranscoderTests {
    @Test func wallpaperProfileProducesTaggedHEVCAtTargetSize() async throws {
        let src = try await Fixtures.makeVideo(name: "h264-1080-60.mp4", width: 1920, height: 1080, fps: 60)
        let out = Fixtures.url("wallpaper-out.mp4")
        try await Transcoder.transcode(input: src, output: out, options: .wallpaper(longEdge: 1280))
        let p = try await Fixtures.probe(out)
        #expect(p.fourCC == "hvc1")                 // hvc1, not hev1: macOS-safe tag
        #expect(p.width == 1280 && p.height == 720) // scaled to the long edge, aspect kept
        #expect(Int(p.fps.rounded()) == 30)         // 60 fps capped to 30
        #expect(!p.hasAudio)
        #expect(try await Fixtures.hevcProfile(out) == 1) // Main (8-bit)
    }

    @Test func neverUpscales() async throws {
        let src = try await Fixtures.makeVideo(name: "h264-720-30.mp4", width: 1280, height: 720, fps: 30)
        let out = Fixtures.url("no-upscale.mp4")
        try await Transcoder.transcode(input: src, output: out, options: .wallpaper(longEdge: 3840))
        let p = try await Fixtures.probe(out)
        #expect(p.width == 1280 && p.height == 720)
    }

    @Test func aerialProfileHasMain10AndTemporalLayers() async throws {
        let src = try await Fixtures.makeVideo(name: "h264-1080-30.mp4", width: 1920, height: 1080, fps: 30)
        let out = Fixtures.url("aerial-out.mov")
        try await Transcoder.transcode(input: src, output: out, options: .aerial)
        let p = try await Fixtures.probe(out)
        #expect(p.fourCC == "hvc1")
        #expect(try await Fixtures.hevcProfile(out) == 2) // Main 10
        let bytes = try Data(contentsOf: out)
        #expect(bytes.range(of: Data("tscl".utf8)) != nil) // temporal layer sample groups,
        #expect(bytes.range(of: Data("tsas".utf8)) != nil) // required by macOS 27 Aerials
    }

    @Test func reportsProgressUpToOne() async throws {
        let src = try await Fixtures.makeVideo(name: "h264-720-30.mp4", width: 1280, height: 720, fps: 30)
        let out = Fixtures.url("progress.mp4")
        let box = ProgressBox()
        try await Transcoder.transcode(input: src, output: out, options: .wallpaper(longEdge: 1280)) { box.add($0) }
        #expect(box.values.last == 1)
        #expect(box.values == box.values.sorted()) // monotonic
    }

    /// Regression: cancelling used to call cancelReading() from another thread
    /// while copyNextSampleBuffer() was running, which crashed in CoreMedia.
    /// Cancel at many different moments, on both encoder paths.
    @Test(arguments: [Transcoder.Profile.wallpaper, .aerial])
    func cancellationStopsAndThrows(profile: Transcoder.Profile) async throws {
        let src = try await Fixtures.makeVideo(name: "h264-1080-30-long.mp4", width: 1920, height: 1080, fps: 30, seconds: 6)
        let options: Transcoder.Options = profile == .aerial ? .aerial : .wallpaper(longEdge: 1920)
        for attempt in 0..<12 {
            let out = Fixtures.url("cancelled-\(profile)-\(attempt).mov")
            let task = Task { try await Transcoder.transcode(input: src, output: out, options: options) }
            try await Task.sleep(nanoseconds: UInt64(5 + attempt * 9) * 1_000_000)
            task.cancel()
            await #expect(throws: (any Error).self) { try await task.value }
        }
    }

    @Test func missingFileThrows() async {
        await #expect(throws: (any Error).self) {
            try await Transcoder.transcode(input: Fixtures.url("does-not-exist.mp4"),
                                           output: Fixtures.url("x.mp4"), options: .wallpaper(longEdge: 1920))
        }
    }
}

final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Double] = []
    func add(_ v: Double) { lock.withLock { _values.append(v) } }
    var values: [Double] { lock.withLock { _values } }
}

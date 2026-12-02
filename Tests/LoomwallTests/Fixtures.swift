import AVFoundation
import CoreVideo
import Foundation

/// Generates small synthetic test videos on the fly, so the repo ships no binaries.
enum Fixtures {
    static let directory: URL = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("loomwall-tests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    /// Writes a moving gradient: `seconds` long at `fps`, `width`×`height`, with `codec`.
    static func makeVideo(name: String, width: Int, height: Int, fps: Int, seconds: Double = 1,
                          codec: AVVideoCodecType = .h264, fileType: AVFileType = .mp4) async throws -> URL {
        let url = self.url(name)
        if FileManager.default.fileExists(atPath: url.path) { return url }

        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)

        let frames = Int(Double(fps) * seconds)
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            // Moving horizontal bands: cheap to draw, and every frame differs.
            for y in 0..<height {
                memset(base + y * stride, Int32((y / 4 + i * 6) & 0xFF), width * 4)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        return url
    }

    /// Codec FourCC, size and frame count of a file's video track.
    static func probe(_ url: URL) async throws -> (fourCC: String, width: Int, height: Int, fps: Float, hasAudio: Bool) {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first!
        let (size, fps, formats) = try await track.load(.naturalSize, .nominalFrameRate, .formatDescriptions)
        let code = CMFormatDescriptionGetMediaSubType(formats.first!)
        let fourCC = String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, encoding: .ascii)!
        let audio = try await asset.loadTracks(withMediaType: .audio)
        return (fourCC, Int(size.width), Int(size.height), fps, !audio.isEmpty)
    }

    /// HEVC profile from the hvcC box: 1 = Main (8-bit), 2 = Main 10. nil if not HEVC.
    static func hevcProfile(_ url: URL) async throws -> Int? {
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first!
        let formats = try await track.load(.formatDescriptions)
        let atoms = CMFormatDescriptionGetExtension(formats.first!,
                    extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        guard let hvcC = atoms?["hvcC"] as? Data, hvcC.count > 1 else { return nil }
        return Int(hvcC[hvcC.startIndex + 1] & 0x1F) // general_profile_idc
    }
}

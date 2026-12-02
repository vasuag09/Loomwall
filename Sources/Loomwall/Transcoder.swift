import AVFoundation
import CoreImage
import VideoToolbox

/// Re-encodes any video into a power-efficient HEVC file, in-process, with
/// Apple's hardware encoder. No ffmpeg needed.
///
/// Two profiles:
/// - `.wallpaper`: HEVC Main (8-bit), `hvc1`-tagged, no audio, fps capped.
///   This is what Loomwall plays on the desktop.
/// - `.aerial`: HEVC Main 10 with temporal scalability, so the file carries the
///   `tscl` / `tsas` sample groups that macOS 27's Aerial system requires.
///   AVAssetWriter refuses that encoder setting, so this path drives a
///   VTCompressionSession directly and muxes its output.
struct Transcoder {
    enum Profile { case wallpaper, aerial }

    struct Options {
        var profile: Profile = .wallpaper
        /// Longest edge in pixels, e.g. 1920 (1080p) or 3840 (4K). Never upscales.
        var maxLongEdge: Int = 3840
        var maxFPS: Int = 30
        /// Optional cap on output length (seconds).
        var maxDuration: Double? = nil

        static func wallpaper(longEdge: Int) -> Options {
            Options(profile: .wallpaper, maxLongEdge: longEdge, maxFPS: 30)
        }
        static var aerial: Options {
            Options(profile: .aerial, maxLongEdge: 3840, maxFPS: 60)
        }
    }

    enum TranscodeError: LocalizedError {
        case noVideoTrack, cannotRead(String), cannotWrite(String), cancelled
        var errorDescription: String? {
            switch self {
            case .noVideoTrack: return "The file has no video track."
            case .cannotRead(let m): return "Couldn't read the video: \(m)"
            case .cannotWrite(let m): return "Couldn't write the video: \(m)"
            case .cancelled: return "Conversion was cancelled."
            }
        }
    }

    /// Converts `input` into `output` (.mov or .mp4 by extension). `progress` is 0...1.
    static func transcode(input: URL, output: URL, options: Options,
                          progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw TranscodeError.noVideoTrack
        }
        let (naturalSize, transform, nominalFPS) = try await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate)
        let assetDuration = try await asset.load(.duration).seconds

        // Geometry: apply rotation, fit the long edge, keep even dimensions.
        let oriented = naturalSize.applying(transform)
        let srcW = abs(oriented.width), srcH = abs(oriented.height)
        let scale = min(1.0, Double(options.maxLongEdge) / Double(max(srcW, srcH)))
        let width = Int((srcW * scale / 2).rounded()) * 2
        let height = Int((srcH * scale / 2).rounded()) * 2

        let sourceFPS = nominalFPS > 0 ? Double(nominalFPS) : 30
        let fps = Int(min(sourceFPS, Double(options.maxFPS)).rounded())
        let duration = min(assetDuration, options.maxDuration ?? .infinity)

        // Rotation, scaling and frame-rate conversion happen in one composition pass.
        let ciScale = CGAffineTransform(scaleX: scale, y: scale)
        let composition = try await AVMutableVideoComposition.videoComposition(
            with: asset, applyingCIFiltersWithHandler: { request in
                let image = request.sourceImage.transformed(by: ciScale)
                    .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
                request.finish(with: image, context: nil)
            })
        composition.renderSize = CGSize(width: width, height: height)
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        // CI-filter compositions take frame timing from the source track by
        // default, which silently ignores frameDuration (a 60 fps source stayed
        // at 60). Clearing it makes the composition emit frames at `fps`.
        composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid

        let tenBit = options.profile == .aerial
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            throw TranscodeError.cannotRead(error.localizedDescription)
        }
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
        let readerOutput = AVAssetReaderVideoCompositionOutput(
            videoTracks: [track],
            videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: tenBit
                    ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                    : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ])
        readerOutput.videoComposition = composition
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else { throw TranscodeError.cannotRead("unsupported track") }
        reader.add(readerOutput)
        guard reader.startReading() else {
            throw TranscodeError.cannotRead(reader.error?.localizedDescription ?? "unknown")
        }

        // ~0.05 bits per pixel per frame: clean for wallpaper footage
        // (4K30 ≈ 12 Mbps, 1080p30 ≈ 3 Mbps).
        let bitrate = Int(Double(width * height * fps) * 0.05)

        try? FileManager.default.removeItem(at: output)
        let fileType: AVFileType = output.pathExtension.lowercased() == "mp4" ? .mp4 : .mov
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: output, fileType: fileType) } catch {
            throw TranscodeError.cannotWrite(error.localizedDescription)
        }

        let job = Job(reader: reader, readerOutput: readerOutput, writer: writer,
                      width: width, height: height, fps: fps, bitrate: bitrate,
                      duration: duration, progress: progress)
        try await withTaskCancellationHandler {
            switch options.profile {
            case .wallpaper: try await job.runWithAssetWriterEncoder()
            case .aerial: try await job.runWithTemporalLayers()
            }
        } onCancel: {
            job.cancel()
        }
        progress(1)
    }
}

/// One conversion. Marked @unchecked Sendable because its AVFoundation objects
/// are only ever touched from one thread at a time (a serial queue or the
/// encoder's callback, which never overlap with the reading loop's writes).
private final class Job: @unchecked Sendable {
    let reader: AVAssetReader
    let readerOutput: AVAssetReaderOutput
    let writer: AVAssetWriter
    let width: Int, height: Int, fps: Int, bitrate: Int
    let duration: Double
    let progress: @Sendable (Double) -> Void

    /// The writer's video input. A property (not a local) so callbacks reach it through `self`.
    private var input: AVAssetWriterInput!

    private let lock = NSLock()
    private var failure: Error?
    private var cancelled = false

    init(reader: AVAssetReader, readerOutput: AVAssetReaderOutput, writer: AVAssetWriter,
         width: Int, height: Int, fps: Int, bitrate: Int, duration: Double,
         progress: @escaping @Sendable (Double) -> Void) {
        self.reader = reader; self.readerOutput = readerOutput; self.writer = writer
        self.width = width; self.height = height; self.fps = fps; self.bitrate = bitrate
        self.duration = duration; self.progress = progress
    }

    /// Only sets a flag. AVAssetReader is not thread-safe: calling
    /// cancelReading() here while the encoding thread is inside
    /// copyNextSampleBuffer() crashes in CoreMedia. The thread that reads
    /// checks the flag and cancels the reader itself.
    func cancel() {
        lock.withLock { cancelled = true }
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func fail(_ error: Error) {
        lock.withLock { if failure == nil { failure = error } }
    }

    private var currentFailure: Error? { lock.withLock { failure } }

    private func report(_ sample: CMSampleBuffer) {
        guard duration > 0 else { return }
        progress(min(1, CMSampleBufferGetPresentationTimeStamp(sample).seconds / duration))
    }

    private var colorSettings: [String: Any] {
        [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
         AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
         AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
    }

    // MARK: Wallpaper path: AVAssetWriter does the encoding.

    func runWithAssetWriterEncoder() async throws {
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorSettings,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoAllowFrameReorderingKey: true,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
            ] as [String: Any],
        ])
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw Transcoder.TranscodeError.cannotWrite("HEVC not supported") }
        writer.add(input)
        try startWriting()

        let queue = DispatchQueue(label: "loomwall.transcode")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var done = false
            input.requestMediaDataWhenReady(on: queue) { [self] in
                guard !done else { return }
                while self.input.isReadyForMoreMediaData {
                    if isCancelled {
                        done = true; reader.cancelReading(); self.input.markAsFinished()
                        cont.resume(throwing: Transcoder.TranscodeError.cancelled); return
                    }
                    guard let sample = readerOutput.copyNextSampleBuffer() else {
                        done = true; self.input.markAsFinished()
                        if isCancelled { cont.resume(throwing: Transcoder.TranscodeError.cancelled) }
                        else if let error = readError() { cont.resume(throwing: error) }
                        else { cont.resume() }
                        return
                    }
                    report(sample)
                    if !self.input.append(sample) {
                        done = true; reader.cancelReading()
                        cont.resume(throwing: Transcoder.TranscodeError.cannotWrite(
                            writer.error?.localizedDescription ?? "append failed"))
                        return
                    }
                }
            }
        }
        try await finishWriting()
    }

    // MARK: Aerial path: VTCompressionSession with temporal layers.

    func runWithTemporalLayers() async throws {
        // Passthrough input: the encoder's samples (and their temporal-level
        // attachments) go straight into the QuickTime file.
        input = AVAssetWriterInput(mediaType: .video, outputSettings: nil)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw Transcoder.TranscodeError.cannotWrite("cannot add track") }
        writer.add(input)

        var sessionOut: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let created = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height),
            codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &sessionOut)
        guard created == noErr, let session = sessionOut else {
            throw Transcoder.TranscodeError.cannotWrite("HEVC encoder unavailable (\(created))")
        }
        defer { VTCompressionSessionInvalidate(session) }

        func set(_ key: CFString, _ value: CFTypeRef) throws {
            let status = VTSessionSetProperty(session, key: key, value: value)
            guard status == noErr else {
                throw Transcoder.TranscodeError.cannotWrite("encoder rejected \(key) (\(status))")
            }
        }
        try set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main10_AutoLevel)
        try set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
        try set(kVTCompressionPropertyKey_AverageBitRate, bitrate as CFNumber)
        try set(kVTCompressionPropertyKey_ExpectedFrameRate, fps as CFNumber)
        try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, (fps * 2) as CFNumber)
        try set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanTrue)
        // The (non-low-latency) hardware HEVC encoder takes an absolute base-layer
        // rate; the *Fraction* variant is only accepted in low-latency mode.
        try set(kVTCompressionPropertyKey_BaseLayerFrameRate, (Double(fps) / 2) as CFNumber)
        try set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        try set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        try set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(session)

        try startWriting()

        let frameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
        while let sample = readerOutput.copyNextSampleBuffer() {
            if isCancelled { reader.cancelReading(); throw Transcoder.TranscodeError.cancelled }
            if let error = currentFailure { reader.cancelReading(); throw error }
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            report(sample)

            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixels,
                presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
                duration: frameDuration, frameProperties: nil, infoFlagsOut: nil
            ) { [self] status, _, encoded in
                guard status == noErr, let encoded else {
                    fail(Transcoder.TranscodeError.cannotWrite("encode failed (\(status))")); return
                }
                while !self.input.isReadyForMoreMediaData && !isCancelled { usleep(500) }
                if !self.input.append(encoded) {
                    fail(Transcoder.TranscodeError.cannotWrite(writer.error?.localizedDescription ?? "append failed"))
                }
            }
            guard status == noErr else {
                throw Transcoder.TranscodeError.cannotWrite("encode failed (\(status))")
            }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)

        if isCancelled { throw Transcoder.TranscodeError.cancelled }
        if let error = readError() ?? currentFailure { throw error }
        input.markAsFinished()
        try await finishWriting()
    }

    // MARK: Shared

    private func startWriting() throws {
        guard writer.startWriting() else {
            throw Transcoder.TranscodeError.cannotWrite(writer.error?.localizedDescription ?? "unknown")
        }
        writer.startSession(atSourceTime: .zero)
    }

    private func readError() -> Error? {
        reader.status == .failed
            ? Transcoder.TranscodeError.cannotRead(reader.error?.localizedDescription ?? "unknown")
            : nil
    }

    private func finishWriting() async throws {
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw Transcoder.TranscodeError.cannotWrite(writer.error?.localizedDescription ?? "unknown")
        }
    }
}

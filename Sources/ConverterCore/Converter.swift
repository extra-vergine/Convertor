@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

/// Which chip encodes the HEVC stream.
public enum EncoderKind: String, CaseIterable, Sendable {
    /// The Media Engine. Conversion fails rather than silently using the CPU.
    case mediaEngine
    /// Apple's software encoder on the CPU (much slower; mainly for comparison).
    case cpu
}

public struct ConversionProgress: Sendable {
    public var fraction: Double
    public var frames: Int
    /// Average frames per second since the start.
    public var fps: Double
    /// Estimated seconds left, once there is enough data.
    public var secondsLeft: Double?
}

public struct ConversionOptions: Sendable {
    /// Output is fit inside this box, keeping the aspect ratio. `nil` keeps the source size.
    public var targetBox: CGSize? = CGSize(width: 3840, height: 2160)
    /// Lanczos by default: Apple's ML upscaler is ~50x slower (1.3 vs 67 fps, 1080p to 4K, M5 Ultra).
    public var scaler: ScalerKind = .lanczos
    /// HEVC constant quality, 0.0 (smallest) to 1.0 (best).
    public var quality: Double = 0.65
    public var encoder: EncoderKind = .mediaEngine
    /// Convert only the first N seconds (handy for quick comparisons).
    public var maxSeconds: Double?

    public init() {}
}

public struct ConversionReport: Sendable {
    public var scalerUsed: ScalerKind
    public var sourceSize: CGSize
    public var outputSize: CGSize
    public var frames: Int
    public var seconds: Double
    public var outputBytes: Int64
    public var framesPerSecond: Double { seconds > 0 ? Double(frames) / seconds : 0 }
}

public final class Converter {
    public init() {}

    public func convert(input: URL, output: URL, options: ConversionOptions,
                        log: @escaping @Sendable (String) -> Void = { _ in },
                        progress: @escaping @Sendable (ConversionProgress) -> Void = { _ in }) async throws -> ConversionReport {
        guard !FileManager.default.fileExists(atPath: output.path) else { throw ConverterError.outputExists(output) }
        let started = Date()

        // MARK: Source
        let asset = AVURLAsset(url: input)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ConverterError.noVideoTrack
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let (naturalSize, transform, frameRate) = try await videoTrack.load(.naturalSize, .preferredTransform,
                                                                            .nominalFrameRate)
        let duration = try await asset.load(.duration)
        var timeRange = CMTimeRange(start: .zero, duration: duration)
        if let maxSeconds = options.maxSeconds {
            timeRange.duration = CMTimeMinimum(duration, CMTime(seconds: maxSeconds, preferredTimescale: 600))
        }

        // MARK: Scaler
        let sourceSize = CGSize(width: abs(naturalSize.width), height: abs(naturalSize.height))
        let outputSize = options.targetBox.map { Geometry.fit(sourceSize, in: $0) } ?? Geometry.even(sourceSize)
        var kind = options.scaler
        if outputSize == Geometry.even(sourceSize) {
            kind = .none
        } else if kind == .none {
            kind = .lanczos
        } else if kind == .ml && outputSize.width < sourceSize.width {
            // super resolution only goes up
            kind = .lanczos
        }

        let scaler: FrameScaler
        switch kind {
        case .ml:
            do {
                scaler = try await MLSuperResolutionScaler.make(sourceSize: sourceSize, outputSize: outputSize, log: log)
            } catch {
                log("\(error.localizedDescription) Falling back to Lanczos.")
                kind = .lanczos
                scaler = try LanczosScaler(outputSize: outputSize)
            }
        case .lanczos:
            scaler = try LanczosScaler(outputSize: outputSize)
        case .hardware:
            scaler = try HardwareScaler(outputSize: outputSize)
        case .none:
            scaler = PassthroughScaler(size: sourceSize)
        }
        defer { scaler.finish() }
        log("Encoder: \(options.encoder == .mediaEngine ? "Media Engine" : "CPU (software)")")
        log("\(Int(sourceSize.width))x\(Int(sourceSize.height)) → \(Int(scaler.outputSize.width))x\(Int(scaler.outputSize.height)) using \(kind.rawValue)")

        // MARK: Reader
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = timeRange
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)

        // MARK: Writer
        let fileType: AVFileType = output.pathExtension.lowercased() == "mp4" ? .mp4 : .mov
        let writer = try AVAssetWriter(outputURL: output, fileType: fileType)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(scaler.outputSize.width),
            AVVideoHeightKey: Int(scaler.outputSize.height),
            // Media Engine: insist on it, never silently fall back to a software encoder.
            AVVideoEncoderSpecificationKey: options.encoder == .mediaEngine
                ? [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
                : [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false],
            AVVideoCompressionPropertiesKey: [
                AVVideoQualityKey: options.quality,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                AVVideoExpectedSourceFrameRateKey: frameRate,
                AVVideoAllowFrameReorderingKey: true,
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)
        writer.add(videoInput)

        // Audio: copy it untouched when the container allows, otherwise re-encode to AAC.
        var audioPairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        for track in audioTracks {
            let hint = try await track.load(.formatDescriptions).first
            let passthrough = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            if writer.canAdd(passthrough) {
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                reader.add(out)
                writer.add(passthrough)
                audioPairs.append((out, passthrough))
            } else {
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVNumberOfChannelsKey: 2,
                    AVSampleRateKey: 48_000,
                ])
                let aac = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVNumberOfChannelsKey: 2,
                    AVSampleRateKey: 48_000,
                    AVEncoderBitRateKey: 192_000,
                ])
                reader.add(out)
                writer.add(aac)
                audioPairs.append((out, aac))
            }
            audioPairs.last?.1.expectsMediaDataInRealTime = false
        }

        // MARK: Run
        guard reader.startReading() else { throw ConverterError.reader(reader.error) }
        guard writer.startWriting() else { throw ConverterError.writer(writer.error) }
        writer.startSession(atSourceTime: timeRange.start)

        let frames: Int
        do {
            frames = try await withThrowingTaskGroup(of: Int.self) { group in
                group.addTask {
                    var count = 0
                    let loopStart = Date()
                    while let sample = videoOutput.copyNextSampleBuffer() {
                        try Task.checkCancellation()
                        guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                        let time = CMSampleBufferGetPresentationTimeStamp(sample)
                        let scaled = try await scaler.scale(buffer, time: time)
                        try await Self.waitUntilReady(videoInput, writer: writer)
                        guard adaptor.append(scaled, withPresentationTime: time) else {
                            throw ConverterError.writer(writer.error)
                        }
                        count += 1
                        let done = min(max((time - timeRange.start).seconds / max(timeRange.duration.seconds, 0.001), 0), 1)
                        let elapsed = Date().timeIntervalSince(loopStart)
                        progress(ConversionProgress(
                            fraction: done, frames: count,
                            fps: elapsed > 0 ? Double(count) / elapsed : 0,
                            secondsLeft: done > 0.01 && elapsed > 1 ? elapsed * (1 - done) / done : nil))
                    }
                    videoInput.markAsFinished()
                    return count
                }
                for (out, input) in audioPairs {
                    group.addTask {
                        while let sample = out.copyNextSampleBuffer() {
                            try await Self.waitUntilReady(input, writer: writer)
                            guard input.append(sample) else { throw ConverterError.writer(writer.error) }
                        }
                        input.markAsFinished()
                        return 0
                    }
                }
                return try await group.reduce(0, +)
            }
            if reader.status == .failed { throw ConverterError.reader(reader.error) }
            await writer.finishWriting()
            if writer.status != .completed { throw ConverterError.writer(writer.error) }
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: output)
            throw error
        }

        let bytes = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
        return ConversionReport(scalerUsed: kind, sourceSize: sourceSize, outputSize: scaler.outputSize,
                                frames: frames, seconds: Date().timeIntervalSince(started), outputBytes: bytes)
    }

    private static func waitUntilReady(_ input: AVAssetWriterInput, writer: AVAssetWriter) async throws {
        while !input.isReadyForMoreMediaData {
            if writer.status == .failed { throw ConverterError.writer(writer.error) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

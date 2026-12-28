@preconcurrency import AVFoundation
import CoreMedia
import Foundation

public struct TestClipReport: Sendable {
    /// The part that was converted, in the original's time.
    public var clip: TestClip
    public var clipBytes: Int64
    /// Estimated size of the whole result (of the trimmed part, if trimmed).
    public var estimatedBytes: Int64
    public var outputSize: CGSize
    /// Set if the whole result will lose its Dolby Vision, like this clip.
    public var dolbyVisionWarning: String?
}

extension Converter {
    /// Converts a test clip exactly as the whole movie would be, from `position` (seconds in the original).
    /// `unpacked`: for an MKV (etc.), the copy made by `FFmpeg.makePreview`. It isn't deleted.
    public func convertTestClip(input: URL, unpacked: URL? = nil, output: URL, options: ConversionOptions, position: Double,
                                log: @escaping @Sendable (String) -> Void = { _ in },
                                progress: @escaping @Sendable (ConversionProgress) -> Void = { _ in })
        async throws -> TestClipReport {
        let asset = AVURLAsset(url: unpacked ?? input)
        let duration = try await asset.load(.duration)
        let whole = options.keptRange(for: duration)
        let clip = TestClip(position: position, from: whole.start.seconds, to: whole.end.seconds)

        var options = options
        options.testClip = clip
        options.unpackedSource = unpacked
        // Only picture, sound and size matter here.
        options.includeSubtitles = false
        options.metadata = OutputMetadata()
        options.playThroughCheck = false
        let report = try await convert(input: input, output: output, options: options, log: log, progress: progress)

        let result = AVURLAsset(url: output)
        let clipSeconds = try await result.load(.duration).seconds
        var videoBytes: Int64 = 0
        if let track = try await result.loadTracks(withMediaType: .video).first {
            videoBytes = try await track.load(.totalSampleDataLength)
        }
        var sourceClipRate = 0.0, sourceAverageRate = 0.0
        if options.rateControl == .quality, let track = try await asset.loadTracks(withMediaType: .video).first {
            sourceAverageRate = Double(try await track.load(.totalSampleDataLength)) / max(duration.seconds, 0.001)
            sourceClipRate = Double(try Self.videoBytes(of: track, in: asset, range: options.timeRange(for: duration)))
                / max(clip.seconds, 0.001)
        }
        let measured = TestClip.Measured(videoBytes: videoBytes, otherBytes: max(report.outputBytes - videoBytes, 0),
                                         clipSeconds: clipSeconds, sourceClipRate: sourceClipRate,
                                         sourceAverageRate: sourceAverageRate)
        let estimate = TestClip.estimatedBytes(measured, fullSeconds: whole.duration.seconds,
                                               videoBitrate: options.rateControl == .quality ? nil : options.videoBitrate)
        return TestClipReport(clip: clip, clipBytes: report.outputBytes, estimatedBytes: estimate,
                              outputSize: report.outputSize, dolbyVisionWarning: report.dolbyVisionWarning)
    }

    /// Bytes of compressed picture in part of a file. Nothing is decoded, so this only takes a moment.
    private static func videoBytes(of track: AVAssetTrack, in asset: AVAsset, range: CMTimeRange) throws -> Int {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw ConverterError.reader(reader.error) }
        defer { reader.cancelReading() }
        var bytes = 0
        while let sample = autoreleasepool(invoking: { output.copyNextSampleBuffer() }) {
            try Task.checkCancellation()
            // The reader starts at the key frame before the range; those frames aren't in the clip.
            let time = CMSampleBufferGetPresentationTimeStamp(sample)
            if time >= range.start, time < range.end { bytes += CMSampleBufferGetTotalSampleSize(sample) }
        }
        return bytes
    }
}

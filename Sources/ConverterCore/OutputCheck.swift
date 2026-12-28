@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Checks a converted file thoroughly, so its original can be moved away with confidence.
/// The quick check every conversion gets (length, has video) stays in `Converter.verify`.
public enum OutputCheck {
    /// What a finished conversion should contain.
    public struct Expected: Codable, Equatable, Sendable {
        /// Length in seconds.
        public var seconds: Double
        /// Video frames written.
        public var frames: Int
        /// Encoded picture size in pixels.
        public var width: Int
        public var height: Int
        public var audioTracks: Int
        /// nil for files converted before Convertor kept chapters: whether they had any isn't known.
        public var chapters: Int?
        /// nil in results saved before HDR was supported.
        public var range: DynamicRange?

        public init(seconds: Double, frames: Int, width: Int, height: Int, audioTracks: Int, chapters: Int? = nil,
                    range: DynamicRange? = nil) {
            self.seconds = seconds
            self.frames = frames
            self.width = width
            self.height = height
            self.audioTracks = audioTracks
            self.chapters = chapters
            self.range = range
        }
    }

    /// Streams: length, picture size, and number of audio tracks and chapters. Takes about a second.
    public static func streams(_ url: URL, expected: Expected) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let tolerance = max(1.0, expected.seconds * 0.01)
        guard duration.isFinite, abs(duration - expected.seconds) <= tolerance else {
            throw failure(String(format: "it is %.1f s long, expected %.1f s", duration, expected.seconds))
        }
        guard let video = try await asset.loadTracks(withMediaType: .video).first else {
            throw failure("it has no video")
        }
        if let format = try await video.load(.formatDescriptions).first {
            let size = CMVideoFormatDescriptionGetDimensions(format)
            guard Int(size.width) == expected.width, Int(size.height) == expected.height else {
                throw failure("the picture is \(size.width)×\(size.height), expected \(expected.width)×\(expected.height)")
            }
            if let range = expected.range { try checkRange(format, expected: range) }
        }
        let audio = try await asset.loadTracks(withMediaType: .audio).count
        guard audio == expected.audioTracks else {
            throw failure("it has \(audio) audio track\(audio == 1 ? "" : "s"), expected \(expected.audioTracks)")
        }
        if let chapters = expected.chapters, chapters > 0 {
            let found = try await SourceInfo.read(url).chapters.count
            guard found >= chapters else { throw failure("it has \(found) of \(chapters) chapters") }
        }
    }

    /// HDR that lost its mark would look grey and washed out, so such a file must never pass.
    static func checkRange(_ format: CMFormatDescription, expected: DynamicRange) throws {
        let found = DynamicRange(transfer: CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String)
        guard found == expected else {
            throw failure("the picture is \(found.displayName), expected \(expected.displayName)")
        }
    }

    /// Play-through: decodes every video frame and all the sound once, without showing anything.
    /// Fails if the decoder reports damage or frames are missing. `progress` gets (fraction, frames, fps).
    /// Returns the seconds it took.
    @discardableResult
    public static func playThrough(_ url: URL, expected: Expected,
                                   progress: @escaping @Sendable (Double, Int, Double) -> Void = { _, _, _ in })
        async throws -> Double {
        let started = Date()
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw failure("it has no video")
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let video = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        video.alwaysCopiesSampleData = false
        reader.add(video)
        var sound: [AVAssetReaderTrackOutput] = []
        for track in audioTracks {
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            sound.append(output)
        }
        guard reader.startReading() else { throw failure("it can't be opened (\(reader.error?.localizedDescription ?? "unknown error"))") }

        let total = max(expected.seconds, 0.001)
        // Last picture time reached, to say where a damaged file stops.
        let reached = LastTime()
        let frames: Int
        do {
            // Every track is read at the same time, as the reader expects.
            frames = try await withThrowingTaskGroup(of: Int.self) { group in
                group.addTask {
                    var count = 0
                    var lastReport = Date.distantPast
                    while let sample = autoreleasepool(invoking: { video.copyNextSampleBuffer() }) {
                        try Task.checkCancellation()
                        guard CMSampleBufferGetImageBuffer(sample) != nil else { continue }
                        count += 1
                        let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                        if time.isFinite { reached.set(time) }
                        if Date().timeIntervalSince(lastReport) >= 0.25 {
                            lastReport = Date()
                            let elapsed = Date().timeIntervalSince(started)
                            progress(min(max(time / total, 0), 1), count, elapsed > 0 ? Double(count) / elapsed : 0)
                        }
                    }
                    return count
                }
                for output in sound {
                    group.addTask {
                        while autoreleasepool(invoking: { output.copyNextSampleBuffer() }) != nil {
                            try Task.checkCancellation()
                        }
                        return 0
                    }
                }
                return try await group.reduce(0, +)
            }
        } catch {
            reader.cancelReading()
            throw error
        }
        if reader.status == .failed {
            throw failure("it stops playing at about \(clock(reached.value)) (\(reader.error?.localizedDescription ?? "decoding error"))")
        }
        let allowed = max(2, expected.frames / 500)
        guard frames > 0, frames >= expected.frames - allowed else {
            throw failure("only \(frames) of \(expected.frames) frames play")
        }
        return Date().timeIntervalSince(started)
    }

    private static func failure(_ why: String) -> ConverterError { .verificationFailed(why) }

    /// "1:02:03" or "2:03".
    static func clock(_ seconds: Double) -> String {
        let total = Int(max(seconds, 0))
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private final class LastTime: @unchecked Sendable {
        private let lock = NSLock()
        private var time: Double = 0
        func set(_ value: Double) { lock.lock(); time = value; lock.unlock() }
        var value: Double { lock.lock(); defer { lock.unlock() }; return time }
    }
}

import Foundation

/// A short piece of a movie converted first, to judge the picture and estimate the whole file's size.
public struct TestClip: Equatable, Sendable {
    /// How long a test clip is, in seconds (shorter if the movie is).
    public static let length = 30.0

    /// Where the clip starts in the original, and how long it is, in seconds.
    public var start: Double
    public var seconds: Double

    public init(start: Double, seconds: Double) {
        self.start = start
        self.seconds = seconds
    }

    /// The clip for a movie kept from `from` to `to`: it starts at `position`, or earlier if there isn't
    /// enough left after it. Nobody wants to judge the opening logo, so a position still at the very
    /// start means the middle.
    public init(position: Double, from: Double, to: Double) {
        let total = max(to - from, 0)
        let seconds = min(Self.length, total)
        let wanted = position <= from + 0.05 ? from + (total - seconds) / 2 : position
        self.init(start: min(max(wanted, from), to - seconds), seconds: seconds)
    }

    /// What was measured on the clip and its original, for the estimate.
    public struct Measured: Equatable, Sendable {
        /// Bytes of picture in the clip, and of everything else (sound, overhead).
        public var videoBytes: Int64
        public var otherBytes: Int64
        public var clipSeconds: Double
        /// Picture data per second in the original: within the clip, and over the whole movie.
        public var sourceClipRate: Double
        public var sourceAverageRate: Double

        public init(videoBytes: Int64, otherBytes: Int64, clipSeconds: Double,
                    sourceClipRate: Double, sourceAverageRate: Double) {
            self.videoBytes = videoBytes
            self.otherBytes = otherBytes
            self.clipSeconds = clipSeconds
            self.sourceClipRate = sourceClipRate
            self.sourceAverageRate = sourceAverageRate
        }
    }

    /// Estimated size of `fullSeconds` of the movie.
    ///
    /// With constant quality a busy scene takes more data than a calm one, so 30 seconds alone say little
    /// about a whole film. The original shows how busy the clip is compared with the rest: if it spends
    /// twice its average there, the clip is taken to be twice as big as average too. With a chosen bit
    /// rate (`videoBitrate`, bits/s) the picture's size simply follows from it.
    public static func estimatedBytes(_ measured: Measured, fullSeconds: Double, videoBitrate: Int? = nil) -> Int64 {
        guard measured.clipSeconds > 0, fullSeconds > 0 else { return 0 }
        let scale = fullSeconds / measured.clipSeconds
        let video: Double
        if let videoBitrate {
            video = Double(videoBitrate) / 8 * fullSeconds
        } else {
            var busyness = 1.0
            if measured.sourceClipRate > 0, measured.sourceAverageRate > 0 {
                // Limited, so a black or very unusual clip can't give an absurd result.
                busyness = min(max(measured.sourceClipRate / measured.sourceAverageRate, 0.25), 4)
            }
            video = Double(measured.videoBytes) * scale / busyness
        }
        return Int64(video + Double(measured.otherBytes) * scale)
    }
}

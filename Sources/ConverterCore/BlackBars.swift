@preconcurrency import AVFoundation
import CoreGraphics
import Foundation

/// Finds black bars that are part of the picture itself (letterbox top/bottom, pillarbox left/right).
///
/// Looks at 12 frames spread over the film and keeps only what is black in every one of them, so a
/// bright scene, a fade or subtitles drawn into a bar mean less (or no) cropping, never too much.
enum BlackBars {
    /// Pixels brighter than this (0-255 luma) count as picture. Black bars sit around 16.
    private static let threshold: UInt8 = 32
    /// A row or column is "black" if at most this share of its pixels is brighter (noise, logos).
    private static let allowedBright = 0.005

    /// Returns the area to keep, in source pixels with the origin at the top left, or nil if there
    /// are no bars worth removing.
    static func detect(asset: AVAsset, sourceSize: CGSize, timeRange: CMTimeRange) async throws -> CGRect? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = false
        generator.apertureMode = .encodedPixels
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

        let duration = timeRange.duration.seconds
        guard duration.isFinite, duration > 0 else { return nil }
        var top = Int.max, bottom = Int.max, left = Int.max, right = Int.max
        var imageSize = CGSize.zero
        var usable = 0

        for i in 0..<12 {
            try Task.checkCancellation()
            // From 8 % to 92 % of the running time: skips titles and credits.
            let seconds = timeRange.start.seconds + duration * (0.08 + 0.84 * Double(i) / 11)
            guard let image = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image,
                  let bars = bars(in: image) else { continue }
            imageSize = CGSize(width: image.width, height: image.height)
            top = min(top, bars.top); bottom = min(bottom, bars.bottom)
            left = min(left, bars.left); right = min(right, bars.right)
            usable += 1
        }
        guard usable >= 4, imageSize.width > 0 else { return nil }

        // Back to source pixels; 2 extra pixels per cropped side remove the soft edge of the bar.
        let sx = sourceSize.width / imageSize.width
        let sy = sourceSize.height / imageSize.height
        func edge(_ bar: Int, _ scale: CGFloat, _ length: CGFloat) -> CGFloat {
            let pixels = CGFloat(bar) * scale
            return pixels >= length * 0.01 ? Geometry.even(pixels + 2) : 0 // ignore slivers under 1 %
        }
        let t = edge(top, sy, sourceSize.height), b = edge(bottom, sy, sourceSize.height)
        let l = edge(left, sx, sourceSize.width), r = edge(right, sx, sourceSize.width)
        guard t + b + l + r > 0 else { return nil }
        let keep = CGRect(x: l, y: t, width: sourceSize.width - l - r, height: sourceSize.height - t - b)
        // Never keep less than a third of the picture: something went wrong if so.
        guard keep.width >= sourceSize.width / 3, keep.height >= sourceSize.height / 3 else { return nil }
        return keep
    }

    /// Bar thickness on each side of one frame, in image pixels; nil for an (almost) black frame.
    private static func bars(in image: CGImage) -> (top: Int, bottom: Int, left: Int, right: Int)? {
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width,
                                          space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        func rowIsBlack(_ y: Int) -> Bool {
            var bright = 0
            for x in 0..<width where pixels[y * width + x] > threshold { bright += 1 }
            return Double(bright) <= Double(width) * allowedBright
        }
        func columnIsBlack(_ x: Int) -> Bool {
            var bright = 0
            for y in 0..<height where pixels[y * width + x] > threshold { bright += 1 }
            return Double(bright) <= Double(height) * allowedBright
        }

        // The bitmap's first row is the top of the picture.
        var top = 0
        while top < height / 2 && rowIsBlack(top) { top += 1 }
        guard top < height / 2 else { return nil } // dark frame, tells us nothing
        var bottom = 0
        while bottom < height / 2 && rowIsBlack(height - 1 - bottom) { bottom += 1 }
        var left = 0
        while left < width / 2 && columnIsBlack(left) { left += 1 }
        var right = 0
        while right < width / 2 && columnIsBlack(width - 1 - right) { right += 1 }
        return (top, bottom, left, right)
    }
}

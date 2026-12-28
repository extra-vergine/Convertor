import CoreGraphics
import CoreVideo
import Foundation
import VideoToolbox

public enum ConverterError: LocalizedError {
    case noVideoTrack
    case inputMissing(URL)
    case insufficientSpace(needed: Int64, available: Int64)
    case skipped(String)
    /// Skipped because of its video format. `format` is short, for counting: "VP9".
    case unsupported(format: String, why: String)
    case verificationFailed(String)
    case ffmpeg(String)
    case ffmpegMissing(String)
    case filter(String)
    case outputExists(URL)
    case pixelBuffer(CVReturn)
    case videoToolbox(String, OSStatus)
    case superResolutionUnavailable(String)
    case reader(Error?)
    case writer(Error?)

    public var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "The file has no video track."
        case .inputMissing(let url): return "\(url.lastPathComponent) can't be found. Was it moved, renamed or deleted?"
        case .insufficientSpace(let needed, let available):
            let f = ByteCountFormatter()
            return "Not enough free space: needs about \(f.string(fromByteCount: needed)), \(f.string(fromByteCount: available)) free."
        case .skipped(let why): return "Skipped: \(why)."
        case .unsupported(_, let why): return "Skipped: \(why)."
        case .verificationFailed(let why): return "The converted file failed its check: \(why)."
        case .ffmpegMissing(let ext): return "FFmpeg is needed for .\(ext) files and isn't in this build of Convertor. Build it with scripts/mac.sh ffmpeg, rebuild the app, then Retry Failed."
        case .filter(let message): return "Filter problem: \(message)"
        case .ffmpeg(let message): return "FFmpeg couldn't read the file: \(message)"
        case .outputExists(let url): return "\(url.path) already exists."
        case .pixelBuffer(let status): return "Could not allocate a pixel buffer (CVReturn \(status))."
        case .videoToolbox(let call, let status): return "\(call) failed (OSStatus \(status))."
        case .superResolutionUnavailable(let why): return "ML super resolution unavailable: \(why)"
        case .reader(let error): return "Reading failed: \(error?.localizedDescription ?? "unknown error")"
        case .writer(let error): return "Writing failed: \(error?.localizedDescription ?? "unknown error")"
        }
    }
}

enum Geometry {
    static func even(_ value: CGFloat) -> CGFloat { CGFloat(Int((value / 2).rounded()) * 2) }

    static func even(_ size: CGSize) -> CGSize { CGSize(width: even(size.width), height: even(size.height)) }

    /// Largest size with the source's aspect ratio that fits inside `box`, rounded to even numbers.
    static func fit(_ source: CGSize, in box: CGSize) -> CGSize {
        let ratio = min(box.width / source.width, box.height / source.height)
        return even(CGSize(width: source.width * ratio, height: source.height * ratio))
    }
}

/// A CVPixelBufferPool backed by IOSurface, so buffers can move between the
/// decoder, GPU, Neural Engine and Media Engine without copies.
final class BufferPool {
    private let pool: CVPixelBufferPool

    init(attributes: [String: Any]) throws {
        var attributes = attributes
        attributes[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        attributes[kCVPixelBufferMetalCompatibilityKey as String] = true
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else { throw ConverterError.pixelBuffer(status) }
        self.pool = pool
    }

    convenience init(width: Int, height: Int, pixelFormat: OSType) throws {
        try self.init(attributes: [
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        ])
    }

    func makeBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw ConverterError.pixelBuffer(status) }
        return buffer
    }
}

/// Hardware pixel copy, format conversion and (simple) scaling via VideoToolbox.
final class PixelTransfer {
    private let session: VTPixelTransferSession
    private let crop: CGRect?
    private let range: DynamicRange

    /// `crop`: the part of each source frame to use, in pixels from the top left (nil = all of it).
    /// `range`: HDR frames come out as BT.2020 with the same brightness curve, never flattened.
    init(crop: CGRect? = nil, range: DynamicRange = .sdr) throws {
        var session: VTPixelTransferSession?
        let status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        guard status == noErr, let session else {
            throw ConverterError.videoToolbox("VTPixelTransferSessionCreate", status)
        }
        // Cropping works through each frame's clean-aperture tag, which this mode honours.
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode,
                             value: crop == nil ? kVTScalingMode_Normal : kVTScalingMode_CropSourceToCleanAperture)
        if range.isHDR {
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries,
                                 value: kCVImageBufferColorPrimaries_ITU_R_2020)
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationTransferFunction,
                                 value: range.transfer)
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                                 value: kCVImageBufferYCbCrMatrix_ITU_R_2020)
        }
        self.crop = crop
        self.range = range
        self.session = session
    }

    func transfer(_ source: CVPixelBuffer, to destination: CVPixelBuffer) throws {
        if let crop {
            // Clean aperture = size + offset of its centre from the frame centre (y grows downward).
            let width = CGFloat(CVPixelBufferGetWidth(source)), height = CGFloat(CVPixelBufferGetHeight(source))
            let aperture: [String: Any] = [
                kCVImageBufferCleanApertureWidthKey as String: crop.width,
                kCVImageBufferCleanApertureHeightKey as String: crop.height,
                kCVImageBufferCleanApertureHorizontalOffsetKey as String: crop.midX - width / 2,
                kCVImageBufferCleanApertureVerticalOffsetKey as String: crop.midY - height / 2,
            ]
            CVBufferSetAttachment(source, kCVImageBufferCleanApertureKey, aperture as CFDictionary, .shouldPropagate)
        }
        let status = VTPixelTransferSessionTransferImage(session, from: source, to: destination)
        guard status == noErr else { throw ConverterError.videoToolbox("VTPixelTransferSessionTransferImage", status) }
        CVBufferPropagateAttachments(source, destination)
        if range.isHDR {
            CVBufferSetAttachment(destination, kCVImageBufferColorPrimariesKey,
                                  kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(destination, kCVImageBufferTransferFunctionKey, range.transfer, .shouldPropagate)
            CVBufferSetAttachment(destination, kCVImageBufferYCbCrMatrixKey,
                                  kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
        // The output is already cropped; don't let the tag reach the file.
        if crop != nil { CVBufferRemoveAttachment(destination, kCVImageBufferCleanApertureKey) }
    }

    deinit { VTPixelTransferSessionInvalidate(session) }
}

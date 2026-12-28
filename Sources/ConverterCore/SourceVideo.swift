@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// The brightness range of a picture.
public enum DynamicRange: String, Codable, Sendable {
    case sdr
    /// PQ (SMPTE ST 2084), with or without mastering information. The HDR of 4K Blu-rays and streaming.
    case hdr10
    /// Hybrid Log-Gamma. TV broadcasts and iPhones.
    case hlg

    public var isHDR: Bool { self != .sdr }

    public var displayName: String {
        switch self {
        case .sdr: "SDR"
        case .hdr10: "HDR10"
        case .hlg: "HLG"
        }
    }

    /// From a Core Media/Core Video transfer function tag. Anything that isn't PQ or HLG is SDR.
    init(transfer: String?) {
        if transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String {
            self = .hdr10
        } else if transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String {
            self = .hlg
        } else {
            self = .sdr
        }
    }

    /// The transfer function tag; SDR output is always BT.709.
    var transfer: CFString {
        switch self {
        case .sdr: kCVImageBufferTransferFunction_ITU_R_709_2
        case .hdr10: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case .hlg: kCVImageBufferTransferFunction_ITU_R_2100_HLG
        }
    }

    /// Color tags for the encoder: BT.709 for SDR, BT.2020 for HDR.
    var writerColor: [String: String] {
        switch self {
        case .sdr: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        case .hdr10: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                      AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                      AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        case .hlg: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        }
    }
}

/// How a file is marked as Dolby Vision (the "dvcC"/"dvvC" configuration record).
public struct DolbyVision: Equatable, Sendable {
    public var profile: Int
    /// What the picture is without Dolby Vision: 0 = nothing usable, 1 and 6 = HDR10, 2 = SDR, 4 = HLG.
    public var compatibility: Int

    public init(profile: Int, compatibility: Int) {
        self.profile = profile
        self.compatibility = compatibility
    }

    /// Bytes 0-1: version. Then 7 bits profile, 6 bits level, 3 flags, 4 bits compatibility.
    init?(record: Data) {
        let bytes = [UInt8](record)
        guard bytes.count >= 5 else { return nil }
        profile = Int(bytes[2] >> 1)
        compatibility = Int(bytes[4] >> 4)
    }

    /// False for profile 5 (streaming): its colors only make sense to a Dolby Vision player.
    /// Profile 7 (4K Blu-ray) always has an HDR10 picture.
    public var hasOrdinaryPicture: Bool { compatibility != 0 || profile == 7 }

    /// The range of the ordinary picture, for files that leave out the color tags.
    var ordinaryRange: DynamicRange? {
        if profile == 7 { return .hdr10 }
        return switch compatibility {
        case 1, 6: .hdr10
        case 2: .sdr
        case 4: .hlg
        default: nil
        }
    }

    static var unsupported: ConverterError {
        .unsupported(format: "Dolby Vision only",
                     why: "it has a Dolby Vision picture only, with no HDR10 or HLG picture to keep")
    }
}

/// What the picture of a source is made of, so the output can keep it.
struct SourceVideo {
    var range: DynamicRange = .sdr
    var bitDepth = 8
    var dolbyVision: DolbyVision?
    /// HDR10 mastering display and brightness information, in the binary form the encoder takes.
    var masteringDisplay: Data?
    var contentLight: Data?

    /// 8-bit sources stay 8-bit until they're scaled; everything else is decoded to 10-bit.
    var pixelFormat: OSType {
        bitDepth > 8 || range.isHDR
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    /// `dolbyVision`: from FFmpeg when the file was unpacked (the unpacked copy isn't marked any more).
    static func inspect(asset: AVAsset, track: AVAssetTrack, format: CMFormatDescription,
                        dolbyVision: DolbyVision?) async throws -> SourceVideo {
        var info = SourceVideo()
        let atoms = Self.atoms(format)
        info.dolbyVision = dolbyVision ?? Self.dolbyVision(in: format)
        info.bitDepth = bitDepth(codec: CMFormatDescriptionGetMediaSubType(format), atoms: atoms)
        var transfer = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        info.masteringDisplay = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_MasteringDisplayColorVolume) as? Data
        info.contentLight = CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_ContentLightLevelInfo) as? Data
        // Many MKV files have this only inside the video stream, where the decoder finds it.
        if info.bitDepth > 8, transfer == nil || info.masteringDisplay == nil || info.contentLight == nil {
            let tags = try await firstFrameTags(asset: asset, track: track)
            transfer = transfer ?? tags[kCVImageBufferTransferFunctionKey as String] as? String
            info.masteringDisplay = info.masteringDisplay
                ?? tags[kCVImageBufferMasteringDisplayColorVolumeKey as String] as? Data
            info.contentLight = info.contentLight ?? tags[kCVImageBufferContentLightLevelInfoKey as String] as? Data
        }
        info.range = transfer == nil ? info.dolbyVision?.ordinaryRange ?? .sdr : DynamicRange(transfer: transfer)
        return info
    }

    /// Encoder settings that keep the HDR information.
    var compressionSettings: [String: Any] {
        guard range.isHDR else { return [:] }
        var settings: [String: Any] = [
            kVTCompressionPropertyKey_HDRMetadataInsertionMode as String: kVTHDRMetadataInsertionMode_Auto as String,
            // Scaling and cropping change the frames, so per-frame information (the Dolby Vision of
            // iPhones) must be worked out again rather than copied.
            kVTCompressionPropertyKey_PreserveDynamicHDRMetadata as String: false,
        ]
        if range == .hdr10 {
            if let masteringDisplay {
                settings[kVTCompressionPropertyKey_MasteringDisplayColorVolume as String] = masteringDisplay
            }
            if let contentLight {
                settings[kVTCompressionPropertyKey_ContentLightLevelInfo as String] = contentLight
            }
        }
        return settings
    }

    private static func firstFrameTags(asset: AVAsset, track: AVAssetTrack) async throws -> [String: Any] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        ])
        guard reader.canAdd(output) else { return [:] }
        reader.add(output)
        // A file that can't be read fails with a proper message when the conversion starts.
        guard reader.startReading() else { return [:] }
        defer { reader.cancelReading() }
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            return CVBufferCopyAttachments(buffer, .shouldPropagate) as? [String: Any] ?? [:]
        }
        return [:]
    }

    // MARK: Reading the file's description

    private static func atoms(_ format: CMFormatDescription) -> [String: Any] {
        CMFormatDescriptionGetExtension(
            format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any] ?? [:]
    }

    static func dolbyVision(in format: CMFormatDescription) -> DolbyVision? {
        let atoms = atoms(format)
        for key in ["dvvC", "dvcC"] {
            if let record = atoms[key] as? Data, let found = DolbyVision(record: record) { return found }
        }
        // These codec types mean Dolby Vision without an ordinary picture.
        return ["dvh1", "dvhe"].contains(VideoFormat.fourCC(CMFormatDescriptionGetMediaSubType(format)))
            ? DolbyVision(profile: 5, compatibility: 0) : nil
    }

    /// `format` with the Dolby Vision mark and the viewing environment (the room's brightness, from iPhones)
    /// that `original` has and `format` doesn't. nil if nothing is missing.
    static func restoringHDRMarks(from original: CMFormatDescription,
                                  in format: CMFormatDescription) throws -> CMFormatDescription? {
        var extensions = CMFormatDescriptionGetExtensions(format) as? [String: Any] ?? [:]
        var changed = false
        let originalAtoms = atoms(original)
        var atoms = atoms(format)
        for key in ["dvvC", "dvcC"] where atoms[key] == nil {
            if let record = originalAtoms[key] { atoms[key] = record; changed = true }
        }
        extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = atoms
        let ambient = kCMFormatDescriptionExtension_AmbientViewingEnvironment
        if extensions[ambient as String] == nil,
           let value = CMFormatDescriptionGetExtension(original, extensionKey: ambient) {
            extensions[ambient as String] = value
            changed = true
        }
        guard changed else { return nil }
        // A copy of the description as it is in the file. AVFoundation would write that instead of the new one.
        extensions[kCMFormatDescriptionExtension_VerbatimSampleDescription as String] = nil
        let size = CMVideoFormatDescriptionGetDimensions(format)
        var restored: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: nil, codecType: CMFormatDescriptionGetMediaSubType(format), width: size.width,
            height: size.height, extensions: extensions as CFDictionary, formatDescriptionOut: &restored)
        guard status == noErr else { throw ConverterError.videoToolbox("CMVideoFormatDescriptionCreate", status) }
        return restored
    }

    static func bitDepth(codec: FourCharCode, atoms: [String: Any]) -> Int {
        switch VideoFormat.fourCC(codec) {
        case "hvc1", "hev1", "dvh1", "dvhe":
            guard let record = (atoms["hvcC"] as? Data).map([UInt8].init), record.count > 17 else { return 8 }
            return 8 + Int(record[17] & 7)
        case "avc1", "avc3":
            guard let record = (atoms["avcC"] as? Data).map([UInt8].init), record.count > 1 else { return 8 }
            return record[1] >= 110 ? 10 : 8 // High 10, High 4:2:2 and High 4:4:4
        case "av01":
            guard let record = (atoms["av1C"] as? Data).map([UInt8].init), record.count > 2 else { return 8 }
            return record[2] & 0x40 != 0 ? 10 : 8
        case "apch", "apcn", "apcs", "apco", "ap4h", "ap4x", "aprn", "aprh":
            return 10
        default:
            return 8
        }
    }
}

/// Names of video formats, for messages.
public enum VideoFormat {
    static func fourCC(_ code: FourCharCode) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, as: UTF8.self)
    }

    /// `codec`: FFmpeg's name ("vp9") or a four-character code ("vp09").
    static func name(_ codec: String) -> String {
        switch codec.lowercased() {
        case "vc1", "vc-1", "wvc1": "VC-1"
        case "wmv1", "wmv2", "wmv3": "Windows Media Video"
        case "vp9", "vp09": "VP9"
        case "vp8", "vp08": "VP8"
        case "msmpeg4v1", "msmpeg4v2", "msmpeg4v3", "div3": "DivX 3"
        case "flv1": "Flash Video"
        case "rv10", "rv20", "rv30", "rv40": "RealVideo"
        case "theora": "Theora"
        case "mjpeg", "jpeg": "Motion JPEG"
        case "h264", "avc1", "avc3": "this kind of H.264"
        case "hevc", "hvc1", "hev1": "this kind of HEVC"
        case let other: other.trimmingCharacters(in: .whitespaces).uppercased()
        }
    }

    static func unsupported(_ codec: String) -> ConverterError {
        let name = name(codec)
        return .unsupported(format: name, why: "\(name) video isn't supported")
    }

    /// "3 files skipped, because Convertor can't convert their video format: 2 VP9, 1 VC-1."
    /// `formats`: one entry per skipped file. nil if there are none.
    public static func skippedSummary(_ formats: [String]) -> String? {
        guard !formats.isEmpty else { return nil }
        let counts = Dictionary(grouping: formats, by: { $0 }).mapValues(\.count)
            .sorted { ($1.value, $0.key) < ($0.value, $1.key) }
        let list = counts.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
        return formats.count == 1
            ? "1 file skipped, because Convertor can't convert its video format: \(list)."
            : "\(formats.count) files skipped, because Convertor can't convert their video format: \(list)."
    }
}

@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import ConverterCore

@Suite struct DolbyVisionTests {
    @Test func readsTheConfigurationRecord() {
        // iPhone: profile 8, level 4, compatibility 4 (HLG).
        let iPhone = DolbyVision(record: Data([1, 0, 0x10, 0x25, 0x40]))
        #expect(iPhone == DolbyVision(profile: 8, compatibility: 4))
        #expect(iPhone?.ordinaryRange == .hlg)
        #expect(DolbyVision(record: Data([1, 0])) == nil)
    }

    @Test func onlyProfile5HasNoOrdinaryPicture() {
        #expect(!DolbyVision(profile: 5, compatibility: 0).hasOrdinaryPicture)
        #expect(DolbyVision(profile: 7, compatibility: 0).ordinaryRange == .hdr10)
        #expect(DolbyVision(profile: 7, compatibility: 6).hasOrdinaryPicture)
        #expect(DolbyVision(profile: 8, compatibility: 1).ordinaryRange == .hdr10)
    }

    @Test func readsFFprobe() throws {
        let json = """
        {"streams":[{"index":0,"codec_type":"video","codec_name":"hevc","side_data_list":[
          {"side_data_type":"Mastering display metadata","red_x":"34000/50000"},
          {"side_data_type":"DOVI configuration record","dv_version_major":1,"dv_profile":8,"dv_level":6,
           "rpu_present_flag":1,"dv_bl_signal_compatibility_id":1}]},
         {"index":1,"codec_type":"audio","codec_name":"eac3"}]}
        """
        #expect(try FFmpeg.dolbyVision(json: Data(json.utf8)) == DolbyVision(profile: 8, compatibility: 1))
        #expect(try FFmpeg.dolbyVision(json: Data(#"{"streams":[{"index":0,"codec_type":"video"}]}"#.utf8)) == nil)
    }
}

@Suite struct VideoFormatTests {
    @Test func countsSkippedFormats() {
        #expect(VideoFormat.skippedSummary([]) == nil)
        #expect(VideoFormat.skippedSummary(["VP9"])
                == "1 file skipped, because Convertor can't convert its video format: 1 VP9.")
        #expect(VideoFormat.skippedSummary(["VC-1", "VP9", "VP9"])
                == "3 files skipped, because Convertor can't convert their video format: 2 VP9, 1 VC-1.")
    }

    @Test func namesFormats() {
        #expect(VideoFormat.name("vc1") == "VC-1")
        #expect(VideoFormat.name("wmv3") == "Windows Media Video")
        #expect(VideoFormat.name("vp09") == "VP9")
        #expect(VideoFormat.name("dnxhd") == "DNXHD")
    }

    @Test func readsBitDepth() {
        var hvcC = Data(count: 23)
        #expect(SourceVideo.bitDepth(codec: kCMVideoCodecType_HEVC, atoms: ["hvcC": hvcC]) == 8)
        hvcC[17] = 0xFA
        #expect(SourceVideo.bitDepth(codec: kCMVideoCodecType_HEVC, atoms: ["hvcC": hvcC]) == 10)
        #expect(SourceVideo.bitDepth(codec: kCMVideoCodecType_H264, atoms: ["avcC": Data([1, 100, 0, 40])]) == 8)
        #expect(SourceVideo.bitDepth(codec: kCMVideoCodecType_H264, atoms: ["avcC": Data([1, 110, 0, 40])]) == 10)
    }
}

/// Converts small generated movies for real and checks what comes out.
@Suite(.serialized) struct HDRConversionTests {
    // P3 mastering display, 1000 nits peak; brightest pixel 1000, brightest average 400 nits.
    static let mastering = Data([0x33, 0xC2, 0x86, 0xC4, 0x1D, 0x4C, 0x0B, 0xB8, 0x84, 0xD0, 0x3E, 0x80,
                                 0x3D, 0x13, 0x40, 0x42, 0x00, 0x98, 0x96, 0x80, 0x00, 0x00, 0x00, 0x01])
    /// The viewing environment iPhones write: 314 lux, D65.
    static let ambient = Data([0x00, 0x2F, 0xE9, 0xA0, 0x3D, 0x13, 0x40, 0x42])
    static let light = Data([0x03, 0xE8, 0x01, 0x90])

    @Test(arguments: [ScalerKind.hardware, .lanczos, .none], [DynamicRange.sdr, .hdr10, .hlg])
    func keepsRangeAndLevels(scaler: ScalerKind, range: DynamicRange) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("in.mov"), output = folder.appendingPathComponent("out.mov")
        try await Self.makeMovie(input, range: range)
        // A subtitle file sends the result through FFmpeg and a new header too; HDR must survive both.
        try "1\n00:00:00,000 --> 00:00:00,400\nHello\n"
            .write(to: folder.appendingPathComponent("in.srt"), atomically: true, encoding: .utf8)

        var options = ConversionOptions()
        options.scaler = scaler
        options.targetBox = scaler == .none ? nil : CGSize(width: 1280, height: 720)
        options.quality = 0.9
        options.cropBlackBars = false
        options.playThroughCheck = true
        let report = try await Converter().convert(input: input, output: output, options: options)
        #expect(report.range == range)
        #expect(report.playedThrough)

        let track = try #require(try await AVURLAsset(url: output).loadTracks(withMediaType: .video).first)
        let format = try #require(try await track.load(.formatDescriptions).first)
        let info = try await SourceVideo.inspect(asset: AVURLAsset(url: output), track: track, format: format, dolbyVision: nil)
        #expect(info.bitDepth == 10)
        #expect(info.range == range)
        if range == .hdr10 {
            #expect(info.masteringDisplay == Self.mastering)
            #expect(info.contentLight == Self.light)
        }

        if range == .hlg {
            // Apple's encoder marks HLG as Dolby Vision 8.4, as iPhones do; the FFmpeg step must not lose that.
            let sourceTrack = try #require(try await AVURLAsset(url: input).loadTracks(withMediaType: .video).first)
            let source = try #require(try await sourceTrack.load(.formatDescriptions).first)
            #expect(SourceVideo.dolbyVision(in: source) == DolbyVision(profile: 8, compatibility: 4))
            #expect(info.dolbyVision == DolbyVision(profile: 8, compatibility: 4))
            #expect(!report.lostDolbyVision)
            let key = kCMFormatDescriptionExtension_AmbientViewingEnvironment
            #expect(CMFormatDescriptionGetExtension(source, extensionKey: key) as? Data == Self.ambient)
            #expect(CMFormatDescriptionGetExtension(format, extensionKey: key) as? Data == Self.ambient)
        }

        // The brightness steps must come out at the same levels: no tone mapping, no range change.
        let before = try await Self.levels(input), after = try await Self.levels(output)
        for (old, new) in zip(before, after) { #expect(abs(old - new) <= 6, "levels \(before) became \(after)") }
    }

    /// 640×360, 12 frames, 8 grey steps from left to right.
    static func makeMovie(_ url: URL, range: DynamicRange) async throws {
        var info = SourceVideo()
        info.range = range
        info.bitDepth = range.isHDR ? 10 : 8
        info.masteringDisplay = mastering
        info.contentLight = light
        var compression: [String: Any] = [
            AVVideoProfileLevelKey: (range.isHDR ? kVTProfileLevel_HEVC_Main10_AutoLevel
                                     : kVTProfileLevel_HEVC_Main_AutoLevel) as String,
            AVVideoQualityKey: 0.95,
        ]
        compression.merge(info.compressionSettings) { $1 }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: 640, AVVideoHeightKey: 360,
            AVVideoColorPropertiesKey: range.writerColor, AVVideoCompressionPropertiesKey: compression,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw ConverterError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        let pool = try BufferPool(width: 640, height: 360, pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        for n in 0..<12 {
            let buffer = try pool.makeBuffer()
            CVPixelBufferLockBaseAddress(buffer, [])
            for plane in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
                let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                    let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
                    for x in 0..<640 { row[x] = UInt16(plane == 0 ? 100 + 100 * (x / 80) : 512) << 6 }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, range.transfer, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, range.isHDR
                ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, range.isHDR
                ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            if range == .hlg {
                CVBufferSetAttachment(buffer, kCVImageBufferAmbientViewingEnvironmentKey, Self.ambient as CFData, .shouldPropagate)
            }
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(n), timescale: 24)) else {
                throw ConverterError.writer(writer.error)
            }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 12, timescale: 24))
        await writer.finishWriting()
        guard writer.status == .completed else { throw ConverterError.writer(writer.error) }
    }

    /// 10-bit luma in the middle of each grey step of the first frame.
    static func levels(_ url: URL) async throws -> [Int] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        ])
        reader.add(output)
        guard reader.startReading() else { throw ConverterError.reader(reader.error) }
        defer { reader.cancelReading() }
        let sample = try #require(output.copyNextSampleBuffer())
        let buffer = try #require(CMSampleBufferGetImageBuffer(sample))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let row = (CVPixelBufferGetBaseAddressOfPlane(buffer, 0)! + height / 2 * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0))
            .assumingMemoryBound(to: UInt16.self)
        return (0..<8).map { Int(row[width * (2 * $0 + 1) / 16] >> 6) }
    }
}

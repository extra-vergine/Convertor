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

/// How the HEVC encoder spends bits.
public enum RateControl: String, CaseIterable, Codable, Sendable {
    /// Constant quality (`quality`): simple scenes get fewer bits, complex ones more. Best for archiving.
    case quality
    /// Variable bit rate around `videoBitrate` on average.
    case variable
    /// Constant bit rate: `videoBitrate` all the time (predictable size; for streaming/old players).
    case constant
}

public enum AudioMode: String, CaseIterable, Codable, Sendable {
    /// Copy every audio track untouched (re-encoded to AAC only if the container can't hold it).
    case keep
    /// One stereo AAC track per source track.
    case aacStereo
    /// No audio.
    case none
}

/// Tags written into the output file. Empty fields are left out.
public struct OutputMetadata: Codable, Equatable, Sendable {
    public var title = ""
    public var artist = ""
    public var year = ""
    public var genre = ""
    public var comment = ""
    public var description = ""

    public init() {}

    public var isEmpty: Bool {
        [title, artist, year, genre, comment, description].allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// FFmpeg's names for the fields, for the subtitle step (which rewrites the file).
    var ffmpegPairs: [(String, String)] {
        [("title", title), ("artist", artist), ("date", year), ("genre", genre), ("comment", comment),
         ("description", description)]
            .map { ($0.0, $0.1.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.1.isEmpty }
    }

    /// Items for AVAssetWriter: QuickTime keys for .mov, iTunes keys for .mp4/.m4a.
    func items(for fileType: AVFileType) -> [AVMetadataItem] {
        let quickTime = fileType == .mov
        let fields: [(AVMetadataIdentifier, String)] = [
            (quickTime ? .quickTimeMetadataTitle : .iTunesMetadataSongName, title),
            (quickTime ? .quickTimeMetadataArtist : .iTunesMetadataArtist, artist),
            (quickTime ? .quickTimeMetadataYear : .iTunesMetadataReleaseDate, year),
            (quickTime ? .quickTimeMetadataGenre : .iTunesMetadataUserGenre, genre),
            (quickTime ? .quickTimeMetadataComment : .iTunesMetadataUserComment, comment),
            (quickTime ? .quickTimeMetadataDescription : .iTunesMetadataDescription, description),
        ]
        return fields.compactMap { identifier, value in
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.extendedLanguageTag = "und"
            return item
        }
    }
}

extension OutputTags {
    /// Items for AVAssetWriter, like `OutputMetadata.items`, with the original's other tags and cover.
    func items(for fileType: AVFileType) -> [AVMetadataItem] {
        let quickTime = fileType == .mov
        var items = main.items(for: fileType)
        func add(_ identifier: AVMetadataIdentifier, _ value: NSCopying & NSObjectProtocol, type: CFString? = nil) {
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value
            if let type { item.dataType = type as String } else { item.extendedLanguageTag = "und" }
            items.append(item)
        }
        for (name, value) in other.sorted(by: { $0.key < $1.key }) {
            if quickTime {
                if let identifier = AVMetadataItem.identifier(forKey: Self.quickTimeKey(name), keySpace: .quickTimeMetadata) {
                    add(identifier, value as NSString)
                }
            } else {
                // The rest of `mp4Other` is written by FFmpeg.
                switch name {
                case "album": add(.iTunesMetadataAlbum, value as NSString)
                case "album_artist": add(.iTunesMetadataAlbumArtist, value as NSString)
                case "composer": add(.iTunesMetadataComposer, value as NSString)
                case "copyright": add(.iTunesMetadataCopyright, value as NSString)
                default: break
                }
            }
        }
        if let cover {
            let isPNG = cover.starts(with: [0x89, 0x50, 0x4E, 0x47])
            add(quickTime ? .quickTimeMetadataArtwork : .iTunesMetadataCoverArt, cover as NSData,
                type: isPNG ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG)
        }
        return items
    }

    /// Tags AVAssetWriter can't write into an .mp4 but FFmpeg can.
    func needsFFmpeg(for fileType: AVFileType) -> Bool {
        fileType != .mov && !Set(mp4Other.keys).subtracting(["album", "album_artist", "composer", "copyright"]).isEmpty
    }
}

public struct ConversionProgress: Sendable {
    public var fraction: Double
    public var frames: Int
    /// Average frames per second since the start.
    public var fps: Double
    /// Estimated seconds left, once there is enough data.
    public var secondsLeft: Double?
    /// True while the finished file is being played through (`ConversionOptions.playThroughCheck`).
    public var isChecking = false
    /// True while the finished film waits for its picture subtitles to be read.
    public var isReadingSubtitles = false
}

public struct ConversionOptions: Sendable {
    /// Output is fit inside this box, keeping the aspect ratio. `nil` keeps the source size.
    public var targetBox: CGSize? = CGSize(width: 3840, height: 2160)
    /// Scaler hardware by default: as fast as GPU Lanczos (69 vs 68 fps, 1080p to 4K, M5 Ultra) with the
    /// GPU idle. Apple's ML upscaler is ~50x slower.
    public var scaler: ScalerKind = .hardware
    /// HEVC constant quality, 0.0 (smallest) to 1.0 (best).
    public var quality: Double = 0.65
    public var encoder: EncoderKind = .mediaEngine
    public var rateControl: RateControl = .quality
    /// Video bits/s for `.variable` and `.constant`.
    public var videoBitrate = 20_000_000
    /// Convert only the first N seconds (handy for quick comparisons).
    public var maxSeconds: Double?
    /// Skip sources that are already HEVC and need no resizing (nothing to gain).
    public var skipIfAlreadyHEVC = false
    public var audio: AudioMode = .keep
    public var includeSubtitles = true
    /// Detect black bars that are part of the picture and crop them off.
    public var cropBlackBars = true
    /// Write only the main audio track to an .m4a (AAC, or copied if it already is AAC/ALAC).
    public var audioOnly = false
    /// AAC bit rate (bits/s) whenever audio is encoded rather than copied.
    public var audioBitrate = 256_000
    /// Repair combing from interlaced video.
    public var deinterlace: DeinterlaceMode = .auto
    /// Apple's temporal noise filter strength, 0...1; nil = off.
    public var denoise: Double?
    /// Keep only this part of the source (seconds from the start). nil = from the beginning / to the end.
    public var trimStart: Double?
    public var trimEnd: Double?
    /// Convert only this part of what trimming keeps (`Converter.convertTestClip`).
    public var testClip: TestClip?
    /// Title, artist etc. written into the output.
    public var metadata = OutputMetadata()
    /// Also check the streams and play the finished file through once (`OutputCheck`) before it gets its
    /// real name. A file that fails is not kept. Needed before its original may be moved away.
    public var playThroughCheck = false
    /// An MKV (etc.) already unpacked with `FFmpeg.unpack` while the previous file encoded.
    /// Used instead of unpacking again, and deleted afterwards.
    public var unpackedSource: URL?

    public var isTrimmed: Bool { (trimStart ?? 0) > 0 || trimEnd != nil }

    /// The part of a source of length `duration` to convert: `keptRange`, or only the test clip in it.
    func timeRange(for duration: CMTime) -> CMTimeRange {
        let kept = keptRange(for: duration)
        guard let testClip else { return kept }
        return kept.intersection(CMTimeRange(start: CMTime(seconds: testClip.start, preferredTimescale: 600),
                                             duration: CMTime(seconds: testClip.seconds, preferredTimescale: 600)))
    }

    /// What is left after trimming: trim first, then `maxSeconds`.
    func keptRange(for duration: CMTime) -> CMTimeRange {
        let total = duration.seconds
        let start = min(max(trimStart ?? 0, 0), max(total - 0.1, 0))
        var end = min(trimEnd ?? total, total)
        if end <= start { end = total }
        if let maxSeconds { end = min(end, start + maxSeconds) }
        return CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                           end: CMTime(seconds: end, preferredTimescale: 600))
    }

    public init() {}
}

public struct ConversionReport: Sendable {
    public var scalerUsed: ScalerKind
    public var sourceSize: CGSize
    public var outputSize: CGSize
    public var frames: Int
    public var seconds: Double
    public var outputBytes: Int64
    /// What the file should contain, for checking it again later. nil for audio-only files.
    public var expected: OutputCheck.Expected?
    /// The file passed `OutputCheck.streams` and `OutputCheck.playThrough`.
    public var playedThrough = false
    /// HDR10 and HLG are kept as they are.
    public var range = DynamicRange.sdr
    /// The source was Dolby Vision and the output only has its ordinary (`range`) picture.
    public var lostDolbyVision = false
    public var dolbyVisionWarning: String? {
        guard lostDolbyVision else { return nil }
        let picture = range.isHDR ? "the \(range.displayName) picture" : "the standard picture"
        return "Dolby Vision was left out, \(picture) was kept"
    }
    /// Which subtitles were read from pictures, and which were left out. nil if neither.
    public var subtitleNote: String?
    public var framesPerSecond: Double { seconds > 0 ? Double(frames) / seconds : 0 }
}

public final class Converter {
    public init() {}

    public func convert(input: URL, output: URL, options: ConversionOptions,
                        log: @escaping @Sendable (String) -> Void = { _ in },
                        progress: @escaping @Sendable (ConversionProgress) -> Void = { _ in }) async throws -> ConversionReport {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: input.path) else { throw ConverterError.inputMissing(input) }
        guard !fileManager.fileExists(atPath: output.path) else { throw ConverterError.outputExists(output) }
        let started = Date()

        let folder = output.deletingLastPathComponent()
        let inputBytes = (try? input.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

        // MARK: Source
        var sourceIsHEVC = false
        var pixelAspect: CGFloat = 1
        var codedSize: CGSize?
        var interlaced = false
        var asset = AVURLAsset(url: input)
        var remuxed: URL?
        defer { if let remuxed { try? fileManager.removeItem(at: remuxed) } }
        let ext = input.pathExtension.lowercased()
        let needsRemux = FFmpeg.containers.contains(ext) ? true : !(try await asset.load(.isReadable))
        // The unpacked copy isn't marked as Dolby Vision any more, so ask FFmpeg about the original,
        // before spending time on unpacking.
        var dolbyVision = needsRemux && !options.audioOnly ? try await FFmpeg.dolbyVision(in: input) : nil
        if let dolbyVision, !dolbyVision.hasOrdinaryPicture { throw DolbyVision.unsupported }
        if needsRemux, let unpacked = options.unpackedSource, fileManager.fileExists(atPath: unpacked.path) {
            // The preview still plays its copy after a test clip.
            if options.testClip == nil { remuxed = unpacked }
            log("Using the copy unpacked while the previous file encoded")
            asset = AVURLAsset(url: unpacked)
            guard try await asset.load(.isReadable) else {
                throw ConverterError.skipped("macOS can't read the video in this file")
            }
        } else if needsRemux {
            // MKV and friends: FFmpeg copies the streams into a temporary MOV next to the output.
            guard FFmpeg.isAvailable else { throw ConverterError.ffmpegMissing(ext) }
            // The temporary copy goes on the Mac's internal SSD when it has room, so the external
            // drive only reads; otherwise next to the output.
            let name = ".\(output.deletingPathExtension().lastPathComponent).remux.mov"
            let cacheFolder = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Convertor/Remux", isDirectory: true)
            try? fileManager.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
            let needed = inputBytes + 1_000_000_000
            let temporary: URL
            if (try? Self.checkSpace(in: cacheFolder, needed: needed + 10_000_000_000)) != nil {
                temporary = cacheFolder.appendingPathComponent(name)
            } else {
                try Self.checkSpace(in: folder, needed: needed)
                temporary = folder.appendingPathComponent(name)
            }
            try? fileManager.removeItem(at: temporary)
            remuxed = temporary
            log("Unpacking .\(ext) with FFmpeg into \(temporary.deletingLastPathComponent().path)…")
            let unpackStarted = Date()
            try await FFmpeg.remux(input, to: temporary)
            let unpackSeconds = Date().timeIntervalSince(unpackStarted)
            log(String(format: "Unpacked in %.1f s (%.0f MB/s)", unpackSeconds,
                       Double(inputBytes) / 1_000_000 / max(unpackSeconds, 0.001)))
            asset = AVURLAsset(url: temporary)
            guard try await asset.load(.isReadable) else {
                throw ConverterError.skipped("macOS can't read the video in this file")
            }
        }
        // Chapters, tags and track names come from the original, also when it was unpacked. A test clip goes
        // without: a cover picture, for example, would make the estimated size far too big.
        let source = options.testClip == nil ? await Self.readSource(input, log: log) : nil
        let cover = await Self.readCover(source, of: input, log: log)
        let tags = OutputTags(edited: options.metadata, source: source, cover: cover)
        if options.audioOnly {
            return try await extractAudio(from: asset, source: source, tags: tags, output: output, folder: folder, options: options,
                                          started: started, log: log, progress: progress)
        }
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw ConverterError.noVideoTrack
        }
        var picture = SourceVideo()
        if let format = try await videoTrack.load(.formatDescriptions).first {
            let codec = VideoFormat.fourCC(CMFormatDescriptionGetMediaSubType(format))
            dolbyVision = dolbyVision ?? SourceVideo.dolbyVision(in: format)
            if let dolbyVision, !dolbyVision.hasOrdinaryPicture { throw DolbyVision.unsupported }
            guard try await videoTrack.load(.isDecodable) else { throw VideoFormat.unsupported(codec) }
            picture = try await SourceVideo.inspect(asset: asset, track: videoTrack, format: format, dolbyVision: dolbyVision)
            sourceIsHEVC = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC
            // naturalSize already includes the pixel aspect ratio; the decoder delivers the stored size.
            if let fields = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FieldCount) as? NSNumber {
                interlaced = fields.intValue == 2
            }
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            if dimensions.width > 0, dimensions.height > 0 {
                codedSize = CGSize(width: CGFloat(dimensions.width), height: CGFloat(dimensions.height))
            }
            // Anamorphic video (DVDs, some broadcasts) stores non-square pixels; honour them.
            if let pasp = CMFormatDescriptionGetExtension(
                format, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio) as? [String: Any],
               let h = (pasp[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String] as? NSNumber)?.doubleValue,
               let v = (pasp[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String] as? NSNumber)?.doubleValue,
               h > 0, v > 0, abs(h / v - 1) > 0.01 {
                pixelAspect = CGFloat(h / v)
            }
        }
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let (naturalSize, transform, frameRate) = try await videoTrack.load(.naturalSize, .preferredTransform,
                                                                            .nominalFrameRate)
        let duration = try await asset.load(.duration)
        let timeRange = options.timeRange(for: duration)
        if options.isTrimmed {
            log(String(format: "Trimming: %.2fs to %.2fs", timeRange.start.seconds, timeRange.end.seconds))
        }

        // MARK: Scaler
        let sourceSize = codedSize ?? CGSize(width: abs(naturalSize.width), height: abs(naturalSize.height))
        var crop: CGRect?
        if options.cropBlackBars {
            log("Looking for black bars…")
            // A test clip looks at the whole movie too, so it is cropped exactly like the final file.
            crop = try await BlackBars.detect(asset: asset, sourceSize: sourceSize,
                                              timeRange: options.keptRange(for: duration))
            if let crop {
                log("Cropping black bars: keeping \(Int(crop.width))x\(Int(crop.height)) at \(Int(crop.minX)),\(Int(crop.minY))")
            }
        }
        let pictureSize = crop?.size ?? sourceSize
        // The shape the picture is meant to be seen at; the output always uses square pixels.
        let displaySize = CGSize(width: pictureSize.width * pixelAspect, height: pictureSize.height)
        // Fit inside the box (e.g. 3840×2160) keeping the aspect ratio: never stretched, never padded.
        let outputSize = options.targetBox.map { Geometry.fit(displaySize, in: $0) } ?? Geometry.even(displaySize)
        var kind = options.scaler
        if crop == nil && outputSize == Geometry.even(sourceSize) {
            if options.skipIfAlreadyHEVC && sourceIsHEVC && options.maxSeconds == nil {
                throw ConverterError.skipped("already HEVC at this size")
            }
            kind = .none
        } else if kind == .none {
            // Only cropping or un-squeezing to do: the scaler hardware does that without the GPU.
            kind = .hardware
        } else if kind == .ml && (outputSize.width < pictureSize.width || pixelAspect != 1) {
            // super resolution only goes up, by the same factor in both directions
            kind = .lanczos
        }
        if kind == .ml && picture.range.isHDR {
            log("ML super resolution is made for SDR; using the scaler hardware for this HDR movie.")
            kind = .hardware
        }
        if pixelAspect != 1 { log(String(format: "Non-square pixels (%.3f:1), output is square-pixel", pixelAspect)) }

        let scaler: FrameScaler
        switch kind {
        case .ml:
            do {
                scaler = try await MLSuperResolutionScaler.make(sourceSize: sourceSize, crop: crop,
                                                                outputSize: outputSize, log: log)
            } catch {
                log("\(error.localizedDescription) Falling back to Lanczos.")
                kind = .lanczos
                scaler = try LanczosScaler(outputSize: outputSize, crop: crop)
            }
        case .lanczos:
            scaler = try LanczosScaler(outputSize: outputSize, crop: crop)
        case .hardware:
            scaler = try HardwareScaler(outputSize: outputSize, crop: crop, range: picture.range)
        case .none:
            scaler = PassthroughScaler(size: sourceSize)
        }
        defer { scaler.finish() }

        // MARK: Filters (before scaling, on the full decoded frame)
        var filters: [FrameFilter] = []
        if options.deinterlace == .always || (options.deinterlace == .auto && interlaced) {
            log(interlaced ? "Interlaced video: de-combing" : "De-combing")
            filters.append(try DecombFilter())
        }
        if let strength = options.denoise, strength > 0 {
            do {
                filters.append(try TemporalDenoiseFilter(width: Int(sourceSize.width), height: Int(sourceSize.height),
                                                         strength: Float(strength), source: picture))
                log(String(format: "De-noising (strength %.2f)", strength))
            } catch {
                log("De-noise skipped: \(error.localizedDescription)")
            }
        }
        log("Picture: \(picture.range.displayName), \(picture.bitDepth)-bit → \(picture.range.displayName), 10-bit")
        if let dolbyVision = picture.dolbyVision {
            log("Dolby Vision profile \(dolbyVision.profile).\(dolbyVision.compatibility): using its \(picture.range.displayName) picture")
        }
        log("Encoder: \(options.encoder == .mediaEngine ? "Media Engine" : "CPU (software)")")
        log("\(Int(sourceSize.width))x\(Int(sourceSize.height)) → \(Int(scaler.outputSize.width))x\(Int(scaler.outputSize.height)) using \(kind.rawValue)")

        // MARK: Free space
        // Rough upper bound for the output; refuse to start rather than fill the drive mid-film.
        let upscaling = scaler.outputSize.width * scaler.outputSize.height > pictureSize.width * pictureSize.height * 1.2
        let pixelRatio = (scaler.outputSize.width * scaler.outputSize.height) / max(pictureSize.width * pictureSize.height, 1)
        let share = options.testClip == nil ? 1 : timeRange.duration.seconds / max(duration.seconds, 0.001)
        let needed = max(Int64(Double(inputBytes) * share * (upscaling ? min(max(pixelRatio * 0.75, 3), 12) : 1.5)), 1_000_000_000)
        try Self.checkSpace(in: folder, needed: needed)

        // MARK: Reader
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = timeRange
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: picture.pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        videoOutput.alwaysCopiesSampleData = false
        reader.add(videoOutput)

        // MARK: Writer
        let fileType: AVFileType = output.pathExtension.lowercased() == "mp4" ? .mp4 : .mov
        // Write to a hidden temporary file next to the output; it only gets its real name once it
        // is complete and checked, so an interrupted run never leaves a half-written movie behind.
        let temporary = folder.appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent).partial")
            .appendingPathExtension(output.pathExtension.isEmpty ? "mov" : output.pathExtension)
        try? fileManager.removeItem(at: temporary) // leftover from a crash
        let writer = try AVAssetWriter(outputURL: temporary, fileType: fileType)
        writer.metadata = tags.items(for: fileType)
        var compression: [String: Any] = [
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
            AVVideoExpectedSourceFrameRateKey: frameRate,
            AVVideoAllowFrameReorderingKey: true,
        ]
        compression.merge(picture.compressionSettings) { $1 }
        switch options.rateControl {
        case .quality:
            compression[AVVideoQualityKey] = options.quality
        case .variable:
            compression[AVVideoAverageBitRateKey] = options.videoBitrate
            // Let peaks reach 2× the average over any one second.
            compression[kVTCompressionPropertyKey_DataRateLimits as String] = [options.videoBitrate / 8 * 2, 1] as [Int]
        case .constant:
            compression[kVTCompressionPropertyKey_ConstantBitRate as String] = options.videoBitrate
        }
        let rateDescription = switch options.rateControl {
        case .quality: String(format: "Rate: constant quality %.0f", options.quality * 100)
        case .variable: "Rate: variable, \(options.videoBitrate / 1000) kbit/s average"
        case .constant: "Rate: constant, \(options.videoBitrate / 1000) kbit/s"
        }
        log(rateDescription)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(scaler.outputSize.width),
            AVVideoHeightKey: Int(scaler.outputSize.height),
            // Media Engine: insist on it, never silently fall back to a software encoder.
            AVVideoEncoderSpecificationKey: options.encoder == .mediaEngine
                ? [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
                : [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false],
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: picture.range.writerColor,
        ])
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: nil)
        writer.add(videoInput)

        // Audio: copy it untouched when the container allows, otherwise re-encode to AAC.
        var audioPairs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
        // Languages and names, if FFmpeg and macOS see the same tracks.
        let trackInfo = options.audio != .none && source?.audioTracks.count == audioTracks.count
            ? source?.audioTracks ?? [] : []
        for (n, track) in (options.audio == .none ? [] : audioTracks).enumerated() {
            let hint = try await track.load(.formatDescriptions).first
            let passthrough = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            let isPCM = hint.map { CMFormatDescriptionGetMediaSubType($0) == kAudioFormatLinearPCM } ?? false
            if options.audio == .keep && !isPCM && writer.canAdd(passthrough) {
                let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                out.alwaysCopiesSampleData = false
                reader.add(out)
                writer.add(passthrough)
                audioPairs.append((out, passthrough))
            } else if options.audio == .keep, let hint,
                      let pair = Self.multichannelAAC(for: track, format: hint, stereoBitrate: options.audioBitrate),
                      writer.canAdd(pair.1) {
                // Uncompressed sound (DTS/TrueHD unpacked by FFmpeg), or a track this file type can't
                // hold as it is (AC3 in .mp4 …): AAC with every channel kept, so 5.1 stays 5.1.
                if !isPCM {
                    log("An audio track can't be copied into .\(output.pathExtension.lowercased()); encoding it to AAC with all its channels")
                }
                reader.add(pair.0)
                writer.add(pair.1)
                audioPairs.append(pair)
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
                    AVEncoderBitRateKey: options.audioBitrate,
                    AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
                ])
                reader.add(out)
                writer.add(aac)
                audioPairs.append((out, aac))
            }
            audioPairs.last?.1.expectsMediaDataInRealTime = false
            if trackInfo.indices.contains(n) {
                audioPairs.last?.1.languageCode = trackInfo[n].language
                if fileType == .mov, let name = trackInfo[n].name { audioPairs.last?.1.metadata = [Self.trackName(name)] }
            }
        }

        // Picture subtitles (DVD, Blu-ray) are read while the film is encoded.
        var pictureTracks: [PictureSubtitleReader.Track] = []
        if options.includeSubtitles {
            do {
                pictureTracks = try await FFmpeg.subtitleTracks(in: input).others
            } catch {
                log("Couldn't look for picture subtitles: \(error.localizedDescription)")
            }
        }
        let pictureJob = pictureTracks.isEmpty ? nil : PictureSubtitleJob(
            tracks: pictureTracks, in: input,
            range: timeRange.start.seconds...max(timeRange.end.seconds, timeRange.start.seconds), log: log)
        defer { pictureJob?.cleanUp() }

        // MARK: Run
        let encodeStarted = Date()
        guard reader.startReading() else { throw ConverterError.reader(reader.error) }
        guard writer.startWriting() else { throw ConverterError.writer(writer.error) }
        // The output always starts at 0, also when the start was trimmed off.
        writer.startSession(atSourceTime: .zero)
        let offset = timeRange.start

        let frames: Int
        var expected: OutputCheck.Expected?
        var playedThrough = false
        var keptDolbyVision = false
        var subtitleNote: String?
        do {
            frames = try await withThrowingTaskGroup(of: Int.self) { group in
                group.addTask {
                    var count = 0
                    let loopStart = Date()
                    var lastReport = Date.distantPast
                    func emit(_ buffer: CVPixelBuffer, _ sourceTime: CMTime) async throws {
                        // The reader can hand over a frame just before the In point; leave it out.
                        guard sourceTime >= offset, sourceTime < timeRange.end else { return }
                        let time = sourceTime - offset
                        let scaled = try await scaler.scale(buffer, time: time)
                        try await Self.waitUntilReady(videoInput, writer: writer)
                        guard adaptor.append(scaled, withPresentationTime: time) else {
                            throw ConverterError.writer(writer.error)
                        }
                        count += 1
                        guard Date().timeIntervalSince(lastReport) >= 0.25 else { return }
                        lastReport = Date()
                        let done = min(max(time.seconds / max(timeRange.duration.seconds, 0.001), 0), 1)
                        let elapsed = Date().timeIntervalSince(loopStart)
                        progress(ConversionProgress(
                            fraction: done, frames: count,
                            fps: elapsed > 0 ? Double(count) / elapsed : 0,
                            secondsLeft: done > 0.01 && elapsed > 1 ? elapsed * (1 - done) / done : nil))
                    }
                    while let sample = autoreleasepool(invoking: { videoOutput.copyNextSampleBuffer() }) {
                        try Task.checkCancellation()
                        guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                        let time = CMSampleBufferGetPresentationTimeStamp(sample)
                        for (filtered, filteredTime) in try await Self.run(filters, from: 0, on: [(buffer, time)]) {
                            try await emit(filtered, filteredTime)
                        }
                    }
                    // Filters that look ahead still hold the last few frames.
                    for index in filters.indices {
                        let rest = try await filters[index].flush()
                        for (filtered, filteredTime) in try await Self.run(filters, from: index + 1, on: rest) {
                            try await emit(filtered, filteredTime)
                        }
                    }
                    videoInput.markAsFinished()
                    return count
                }
                for (out, input) in audioPairs {
                    group.addTask {
                        while let sample = autoreleasepool(invoking: { out.copyNextSampleBuffer() }) {
                            guard let shifted = Self.shift(sample, by: offset) else { continue }
                            try await Self.waitUntilReady(input, writer: writer)
                            guard input.append(shifted) else { throw ConverterError.writer(writer.error) }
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
            log(String(format: "Encoded %d frames in %.1f s (%.0f fps)", frames, Date().timeIntervalSince(encodeStarted),
                       Double(frames) / max(Date().timeIntervalSince(encodeStarted), 0.001)))
            try await Self.verify(temporary, expectedDuration: timeRange.duration.seconds, frames: frames, range: picture.range)
            let chapters = source?.chapters(from: timeRange.start.seconds, length: timeRange.duration.seconds) ?? []
            expected = OutputCheck.Expected(seconds: timeRange.duration.seconds, frames: frames,
                                            width: Int(scaler.outputSize.width), height: Int(scaler.outputSize.height),
                                            audioTracks: audioPairs.count, chapters: source == nil ? nil : chapters.count,
                                            range: picture.range)
            var pictures = PictureSubtitleReader.Result()
            if let pictureJob {
                do {
                    pictures = try await pictureJob.result { fraction in
                        progress(ConversionProgress(fraction: fraction, frames: frames, fps: 0, secondsLeft: nil,
                                                    isReadingSubtitles: true))
                    }
                } catch {
                    try Task.checkCancellation()
                    log("Couldn't read the picture subtitles: \(error.localizedDescription)")
                    pictures.leftOut = pictureTracks.map { PictureSubtitleReader.name($0.language) }
                }
            }
            let extrasStarted = Date()
            var subtitlesEmbedded = FFmpeg.isAvailable || !options.includeSubtitles
            func embed(subtitles: Bool) async throws {
                try await Self.embedExtras(subtitlesFrom: subtitles ? input : nil, pictures: pictures.subtitles,
                                           chapters: chapters, audio: trackInfo,
                                           tags: tags, in: temporary, fileType: fileType,
                                           range: options.isTrimmed ? timeRange : nil, log: log)
            }
            do {
                try await embed(subtitles: options.includeSubtitles)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Subtitles and chapters are extras: never lose a finished conversion over them.
                if options.includeSubtitles {
                    log("Couldn't add subtitles (\(error.localizedDescription)); copying subtitle files instead.")
                    subtitlesEmbedded = false
                    do {
                        // One bad subtitle shouldn't cost the chapters.
                        try await embed(subtitles: false)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        log("Couldn't add chapters and tags: \(error.localizedDescription)")
                    }
                } else {
                    log("Couldn't add chapters and tags: \(error.localizedDescription)")
                }
            }
            let readLanguages = pictures.subtitles.sorted { $0.key < $1.key }
                .map { PictureSubtitleReader.name($0.value.language) }
            subtitleNote = PictureSubtitleReader.note(read: subtitlesEmbedded ? readLanguages : [],
                                                      leftOut: pictures.leftOut + (subtitlesEmbedded ? [] : readLanguages))
            // The file was rewritten just now; make sure it is still marked as HDR.
            try await Self.verify(temporary, expectedDuration: timeRange.duration.seconds, frames: frames, range: picture.range)
            if picture.dolbyVision != nil {
                keptDolbyVision = try await Self.isDolbyVision(temporary)
                log(keptDolbyVision ? "Dolby Vision kept" : "Dolby Vision left out; the \(picture.range.displayName) picture is kept")
            }
            let extrasSeconds = Date().timeIntervalSince(extrasStarted)
            if extrasSeconds > 1 { log(String(format: "Adding subtitles, chapters and tags took %.1f s", extrasSeconds)) }
            let hasChapters = await Self.hasChapters(temporary, count: chapters.count, log: log)
            let chaptersKept = source != nil && hasChapters
            // Without its chapters the new file is still good, but it isn't marked as checked, so Review Originals
            // keeps the original.
            if options.playThroughCheck, chaptersKept, let expected {
                // On the final file, after subtitles and chapters, so what is checked is what you get.
                try await OutputCheck.streams(temporary, expected: expected)
                log("Playing the new file through to check it…")
                let seconds = try await OutputCheck.playThrough(temporary, expected: expected) { fraction, count, fps in
                    progress(ConversionProgress(fraction: fraction, frames: count, fps: fps,
                                                secondsLeft: fraction > 0.01 && fps > 0 ? Double(count) / fps * (1 - fraction) / fraction : nil,
                                                isChecking: true))
                }
                log(String(format: "Check passed: played %d frames in %.1f s (%.0f fps)", frames, seconds,
                           Double(frames) / max(seconds, 0.001)))
                playedThrough = true
            }
            try fileManager.moveItem(at: temporary, to: output)
            if !subtitlesEmbedded && options.includeSubtitles {
                if options.isTrimmed {
                    log("Subtitle files aren't copied for a trimmed movie: their timing would no longer match.")
                } else {
                    Self.copySidecarSubtitles(from: input, to: output)
                }
            }
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        progress(ConversionProgress(fraction: 1, frames: frames,
                                    fps: Double(frames) / max(Date().timeIntervalSince(started), 0.001),
                                    secondsLeft: 0))

        let bytes = (try? fileManager.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
        return ConversionReport(scalerUsed: kind, sourceSize: sourceSize, outputSize: scaler.outputSize,
                                frames: frames, seconds: Date().timeIntervalSince(started), outputBytes: bytes,
                                expected: expected, playedThrough: playedThrough, range: picture.range,
                                lostDolbyVision: picture.dolbyVision != nil && !keptDolbyVision,
                                subtitleNote: subtitleNote)
    }

    /// Subtitle files next to the movie: "Film.srt", "Film.en.srt", "Film.eng.forced.srt", "Film.de.vtt".
    static func sidecarSubtitles(for input: URL) -> [FFmpeg.Subtitle] {
        let base = input.deletingPathExtension().lastPathComponent
        let files = (try? FileManager.default.contentsOfDirectory(
            at: input.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard ["srt", "vtt"].contains(file.pathExtension.lowercased()) else { return nil }
            let name = file.deletingPathExtension().lastPathComponent
            guard name == base || name.hasPrefix(base + ".") else { return nil }
            let language = name.dropFirst(base.count).split(separator: ".")
                .lazy.compactMap { FFmpeg.alpha3(String($0)) }.first
            return FFmpeg.Subtitle(file: file, stream: nil, language: language)
        }
        .sorted { $0.file.lastPathComponent < $1.file.lastPathComponent }
    }

    /// Chapters, tags and track names of the original, or nil (with a note in the log) if they can't be read.
    private static func readSource(_ input: URL, log: (String) -> Void) async -> SourceInfo? {
        do {
            let info = try await SourceInfo.read(input)
            if !info.chapters.isEmpty { log("The original has \(info.chapters.count) chapter(s)") }
            return info
        } catch {
            log("Couldn't read the original's chapters and tags, so they aren't kept: \(error.localizedDescription)")
            return nil
        }
    }

    private static func readCover(_ source: SourceInfo?, of input: URL, log: (String) -> Void) async -> Data? {
        guard let stream = source?.coverStream else { return nil }
        let cover = try? await FFmpeg.cover(in: input, stream: stream,
                                            temporaryFolder: FileManager.default.temporaryDirectory)
        if cover == nil { log("Couldn't read the cover picture, so it isn't kept.") }
        return cover
    }

    private static func trackName(_ name: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = .quickTimeUserDataTrackName
        item.value = name as NSString
        item.extendedLanguageTag = "und"
        return item
    }

    /// True if the finished file has its chapters; says so in the log if not.
    private static func hasChapters(_ movie: URL, count: Int, log: (String) -> Void) async -> Bool {
        guard count > 0 else { return true }
        let found = (try? await SourceInfo.read(movie).chapters.count) ?? 0
        if found < count { log("Chapters are missing in the new file: it has \(found) of \(count). Keep the original.") }
        return found >= count
    }

    /// Puts into the finished movie what AVAssetWriter can't: chapters, and subtitles from inside the source
    /// (MKV text tracks), from `pictures` (read from picture tracks, by stream) and from .srt/.vtt files beside it,
    /// as switchable tracks. Without FFmpeg, .srt/.vtt files are copied next to the output instead.
    /// FFmpeg copies the file for this, so it is left as it is when there is nothing to add. `range` shifts the subtitles to match a trimmed movie;
    /// `chapters` must match it already.
    private static func embedExtras(subtitlesFrom input: URL?, pictures: [Int: FFmpeg.Subtitle] = [:],
                                    chapters: [SourceInfo.Chapter],
                                    audio: [SourceInfo.AudioTrack], tags: OutputTags, in movie: URL,
                                    fileType: AVFileType, range: CMTimeRange?, log: (String) -> Void) async throws {
        let sidecars = input.map { sidecarSubtitles(for: $0) } ?? []
        guard FFmpeg.isAvailable else {
            if !sidecars.isEmpty { log("FFmpeg isn't installed, so subtitle files are copied beside the output.") }
            return
        }
        var subtitles = sidecars
        if let input {
            // In the same order as in the original.
            var inside = pictures
            for track in try await FFmpeg.subtitleTracks(in: input).text { inside[track.stream ?? -1] = track }
            subtitles = inside.sorted { $0.key < $1.key }.map(\.value) + sidecars
        }
        // AVAssetWriter has already written the track names into a .mov, but can't into an .mp4.
        let namesMissing = fileType == .mp4 && audio.contains { $0.name != nil }
        guard !subtitles.isEmpty || !chapters.isEmpty || namesMissing || tags.needsFFmpeg(for: fileType) else { return }
        let finished = movie.deletingLastPathComponent()
            .appendingPathComponent(".\(movie.deletingPathExtension().lastPathComponent).extras")
            .appendingPathExtension(movie.pathExtension)
        try? FileManager.default.removeItem(at: finished)
        let picture = try await videoFormat(of: movie)
        do {
            subtitles = try await FFmpeg.embed(subtitles: subtitles, chapters: chapters, in: movie, output: finished,
                                               range: range.map { ($0.start.seconds, $0.duration.seconds) },
                                               audio: audio, metadata: tags.ffmpegPairs)
            _ = try FileManager.default.replaceItemAt(movie, withItemAt: finished)
        } catch {
            try? FileManager.default.removeItem(at: finished)
            throw error
        }
        if !subtitles.isEmpty { log("Added \(subtitles.count) subtitle track(s).") }
        if !chapters.isEmpty { log("Added \(chapters.count) chapter(s).") }
        if fileType == .mov {
            do {
                try await rewriteHeader(movie, items: tags.items(for: .mov), audio: audio, subtitles: subtitles,
                                        picture: picture)
            } catch {
                log("Couldn't write the tags after adding subtitles or chapters: \(error.localizedDescription)")
            }
        }
    }

    /// Replaces a .mov's tags with `items` (also clearing FFmpeg's "encoder" tag), and sets the languages
    /// FFmpeg has no QuickTime name for. `picture`: the video format before FFmpeg, which leaves the Dolby
    /// Vision mark out of a .mov; it is put back. Only a new movie header is written; the picture and sound are not copied.
    private static func rewriteHeader(_ url: URL, items: [AVMetadataItem], audio: [SourceInfo.AudioTrack],
                                      subtitles: [FFmpeg.Subtitle], picture: CMFormatDescription?) async throws {
        let movie = AVMutableMovie(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        _ = try await movie.load(.duration)
        movie.metadata = items
        for (track, info) in zip(try await movie.loadTracks(withMediaType: .audio), audio) {
            if let language = info.language { track.languageCode = language }
        }
        for (track, subtitle) in zip(try await movie.loadTracks(withMediaType: .subtitle), subtitles) {
            if let language = subtitle.language { track.languageCode = language }
        }
        if let picture, let track = try await movie.loadTracks(withMediaType: .video).first,
           let current = try await track.load(.formatDescriptions).first,
           let restored = try SourceVideo.restoringHDRMarks(from: picture, in: current) {
            track.replaceFormatDescription(current, with: restored)
        }
        try movie.writeHeader(to: url, fileType: .mov, options: .addMovieHeaderToDestination)
    }

    /// Copies "Film.en.srt" to "Film (4K HEVC).en.srt" when subtitles couldn't be embedded.
    static func copySidecarSubtitles(from input: URL, to output: URL) {
        let base = input.deletingPathExtension().lastPathComponent
        let outBase = output.deletingPathExtension().lastPathComponent
        for subtitle in sidecarSubtitles(for: input) {
            let rest = subtitle.file.lastPathComponent.dropFirst(base.count)
            let target = output.deletingLastPathComponent().appendingPathComponent(outBase + rest)
            if !FileManager.default.fileExists(atPath: target.path) {
                try? FileManager.default.copyItem(at: subtitle.file, to: target)
            }
        }
    }

    private static func checkSpace(in folder: URL, needed: Int64) throws {
        guard let space = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                               .volumeAvailableCapacityKey]) else { return }
        let available = max(space.volumeAvailableCapacityForImportantUsage ?? 0,
                            Int64(space.volumeAvailableCapacity ?? 0))
        if available < needed { throw ConverterError.insufficientSpace(needed: needed, available: available) }
    }

    /// Audio only: the first (main) audio track into an .m4a, safely written like the movies.
    private func extractAudio(from asset: AVAsset, source: SourceInfo?, tags: OutputTags,
                              output: URL, folder: URL, options: ConversionOptions,
                              started: Date, log: @escaping @Sendable (String) -> Void,
                              progress: @escaping @Sendable (ConversionProgress) -> Void) async throws -> ConversionReport {
        let fileManager = FileManager.default
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw ConverterError.skipped("the file has no audio")
        }
        let range = options.timeRange(for: try await asset.load(.duration))
        let duration = range.duration
        let offset = range.start
        let format = try await track.load(.formatDescriptions).first
        let codec = format.map { CMFormatDescriptionGetMediaSubType($0) }
        let copy = options.audio == .keep && (codec == kAudioFormatMPEG4AAC || codec == kAudioFormatAppleLossless)
        log(copy ? "Copying the audio as it is" : "Encoding the audio to AAC (stereo, \(options.audioBitrate / 1000) kbit/s)")

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: copy ? nil : [
            AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 2, AVSampleRateKey: 48_000,
        ])
        out.alwaysCopiesSampleData = false
        reader.add(out)

        let temporary = folder.appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent).partial.m4a")
        try? fileManager.removeItem(at: temporary)
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .m4a)
        writer.metadata = tags.items(for: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: copy ? nil : [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2, AVSampleRateKey: 48_000,
            AVEncoderBitRateKey: options.audioBitrate,
                    AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
        ], sourceFormatHint: copy ? format : nil)
        input.expectsMediaDataInRealTime = false
        input.languageCode = source?.audioTracks.first?.language
        writer.add(input)

        guard reader.startReading() else { throw ConverterError.reader(reader.error) }
        guard writer.startWriting() else { throw ConverterError.writer(writer.error) }
        writer.startSession(atSourceTime: .zero)
        do {
            var lastReport = Date.distantPast
            while let sample = autoreleasepool(invoking: { out.copyNextSampleBuffer() }) {
                try Task.checkCancellation()
                guard let shifted = Self.shift(sample, by: offset) else { continue }
                try await Self.waitUntilReady(input, writer: writer)
                guard input.append(shifted) else { throw ConverterError.writer(writer.error) }
                if Date().timeIntervalSince(lastReport) >= 0.25 {
                    lastReport = Date()
                    let done = min(max(CMSampleBufferGetPresentationTimeStamp(shifted).seconds / max(duration.seconds, 0.001), 0), 1)
                    let elapsed = Date().timeIntervalSince(started)
                    progress(ConversionProgress(fraction: done, frames: 0, fps: 0,
                                                secondsLeft: done > 0.01 ? elapsed * (1 - done) / done : nil))
                }
            }
            if reader.status == .failed { throw ConverterError.reader(reader.error) }
            input.markAsFinished()
            await writer.finishWriting()
            if writer.status != .completed { throw ConverterError.writer(writer.error) }
            let written = try await AVURLAsset(url: temporary).load(.duration).seconds
            guard abs(written - duration.seconds) <= max(1.0, duration.seconds * 0.01) else {
                throw ConverterError.verificationFailed(
                    String(format: "audio is %.1fs long, expected %.1fs", written, duration.seconds))
            }
            do {
                try await Self.embedExtras(subtitlesFrom: nil,
                                           chapters: source?.chapters(from: offset.seconds, length: duration.seconds) ?? [],
                                           audio: Array((source?.audioTracks ?? []).prefix(1)), tags: tags,
                                           in: temporary, fileType: .m4a, range: nil, log: log)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log("Couldn't add chapters and tags: \(error.localizedDescription)")
            }
            try fileManager.moveItem(at: temporary, to: output)
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        let bytes = (try? fileManager.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
        return ConversionReport(scalerUsed: .none, sourceSize: .zero, outputSize: .zero, frames: 0,
                                seconds: Date().timeIntervalSince(started), outputBytes: bytes)
    }

    /// Reader and writer for PCM sound encoded to AAC with its channels kept (5.1 stays 5.1):
    /// 256 kbit/s (or the chosen rate) for stereo, 96 kbit/s per channel up to 640 for surround.
    static func multichannelAAC(for track: AVAssetTrack, format: CMFormatDescription,
                                stereoBitrate: Int) -> (AVAssetReaderTrackOutput, AVAssetWriterInput)? {
        guard let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
        let channels = Int(description.mChannelsPerFrame)
        guard (1...8).contains(channels) else { return nil }
        // AAC's own layout for this many channels; the reader puts the samples in that order.
        let tags: [AudioChannelLayoutTag] = [
            kAudioChannelLayoutTag_Mono, kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_AAC_3_0,
            kAudioChannelLayoutTag_AAC_Quadraphonic, kAudioChannelLayoutTag_AAC_5_0, kAudioChannelLayoutTag_AAC_5_1,
            kAudioChannelLayoutTag_AAC_6_1, kAudioChannelLayoutTag_AAC_7_1,
        ]
        var aacLayout = AudioChannelLayout()
        aacLayout.mChannelLayoutTag = tags[channels - 1]
        let layoutData: Data? = Data(bytes: &aacLayout, count: MemoryLayout<AudioChannelLayout>.size)
        let rate = min(max(description.mSampleRate, 32_000), 48_000)
        var readerSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
        ]
        var writerSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: channels <= 2 ? stereoBitrate : min(channels * 96_000, 640_000),
            AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant,
        ]
        if let layoutData {
            readerSettings[AVChannelLayoutKey] = layoutData
            writerSettings[AVChannelLayoutKey] = layoutData
        }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: readerSettings)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: writerSettings)
        return (out, input)
    }

    /// Moves a compressed or audio sample `offset` earlier, so a trimmed output starts at 0.
    /// Returns nil for samples that start before the In point.
    static func shift(_ sample: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        guard offset > .zero else { return sample }
        guard CMSampleBufferGetPresentationTimeStamp(sample) >= offset else { return nil }
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil,
                                                     entriesNeededOut: &count) == noErr, count > 0 else { return nil }
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timing,
                                                     entriesNeededOut: &count) == noErr else { return nil }
        for i in timing.indices {
            if timing[i].presentationTimeStamp.isValid { timing[i].presentationTimeStamp = timing[i].presentationTimeStamp - offset }
            if timing[i].decodeTimeStamp.isValid { timing[i].decodeTimeStamp = timing[i].decodeTimeStamp - offset }
        }
        var shifted: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timing, sampleBufferOut: &shifted)
        return shifted
    }

    /// Sends frames through filters[start...] in order.
    private static func run(_ filters: [FrameFilter], from start: Int,
                            on frames: [(CVPixelBuffer, CMTime)]) async throws -> [(CVPixelBuffer, CMTime)] {
        var items = frames
        for filter in filters.dropFirst(start) {
            var next: [(CVPixelBuffer, CMTime)] = []
            for (buffer, time) in items { next += try await filter.push(buffer, time: time) }
            items = next
        }
        return items
    }

    /// Opens the finished file and checks it has video and the full running time.
    private static func verify(_ url: URL, expectedDuration: Double, frames: Int,
                               range: DynamicRange) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let video = try await asset.loadTracks(withMediaType: .video).first
        let tolerance = max(1.0, expectedDuration * 0.01)
        guard frames > 0, let video, abs(duration - expectedDuration) <= tolerance else {
            throw ConverterError.verificationFailed(
                String(format: "output is %.1fs long, expected %.1fs", duration, expectedDuration))
        }
        if let format = try await video.load(.formatDescriptions).first {
            try OutputCheck.checkRange(format, expected: range)
        }
    }

    private static func isDolbyVision(_ url: URL) async throws -> Bool {
        guard let format = try await videoFormat(of: url) else { return false }
        return SourceVideo.dolbyVision(in: format) != nil
    }

    private static func videoFormat(of url: URL) async throws -> CMFormatDescription? {
        try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first?.load(.formatDescriptions).first
    }

    private static func waitUntilReady(_ input: AVAssetWriterInput, writer: AVAssetWriter) async throws {
        while !input.isReadyForMoreMediaData {
            if writer.status == .failed { throw ConverterError.writer(writer.error) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
}

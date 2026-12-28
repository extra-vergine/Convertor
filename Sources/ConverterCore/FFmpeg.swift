import Foundation

/// Uses FFmpeg (built by scripts/mac.sh ffmpeg and copied into the app by Convertor.xcodeproj, or installed with Homebrew) only to unpack containers macOS can't
/// read, such as MKV, into a temporary MOV. Video is copied untouched; audio is copied when
/// AVFoundation can handle it, otherwise converted (FLAC → ALAC lossless, DTS/TrueHD/Opus → AAC).
/// Decoding and encoding of the video still happen on the Media Engine.
public enum FFmpeg {
    private static let searchFolders = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]

    public static var isAvailable: Bool { tool("ffmpeg") != nil && tool("ffprobe") != nil }

    /// Containers that always go through FFmpeg.
    static let containers: Set<String> = ["mkv", "webm", "avi", "wmv", "flv", "ts", "m2ts", "mts", "vob", "mpg", "mpeg"]

    /// Looks in the app bundle (Contents/MacOS, put there by the Xcode project), then in
    /// $CONVERTOR_FFMPEG_DIR, then in the usual Homebrew/MacPorts folders.
    static func tool(_ name: String) -> URL? {
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: name),
           FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        var folders = searchFolders
        // Where scripts/mac.sh ffmpeg builds it (for hevcconvert and runs from Xcode).
        folders.insert(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Developer/Convertor/ffmpeg/bin").path, at: 0)
        if let custom = ProcessInfo.processInfo.environment["CONVERTOR_FFMPEG_DIR"] { folders.insert(custom, at: 0) }
        for folder in folders {
            let url = URL(fileURLWithPath: folder).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    private struct Probe: Decodable {
        struct Stream: Decodable {
            struct Disposition: Decodable { var attached_pic: Int? }
            var index: Int
            var codec_type: String?
            var codec_name: String?
            var channels: Int?
            var disposition: Disposition?
            struct SideData: Decodable {
                var side_data_type: String?
                var dv_profile: Int?
                var dv_bl_signal_compatibility_id: Int?
            }
            var side_data_list: [SideData]?
            var tags: [String: String]?
        }
        var streams: [Stream]

        var dolbyVision: DolbyVision? {
            streams.lazy.filter { $0.codec_type == "video" }.flatMap { $0.side_data_list ?? [] }.compactMap { data in
                data.dv_profile.map { DolbyVision(profile: $0, compatibility: data.dv_bl_signal_compatibility_id ?? 0) }
            }.first
        }
    }

    /// How an MKV (etc.) is marked as Dolby Vision, or nil if it isn't.
    static func dolbyVision(in input: URL) async throws -> DolbyVision? {
        guard let ffprobe = tool("ffprobe") else { return nil }
        let json = try await run(ffprobe, ["-v", "error", "-show_streams", "-of", "json", input.path])
        return try dolbyVision(json: json)
    }

    static func dolbyVision(json: Data) throws -> DolbyVision? {
        try JSONDecoder().decode(Probe.self, from: json).dolbyVision
    }

    /// Video codecs that are copied into the MOV and then decoded by AVFoundation.
    private static let videoCodecs: Set<String> = ["h264", "hevc", "av1", "mpeg4", "mpeg2video", "prores"]
    /// Audio codecs AVFoundation reads directly from a MOV.
    private static let copyableAudio: Set<String> = ["aac", "ac3", "eac3", "alac", "mp3", "pcm_s16le", "pcm_s24le"]

    /// A subtitle to put into the output as a switchable (soft) track.
    struct Subtitle {
        var file: URL
        /// Stream index inside `file`, or nil for a whole .srt/.vtt file.
        var stream: Int?
        /// ISO 639-2 code such as "eng", if known.
        var language: String?
    }

    private static let textSubtitleCodecs: Set<String> = ["subrip", "srt", "ass", "ssa", "mov_text", "webvtt", "text"]

    /// Text subtitle tracks inside a file. Image subtitles (PGS, VobSub) can't go into a MOV and
    /// are reported in `skipped`.
    static func subtitleTracks(in input: URL) async throws -> (tracks: [Subtitle], skipped: [String]) {
        guard let ffprobe = tool("ffprobe") else { return ([], []) }
        let json = try await run(ffprobe, ["-v", "error", "-show_streams", "-of", "json", input.path])
        let streams = try JSONDecoder().decode(Probe.self, from: json).streams.filter { $0.codec_type == "subtitle" }
        var tracks: [Subtitle] = []
        var skipped: [String] = []
        for stream in streams {
            let codec = stream.codec_name ?? "unknown"
            if textSubtitleCodecs.contains(codec) {
                tracks.append(Subtitle(file: input, stream: stream.index, language: alpha3(stream.tags?["language"])))
            } else {
                skipped.append(codec)
            }
        }
        return (tracks, skipped)
    }

    /// Converts "en", "de", "eng" … to the three-letter code MOV files use.
    static func alpha3(_ code: String?) -> String? {
        guard let code = code?.lowercased(), code.count == 2 || code.count == 3, code != "und" else { return nil }
        let language = Locale.LanguageCode(code)
        guard language.isISOLanguage else { return nil }
        return language.identifier(.alpha3)
    }

    /// Copies `movie` with the subtitles added as soft tracks (everything else stream-copied).
    /// `range` (start, length in seconds) cuts the subtitles to match a trimmed movie.
    static func addSubtitles(_ subtitles: [Subtitle], to movie: URL, output: URL,
                             range: (start: Double, length: Double)? = nil,
                             metadata: [(String, String)] = []) async throws {
        guard let ffmpeg = tool("ffmpeg") else { throw ConverterError.ffmpegMissing("srt") }
        var subtitles = subtitles
        var trimmedFiles: [URL] = []
        defer { for file in trimmedFiles { try? FileManager.default.removeItem(at: file) } }
        if let range {
            // A trimmed movie: every cue is moved and cut to the kept part via a temporary .srt.
            var trimmed: [Subtitle] = []
            for (n, subtitle) in subtitles.enumerated() {
                let srt = movie.deletingLastPathComponent()
                    .appendingPathComponent(".\(movie.deletingPathExtension().lastPathComponent).sub\(n).srt")
                trimmedFiles.append(srt)
                _ = try await run(ffmpeg, ["-nostdin", "-hide_banner", "-v", "error", "-y", "-i", subtitle.file.path,
                                           "-map", subtitle.stream.map { "0:\($0)" } ?? "0:s:0",
                                           "-c:s", "subrip", "-f", "srt", srt.path])
                let text = try String(contentsOf: srt, encoding: .utf8)
                try SRT.trim(text, start: range.start, length: range.length).write(to: srt, atomically: true, encoding: .utf8)
                trimmed.append(Subtitle(file: srt, stream: nil, language: subtitle.language))
            }
            subtitles = trimmed
        }
        var inputs: [URL] = [movie]
        var arguments = ["-nostdin", "-hide_banner", "-v", "error", "-y", "-i", movie.path]
        for subtitle in subtitles where !inputs.contains(subtitle.file) {
            inputs.append(subtitle.file)
            arguments += ["-i", subtitle.file.path]
        }
        arguments += ["-map", "0"]
        for subtitle in subtitles {
            let n = inputs.firstIndex(of: subtitle.file)!
            arguments += ["-map", subtitle.stream.map { "\(n):\($0)" } ?? "\(n):s:0"]
        }
        arguments += ["-c", "copy", "-c:s", "mov_text", "-tag:s", "tx3g"]
        for (i, subtitle) in subtitles.enumerated() {
            if let language = subtitle.language { arguments += ["-metadata:s:s:\(i)", "language=\(language)"] }
        }
        let format = output.pathExtension.lowercased() == "mp4" ? "mp4" : "mov"
        arguments += ["-map_metadata", "0"]
        if format == "mov" {
            // The tags are written again afterwards with AVFoundation (Converter.rewriteTags),
            // because FFmpeg stores QuickTime tags in a form Finder and Spotlight don't read.
        } else {
            for (key, value) in metadata { arguments += ["-metadata", "\(key)=\(value)"] }
            arguments += ["-fflags", "+bitexact"]
        }
        // "unofficial" keeps the Dolby Vision mark of iPhone movies.
        arguments += ["-strict", "unofficial", "-f", format, output.path]
        _ = try await run(ffmpeg, arguments)
        try Task.checkCancellation()
    }

    /// A temporary MOV of a file macOS can't open (MKV …) for the preview player.
    public static func makePreview(of input: URL, at output: URL) async throws {
        try await remux(input, to: output)
    }

    /// Unpacks an MKV (etc.) into a MOV ahead of time, for `ConversionOptions.unpackedSource`.
    public static func unpack(_ input: URL, to output: URL) async throws {
        try await remux(input, to: output)
    }

    /// True if the preview needs `makePreview` first.
    public static func needsPreviewCopy(_ url: URL) -> Bool { containers.contains(url.pathExtension.lowercased()) }

    static func remux(_ input: URL, to output: URL) async throws {
        guard let ffmpeg = tool("ffmpeg"), let ffprobe = tool("ffprobe") else {
            throw ConverterError.ffmpegMissing(input.pathExtension.lowercased())
        }
        let json = try await run(ffprobe, ["-v", "error", "-show_streams", "-of", "json", input.path])
        let probe = try JSONDecoder().decode(Probe.self, from: json)

        guard let video = probe.streams.first(where: {
            $0.codec_type == "video" && ($0.disposition?.attached_pic ?? 0) == 0
        }) else { throw ConverterError.noVideoTrack }
        let videoCodec = video.codec_name ?? "unknown"
        guard videoCodecs.contains(videoCodec) else {
            throw VideoFormat.unsupported(videoCodec)
        }

        var arguments = ["-nostdin", "-hide_banner", "-v", "error", "-y", "-i", input.path,
                         "-map", "0:\(video.index)", "-c:v", "copy"]
        if videoCodec == "hevc" { arguments += ["-tag:v", "hvc1"] }
        if videoCodec == "hevc", probe.dolbyVision?.hasOrdinaryPicture == true {
            // Leave out the Dolby Vision layer (NAL types 62 and 63), so only the ordinary picture is decoded.
            arguments += ["-bsf:v", "filter_units=remove_types=62-63"]
        }

        let audio = probe.streams.filter { $0.codec_type == "audio" }
        for (n, stream) in audio.enumerated() {
            arguments += ["-map", "0:\(stream.index)"]
            let codec = stream.codec_name ?? ""
            if copyableAudio.contains(codec) {
                arguments += ["-c:a:\(n)", "copy"]
            } else if codec == "flac" {
                arguments += ["-c:a:\(n)", "alac"]
            } else {
                // DTS, TrueHD, Opus …: decoded to plain 24-bit PCM, which is as fast as copying.
                // AVFoundation then encodes it to AAC in parallel with the picture. The channel
                // layout must be written, or macOS ignores the track.
                arguments += ["-c:a:\(n)", "pcm_s24le",
                              "-filter:a:\(n)", "aformat=channel_layouts=7.1|5.1|5.0|quad|stereo|mono"]
            }
        }
        arguments += ["-sn", "-dn", "-map_metadata", "0", "-f", "mov", output.path]

        _ = try await run(ffmpeg, arguments)
        try Task.checkCancellation()
    }

    /// Runs a tool and returns its standard output; throws with the end of standard error on failure.
    private static func run(_ tool: URL, _ arguments: [String]) async throws -> Data {
        let process = Process()
        process.executableURL = tool
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let outData = LockedData()
        let errData = LockedData()
        output.fileHandleForReading.readabilityHandler = { outData.append($0.availableData) }
        errors.fileHandleForReading.readabilityHandler = { errData.append($0.availableData) }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                process.terminationHandler = { process in
                    output.fileHandleForReading.readabilityHandler = nil
                    errors.fileHandleForReading.readabilityHandler = nil
                    outData.append(output.fileHandleForReading.readDataToEndOfFile())
                    errData.append(errors.fileHandleForReading.readDataToEndOfFile())
                    if process.terminationStatus == 0 {
                        continuation.resume(returning: outData.value)
                    } else {
                        let message = String(decoding: errData.value, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(throwing: ConverterError.ffmpeg(String(message.suffix(400))))
                    }
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

/// Moves and cuts the cues of an .srt to a trimmed part of the movie.
enum SRT {
    static func trim(_ text: String, start: Double, length: Double) -> String {
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        var out: [String] = []
        for block in blocks {
            var lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            while lines.first?.isEmpty == true { lines.removeFirst() }
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timing].components(separatedBy: "-->")
            guard parts.count == 2, let from = seconds(parts[0]), let to = seconds(parts[1]) else { continue }
            let newFrom = max(from - start, 0), newTo = min(to - start, length)
            guard newTo > newFrom + 0.01 else { continue } // outside the kept part
            let body = lines[(timing + 1)...].joined(separator: "\n").trimmingCharacters(in: .newlines)
            guard !body.isEmpty else { continue }
            out.append("\(out.count + 1)\n\(stamp(newFrom)) --> \(stamp(newTo))\n\(body)")
        }
        return out.joined(separator: "\n\n") + "\n"
    }

    /// "01:02:03,456" → seconds.
    static func seconds(_ text: String) -> Double? {
        let clean = text.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
        let fields = clean.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard fields.count == 3, let h = Double(fields[0]), let m = Double(fields[1]), let s = Double(fields[2]) else { return nil }
        return h * 3600 + m * 60 + s
    }

    static func stamp(_ seconds: Double) -> String {
        let ms = Int((seconds * 1000).rounded())
        return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
}

private final class LockedData: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()
    func append(_ more: Data) { lock.lock(); data.append(more); lock.unlock() }
    var value: Data { lock.lock(); defer { lock.unlock() }; return data }
}

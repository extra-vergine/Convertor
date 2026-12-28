import CoreGraphics
import Foundation
import NaturalLanguage
import Vision

/// Reads a film's picture subtitles (DVD, Blu-ray) with the text recognition built into macOS, so they can
/// be stored as normal subtitles. Everything happens on this Mac.
enum PictureSubtitleReader {
    /// A subtitle track inside the film that isn't text.
    struct Track: Equatable, Sendable {
        var stream: Int
        var codec: String
        /// ISO 639-2 code such as "eng", if known.
        var language: String?
    }

    struct Result: Sendable {
        /// The tracks that were read, as .srt files, by their stream number in the film.
        var subtitles: [Int: FFmpeg.Subtitle] = [:]
        /// Languages of the tracks that couldn't be read well enough.
        var leftOut: [String] = []
    }

    static let codecs: Set<String> = ["dvd_subtitle", "hdmv_pgs_subtitle"]

    /// `range`: the part of the film (in seconds) that is needed. The .srt files, timed from the film's beginning,
    /// go into `folder`. `progress` goes from 0 to 1.
    static func read(_ tracks: [Track], in input: URL, range: ClosedRange<Double>, folder: URL,
                     log: @escaping @Sendable (String) -> Void,
                     progress: @escaping @Sendable (Double) -> Void) async throws -> Result {
        let started = Date()
        var result = Result()
        for track in tracks where !codecs.contains(track.codec) {
            log("Left out \(name(track.language)) subtitles in a format that can't be read: \(track.codec)")
            result.leftOut.append(name(track.language))
        }
        let tracks = tracks.filter { codecs.contains($0.codec) }
        guard !tracks.isEmpty else { return result }
        let dump = try await FFmpeg.subtitlePackets(in: input)
        let films = tracks.map { track in
            SubtitleText.timed(dump.cues(stream: track.stream, codec: track.codec), filmEnd: range.upperBound).filter {
                $0.start < range.upperBound && ($0.end ?? 0) > range.lowerBound
            }
        }
        let total = max(films.reduce(0) { $0 + $1.count }, 1)
        var before = 0
        for (track, cues) in zip(tracks, films) {
            try Task.checkCancellation()
            guard !cues.isEmpty else {
                log("Picture subtitles (\(name(track.language))): nothing to read")
                continue
            }
            let done = before
            before += cues.count
            var language = track.language
            if language == nil { language = try await detectLanguage(of: cues) }
            guard let language, let languages = recognitionLanguages(for: language) else {
                log("Picture subtitles (\(name(language))): macOS can't read this language, left out")
                result.leftOut.append(name(language))
                continue
            }
            let texts = try await recognise(cues.map { ($0.picture, scale(for: $0)) }, languages: languages) { count in
                progress(Double(done + count) / Double(total))
            }.map { SubtitleText.repair($0, language: language) }
            let unread = texts.filter(\.isEmpty).count
            log("Picture subtitles (\(name(language))): read \(cues.count - unread) of \(cues.count)")
            guard unread * 3 <= cues.count else { // too many gaps to be of use
                result.leftOut.append(name(language))
                continue
            }
            let file = folder.appendingPathComponent("\(track.stream).srt")
            let srt = SubtitleText.srt(cues, texts: texts)
            guard !srt.isEmpty else { continue }
            try srt.write(to: file, atomically: true, encoding: .utf8)
            result.subtitles[track.stream] = FFmpeg.Subtitle(file: file, stream: nil, language: language)
        }
        log(String(format: "Reading picture subtitles took %.1f s", Date().timeIntervalSince(started)))
        return result
    }

    /// "English" for "eng".
    static func name(_ language: String?) -> String {
        language.flatMap { Locale(identifier: "en").localizedString(forLanguageCode: $0) } ?? "unknown language"
    }

    /// What the row says, or nil if there was nothing to read or leave out.
    static func note(read: [String], leftOut: [String]) -> String? {
        var parts: [String] = []
        if !read.isEmpty {
            parts.append("Subtitles read from pictures (\(unique(read))), may have small errors")
        }
        if !leftOut.isEmpty { parts.append("Subtitles left out (\(unique(leftOut)))") }
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }

    private static func unique(_ names: [String]) -> String {
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }.joined(separator: ", ")
    }

    // MARK: Recognition

    /// Vision's names for a language ("de-DE" for "deu"), or nil if it can't read it.
    static func recognitionLanguages(for language: String) -> [String]? {
        guard let supported = try? VNRecognizeTextRequest().supportedRecognitionLanguages() else { return nil }
        // Norwegian comes as "nor" in films and as Bokmål and Nynorsk in Vision.
        let codes: Set<String> = language == "nor" ? ["nor", "nob", "nno"] : [language]
        let matching = supported.filter { FFmpeg.alpha3(String($0.prefix { $0 != "-" })).map(codes.contains) ?? false }
        return matching.isEmpty ? nil : matching
    }

    /// Small letters are read better enlarged; DVD letters are only about 25 pixels high.
    private static func scale(for cue: PictureCue) -> CGFloat {
        min(max(1800 / CGFloat(cue.videoHeight), 1), 4)
    }

    /// The language of an unmarked track, from up to 20 subtitles spread over the film. nil if unclear.
    private static func detectLanguage(of cues: [PictureCue]) async throws -> String? {
        let step = max(cues.count / 20, 1)
        let sample = stride(from: 0, to: cues.count, by: step).prefix(20).map { (cues[$0].picture, scale(for: cues[$0])) }
        let text = try await recognise(sample, languages: []) { _ in }.joined(separator: "\n")
        let recogniser = NLLanguageRecognizer()
        recogniser.processString(text)
        guard let best = recogniser.languageHypotheses(withMaximum: 1).first, best.value > 0.6 else { return nil }
        return FFmpeg.alpha3(String(best.key.rawValue.prefix { $0 != "-" }))
    }

    /// Reads pictures, a few at a time, and returns their texts in the same order ("" if nothing was found).
    private static func recognise(_ pictures: [(InkPicture, CGFloat)], languages: [String],
                                  progress: (Int) -> Void) async throws -> [String] {
        var texts = [String](repeating: "", count: pictures.count)
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            var next = 0
            func startNext() {
                guard next < pictures.count else { return }
                let index = next
                let (picture, scale) = pictures[index]
                next += 1
                group.addTask {
                    try Task.checkCancellation()
                    return (index, try recognise(picture, scale: scale, languages: languages))
                }
            }
            for _ in 0..<4 { startNext() }
            var done = 0
            while let (index, text) = try await group.next() {
                texts[index] = text
                done += 1
                progress(done)
                startNext()
            }
        }
        return texts
    }

    /// The text in one picture. `languages` as Vision names them; empty = any.
    static func recognise(_ picture: InkPicture, scale: CGFloat, languages: [String]) throws -> String {
        // Very short lines ("No.") are sometimes missed at one size and found at another.
        for scale in [scale, scale * 1.6] {
            let text = try autoreleasepool { () -> String in
                guard let image = image(of: picture, scale: scale) else { return "" }
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                if languages.isEmpty {
                    request.automaticallyDetectsLanguage = true
                } else {
                    request.recognitionLanguages = languages
                }
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                return SubtitleText.layOut((request.results ?? []).compactMap { found in
                    found.topCandidates(1).first.map { RecognisedText(text: $0.string, box: found.boundingBox) }
                })
            }
            if !text.isEmpty { return text }
        }
        return ""
    }

    /// Black letters on white with room around them, like a printed page.
    static func image(of picture: InkPicture, scale: CGFloat) -> CGImage? {
        let page = picture.pixels.map { 255 - $0 }
        let grey = CGColorSpaceCreateDeviceGray()
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)
        guard let provider = CGDataProvider(data: Data(page) as CFData),
              let letters = CGImage(width: picture.width, height: picture.height, bitsPerComponent: 8, bitsPerPixel: 8,
                                    bytesPerRow: picture.width, space: grey, bitmapInfo: info, provider: provider,
                                    decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let size = CGSize(width: CGFloat(picture.width) * scale, height: CGFloat(picture.height) * scale)
        let margin: CGFloat = 40
        let width = Int(size.width + 2 * margin), height = Int(size.height + 2 * margin)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: grey, bitmapInfo: info.rawValue) else { return nil }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(letters, in: CGRect(origin: CGPoint(x: margin, y: margin), size: size))
        return context.makeImage()
    }
}

extension FFmpeg {
    /// Every subtitle packet of a film. FFprobe prints them; they are taken in while it runs, because that text
    /// is several times larger than the packets.
    static func subtitlePackets(in input: URL) async throws -> PacketDumpParser {
        guard let ffprobe = tool("ffprobe") else { throw ConverterError.ffmpegMissing(input.pathExtension.lowercased()) }
        let process = Process()
        process.executableURL = ffprobe
        process.arguments = ["-v", "error", "-select_streams", "s", "-show_packets", "-show_data", "-show_entries",
                             "packet=stream_index,pts_time,duration_time,data:stream=index,extradata:format=start_time",
                             "-of", "default", input.path]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        // Not waitUntilExit(): on a background thread it sometimes misses the end and waits forever.
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        try process.run()
        return try await withTaskCancellationHandler {
            let parser = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PacketDumpParser, Error>) in
                // Its own thread: reading waits for FFprobe, which goes through the whole film.
                DispatchQueue.global(qos: .utility).async {
                    var parser = PacketDumpParser()
                    do {
                        while let chunk = try output.fileHandleForReading.read(upToCount: 1 << 16), !chunk.isEmpty {
                            parser.add(chunk)
                        }
                    } catch {
                        process.terminate()
                        continuation.resume(throwing: error)
                        return
                    }
                    ended.wait()
                    if process.terminationStatus == 0 {
                        continuation.resume(returning: parser)
                    } else {
                        continuation.resume(throwing: ConverterError.ffmpeg("the picture subtitles couldn't be unpacked"))
                    }
                }
            }
            try Task.checkCancellation()
            return parser
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}

/// Reads the picture subtitles while the film is being encoded, so it rarely takes extra time.
final class PictureSubtitleJob: Sendable {
    private let task: Task<PictureSubtitleReader.Result, Error>
    private let folder: URL
    private let state = State()

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var fraction = 0.0
        private var listener: (@Sendable (Double) -> Void)?
        func update(_ value: Double) {
            lock.lock()
            fraction = value
            let listener = listener
            lock.unlock()
            listener?(value)
        }
        func listen(_ new: @escaping @Sendable (Double) -> Void) {
            lock.lock()
            listener = new
            let value = fraction
            lock.unlock()
            new(value)
        }
    }

    init(tracks: [PictureSubtitleReader.Track], in input: URL, range: ClosedRange<Double>,
         log: @escaping @Sendable (String) -> Void) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Convertor-subtitles-\(UUID().uuidString)", isDirectory: true)
        let state = state
        self.folder = folder
        task = Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try await PictureSubtitleReader.read(tracks, in: input, range: range, folder: folder, log: log,
                                                        progress: { state.update($0) })
        }
    }

    /// Waits for the result. `progress` is only called while waiting.
    func result(progress: @escaping @Sendable (Double) -> Void) async throws -> PictureSubtitleReader.Result {
        state.listen(progress)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Stops reading if it is still going on, and deletes the temporary files.
    func cleanUp() {
        task.cancel()
        try? FileManager.default.removeItem(at: folder)
    }
}

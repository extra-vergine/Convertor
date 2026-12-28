import Foundation

/// What the original says about itself: chapters, tags, cover picture, and the languages and names of its
/// audio tracks. Read with ffprobe, so it works the same for MKV, MP4, MOV and the rest.
public struct SourceInfo: Equatable, Sendable {
    public struct Chapter: Equatable, Sendable {
        /// Seconds from the start of the movie.
        public var start: Double
        public var end: Double
        public var title: String
    }

    struct AudioTrack: Equatable, Sendable {
        /// ISO 639-2 code such as "deu", if known.
        var language: String?
        /// "Director's commentary", "Deutsch 5.1" …
        var name: String?
    }

    public var chapters: [Chapter] = []
    /// The tags that can be edited in Preview.
    public var tags = OutputMetadata()
    /// Every other tag worth keeping, with lower-case names as FFmpeg gives them ("album", "show" …).
    var otherTags: [String: String] = [:]
    var audioTracks: [AudioTrack] = []
    /// Stream index of the cover picture.
    var coverStream: Int?

    public static func read(_ url: URL) async throws -> SourceInfo {
        try parse(await FFmpeg.describe(url), isCameraFormat: !FFmpeg.needsPreviewCopy(url))
    }

    // MARK: Reading

    private struct Probe: Decodable {
        struct Stream: Decodable {
            struct Disposition: Decodable { var attached_pic: Int? }
            var index: Int
            var codec_type: String?
            var codec_name: String?
            var disposition: Disposition?
            var tags: [String: String]?
        }
        struct Chapter: Decodable {
            var start_time: String?
            var end_time: String?
            var tags: [String: String]?
        }
        struct Format: Decodable { var tags: [String: String]? }
        var streams: [Stream]?
        var chapters: [Chapter]?
        var format: Format?
    }

    /// `isCameraFormat`: .mov/.mp4, where the file's creation time is when it was filmed or made.
    /// In an MKV it's only when the MKV was put together.
    static func parse(_ json: Data, isCameraFormat: Bool) throws -> SourceInfo {
        let probe = try JSONDecoder().decode(Probe.self, from: json)
        var info = SourceInfo()
        info.chapters = (probe.chapters ?? []).compactMap { chapter in
            guard let start = chapter.start_time.flatMap(Double.init) else { return nil }
            return Chapter(start: start, end: chapter.end_time.flatMap(Double.init) ?? start,
                           title: clean(lowercased(chapter.tags)["title"]))
        }
        for stream in probe.streams ?? [] {
            let tags = lowercased(stream.tags)
            if stream.codec_type == "audio" {
                let name = clean(tags["title"] ?? tags["name"])
                info.audioTracks.append(AudioTrack(language: FFmpeg.alpha3(tags["language"]), name: name.isEmpty ? nil : name))
            } else if stream.disposition?.attached_pic == 1, ["mjpeg", "png"].contains(stream.codec_name) {
                // MKV files can hold several pictures; "cover.jpg" is the main one.
                if info.coverStream == nil || tags["filename"]?.lowercased().hasPrefix("cover.") == true {
                    info.coverStream = stream.index
                }
            }
        }
        info.readTags(lowercased(probe.format?.tags), isCameraFormat: isCameraFormat)
        return info
    }

    /// About the file rather than the movie, so wrong or useless in the new file.
    private static let technicalTags: Set<String> = [
        "encoder", "encoding_tool", "encoded_by", "software", "major_brand", "minor_version", "compatible_brands",
        "creation_time", "duration", "handler_name", "vendor_id", "timecode", "hd_video", "gapless_playback",
        "itunsmpb", "itunnorm", "bps", "number_of_frames", "number_of_bytes",
    ]
    private static let quickTimePrefix = "com.apple.quicktime."

    private mutating func readTags(_ raw: [String: String], isCameraFormat: Bool) {
        // "com.apple.quicktime.title" and "title" are the same thing; the plain one wins.
        var all: [String: String] = [:]
        for (key, value) in raw where key.hasPrefix(Self.quickTimePrefix) {
            all[String(key.dropFirst(Self.quickTimePrefix.count))] = value
        }
        for (key, value) in raw where !key.hasPrefix(Self.quickTimePrefix) { all[key] = value }
        all = all.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }

        func take(_ names: String...) -> String {
            let found = names.compactMap { all[$0] }.first ?? ""
            for name in names { all[name] = nil }
            return found
        }
        tags.title = take("title", "displayname")
        // Convertor's own field is "Artist / Director". A director tag is also kept as it is.
        tags.artist = take("artist")
        if tags.artist.isEmpty { tags.artist = all["director"] ?? "" }
        tags.year = take("date", "year", "date_released", "date_release")
        tags.genre = take("genre")
        tags.comment = take("comment")
        tags.description = take("description")

        if isCameraFormat, all["creationdate"] == nil, let made = all["creation_time"],
           let year = Int(made.prefix(4)), year > 1970 { // 1904 and 1970 mean "not set"
            all["creationdate"] = made
        }
        otherTags = all.filter { key, _ in
            !Self.technicalTags.contains(key) && !key.hasPrefix("_statistics") && !key.contains("/")
        }
    }

    /// Lower-case names. FFmpeg lists a tag that has a language twice, as "title" and "title-eng": one is enough.
    private static func lowercased(_ tags: [String: String]?) -> [String: String] {
        var result: [String: String] = [:]
        var translated: [String: String] = [:]
        for (key, value) in (tags ?? [:]).sorted(by: { $0.key < $1.key }) {
            let key = key.lowercased()
            if let dash = key.lastIndex(of: "-"), key.distance(from: dash, to: key.endIndex) == 4 {
                let base = String(key[..<dash])
                if translated[base] == nil { translated[base] = value }
            } else {
                result[key] = value
            }
        }
        return result.merging(translated) { plain, _ in plain }
    }

    /// One line, no surrounding spaces.
    private static func clean(_ text: String?) -> String {
        (text ?? "").components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    // MARK: Chapters

    /// The chapters of the part of the movie from `start` that is `length` seconds long, moved to match.
    /// They follow each other without gaps, and every one has a title.
    func chapters(from start: Double, length: Double) -> [Chapter] {
        var sorted: [Chapter] = []
        for (n, chapter) in chapters.enumerated().sorted(by: { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }) {
            var chapter = chapter
            // MKV can nest chapters: the first of several that start together stands for them all.
            if let last = sorted.last, chapter.start - last.start < 0.05 { continue }
            if chapter.title.isEmpty { chapter.title = "Chapter \(n + 1)" }
            sorted.append(chapter)
        }
        var kept: [Chapter] = []
        for (n, chapter) in sorted.enumerated() {
            let next = n + 1 < sorted.count ? sorted[n + 1].start : .infinity
            let from = max(chapter.start - start, 0), to = min(next - start, length)
            // Leaves out what was trimmed off, and slivers at the very end that no player can show.
            guard to - from > 0.05 else { continue }
            kept.append(Chapter(start: from, end: to, title: chapter.title))
        }
        return kept
    }

    /// The chapters as an FFmpeg metadata file.
    static func ffmetadata(_ chapters: [Chapter]) -> String {
        var text = ";FFMETADATA1\n"
        for chapter in chapters {
            var title = ""
            for character in chapter.title {
                if "=;#\\".contains(character) { title += "\\" }
                title.append(character)
            }
            text += "[CHAPTER]\nTIMEBASE=1/1000\nSTART=\(Int((chapter.start * 1000).rounded()))\n"
            text += "END=\(Int((chapter.end * 1000).rounded()))\ntitle=\(title)\n"
        }
        return text
    }
}

/// Everything written into the new file's tags: what was typed in Preview, and the original's for the rest.
struct OutputTags: Sendable {
    var main: OutputMetadata
    var other: [String: String] = [:]
    /// JPEG or PNG.
    var cover: Data?

    init(edited: OutputMetadata, source: SourceInfo?, cover: Data? = nil) {
        main = edited
        self.cover = cover
        guard let source else { return }
        main.fill(from: source.tags)
        other = source.otherTags
    }

    /// The other tags an .mp4 has a place for, by FFmpeg's names. The rest only fit in a .mov.
    static let mp4Tags: Set<String> = [
        "album", "album_artist", "composer", "copyright", "grouping", "lyrics", "synopsis", "show", "episode_id",
        "network", "keywords", "season_number", "episode_sort", "media_type", "compilation",
    ]

    var mp4Other: [String: String] { other.filter { Self.mp4Tags.contains($0.key) } }

    var ffmpegPairs: [(String, String)] {
        main.ffmpegPairs + mp4Other.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    /// Names Apple has defined for QuickTime files, after "com.apple.quicktime.".
    private static let quickTimeNames: Set<String> = [
        "album", "author", "camera.identifier", "collection.user", "composer", "copyright", "creationdate", "director",
        "information", "keywords", "location.iso6709", "make", "model", "producer", "publisher", "rating.user",
    ]

    /// Name of another tag in a .mov. Tags Apple has no name for ("show") keep the name they had.
    static func quickTimeKey(_ name: String) -> String {
        switch name {
        // Apple's spelling; names were made lower-case when read.
        case "location.iso6709": "com.apple.quicktime.location.ISO6709"
        case let name where quickTimeNames.contains(name): "com.apple.quicktime." + name
        default: name
        }
    }
}

extension OutputMetadata {
    /// Fills in fields that were left blank.
    mutating func fill(from source: OutputMetadata) {
        for field in [\OutputMetadata.title, \.artist, \.year, \.genre, \.comment, \.description]
        where self[keyPath: field].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self[keyPath: field] = source[keyPath: field]
        }
    }
}

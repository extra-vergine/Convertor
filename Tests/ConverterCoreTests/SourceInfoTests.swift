import AVFoundation
import Foundation
import Testing
@testable import ConverterCore

@Suite struct SourceInfoTests {
    static let mkv = Data(#"""
    {"streams": [
      {"index": 0, "codec_type": "video", "codec_name": "h264", "disposition": {"attached_pic": 0}},
      {"index": 1, "codec_type": "audio", "codec_name": "ac3", "tags": {"language": "ger", "title": "Deutsch 5.1", "BPS": "640000"}},
      {"index": 2, "codec_type": "audio", "codec_name": "aac", "tags": {"language": "und"}},
      {"index": 3, "codec_type": "video", "codec_name": "mjpeg", "disposition": {"attached_pic": 1}, "tags": {"filename": "small_cover.jpg"}},
      {"index": 4, "codec_type": "video", "codec_name": "mjpeg", "disposition": {"attached_pic": 1}, "tags": {"filename": "cover.jpg"}}],
     "chapters": [
      {"start_time": "0.000000", "end_time": "60.000000", "tags": {"title": "Opening"}},
      {"start_time": "60.000000", "end_time": "150.000000", "tags": {"title": "The  Alps"}},
      {"start_time": "60.000000", "end_time": "90.000000", "tags": {"title": "Nested"}},
      {"start_time": "150.000000", "end_time": "200.000000"}],
     "format": {"tags": {"title": "Heidi", "DIRECTOR": "Luigi Comencini", "DATE_RELEASED": "1952", "SHOW": "Classics",
      "ENCODER": "libebml", "creation_time": "2015-01-01T00:00:00.000000Z", "DESCRIPTION-eng": "A girl in the Alps"}}}
    """#.utf8)

    @Test func readsTagsWhateverTheirSpelling() throws {
        let info = try SourceInfo.parse(Self.mkv, isCameraFormat: false)
        #expect(info.tags.title == "Heidi")
        #expect(info.tags.artist == "Luigi Comencini")
        #expect(info.tags.year == "1952")
        #expect(info.tags.description == "A girl in the Alps")
        // The rest is kept too, but not what describes the old file.
        #expect(info.otherTags == ["director": "Luigi Comencini", "show": "Classics"])
        #expect(info.audioTracks == [.init(language: "deu", name: "Deutsch 5.1"), .init(language: nil, name: nil)])
        #expect(info.coverStream == 4)
    }

    @Test func oldLanguageCodesAreUnderstood() {
        #expect(["ger", "deu", "de", "fre", "dut", "eng", "und", "xx9"].map { FFmpeg.alpha3($0) }
                == ["deu", "deu", "deu", "fra", "nld", "eng", nil, nil])
    }

    @Test func readsQuickTimeTags() throws {
        let json = Data(#"""
        {"format": {"tags": {"com.apple.quicktime.title": "Holiday", "com.apple.quicktime.make": "Apple",
         "com.apple.quicktime.location.ISO6709": "+46.9+007.4/", "creation_time": "2024-07-01T10:00:00.000000Z"}}}
        """#.utf8)
        let info = try SourceInfo.parse(json, isCameraFormat: true)
        #expect(info.tags.title == "Holiday")
        #expect(info.otherTags["make"] == "Apple")
        #expect(info.otherTags["creationdate"] == "2024-07-01T10:00:00.000000Z")
        #expect(OutputTags.quickTimeKey("location.iso6709") == "com.apple.quicktime.location.ISO6709")
        #expect(OutputTags.quickTimeKey("show") == "show")
    }

    @Test func chaptersFollowEachOtherAndHaveNames() throws {
        let chapters = try SourceInfo.parse(Self.mkv, isCameraFormat: false).chapters(from: 0, length: 200)
        #expect(chapters == [.init(start: 0, end: 60, title: "Opening"), .init(start: 60, end: 150, title: "The  Alps"),
                             .init(start: 150, end: 200, title: "Chapter 4")])
    }

    @Test func chaptersAreMovedAndCutWhenTrimmed() throws {
        let chapters = try SourceInfo.parse(Self.mkv, isCameraFormat: false).chapters(from: 100, length: 80)
        #expect(chapters == [.init(start: 0, end: 50, title: "The  Alps"), .init(start: 50, end: 80, title: "Chapter 4")])
    }

    @Test func whatWasTypedInPreviewWins() throws {
        var edited = OutputMetadata()
        edited.title = "Heidi (restored)"
        edited.year = " "
        let tags = OutputTags(edited: edited, source: try SourceInfo.parse(Self.mkv, isCameraFormat: false))
        #expect(tags.main.title == "Heidi (restored)")
        #expect(tags.main.year == "1952")
        // An .mp4 has a place for the show, but not for a director.
        #expect(tags.mp4Other == ["show": "Classics"])
    }

    @Test func chapterFileIsEscaped() {
        let text = SourceInfo.ffmetadata([.init(start: 1.5, end: 2, title: #"a=b;c#d\e"#)])
        #expect(text.contains("START=1500\nEND=2000\ntitle=a\\=b\\;c\\#d\\\\e\n"))
    }
}

/// Converts a tiny movie with the real engine and looks at the result the way QuickTime Player does.
/// Needs the bundled FFmpeg (scripts/mac.sh ffmpeg) and a Media Engine.
@Suite(.enabled(if: FFmpeg.isAvailable)) struct ChaptersEndToEndTests {
    static let chapters: [SourceInfo.Chapter] = [
        .init(start: 0, end: 2, title: "Anfang; 1 = ä"), .init(start: 2, end: 4, title: "Mitte"),
        .init(start: 4, end: 6, title: "Schluss"),
    ]

    /// Six seconds of grey getting lighter, with chapters and tags.
    static func makeSource(in folder: URL) async throws -> URL {
        let plain = folder.appendingPathComponent("plain.mov")
        let writer = try AVAssetWriter(outputURL: plain, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 360,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360,
        ])
        writer.add(video)
        #expect(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<144 {
            while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try #require(adaptor.pixelBufferPool), &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            for plane in 0..<2 {
                memset(CVPixelBufferGetBaseAddressOfPlane(pixels, plane), plane == 0 ? 60 + Int32(frame) : 128,
                       CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane))
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            #expect(adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 24)))
        }
        video.markAsFinished()
        await writer.finishWriting()
        let source = folder.appendingPathComponent("Film.mp4")
        try await FFmpeg.embed(subtitles: [], chapters: chapters, in: plain, output: source,
                               metadata: [("title", "Der Film"), ("date", "1999"), ("show", "Classics")])
        return source
    }

    static func chapterTitles(_ url: URL) async throws -> [(String, Double)] {
        let asset = AVURLAsset(url: url)
        let locales = try await asset.load(.availableChapterLocales)
        let locale = try #require(locales.first)
        var found: [(String, Double)] = []
        for group in try await asset.loadChapterMetadataGroups(withTitleLocale: locale) {
            for item in AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle) {
                found.append((try await item.load(.stringValue) ?? "", group.timeRange.start.seconds))
            }
        }
        return found
    }

    @Test(arguments: ["mov", "mp4"]) func resultHasChaptersTagsAndSubtitleLanguage(ext: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ConvertorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try await Self.makeSource(in: folder)
        try "1\n00:00:01,000 --> 00:00:03,000\nGrüezi\n".write(
            to: folder.appendingPathComponent("Film.de.srt"), atomically: true, encoding: .utf8)

        var options = ConversionOptions()
        options.targetBox = nil
        options.trimStart = 1
        options.metadata.genre = "Drama"
        options.playThroughCheck = true
        let output = folder.appendingPathComponent("Result.\(ext)")
        let report = try await Converter().convert(input: source, output: output, options: options)
        #expect(report.playedThrough)
        #expect(report.expected?.chapters == 3)

        let titles = try await Self.chapterTitles(output)
        #expect(titles.map(\.0) == Self.chapters.map(\.title))
        for (found, expected) in zip(titles.map(\.1), [0.0, 1, 3]) { #expect(abs(found - expected) < 0.05) }

        let info = try await SourceInfo.read(output)
        #expect(info.tags.title == "Der Film")
        #expect(info.tags.year == "1999")
        #expect(info.tags.genre == "Drama")
        #expect(info.otherTags["show"] == "Classics")
        // Finder and Spotlight read the common title.
        let common = try await AVURLAsset(url: output).load(.commonMetadata)
        let title = try #require(AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierTitle).first)
        let text = try await title.load(.stringValue)
        #expect(text == "Der Film")

        let subtitles = try await AVURLAsset(url: output).loadTracks(withMediaType: .subtitle)
        let language = try await #require(subtitles.first).load(.languageCode)
        #expect(language == "deu")
    }
}

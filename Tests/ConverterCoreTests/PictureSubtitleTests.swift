import CoreGraphics
import CoreText
import Foundation
import Testing
@testable import ConverterCore

@Suite struct InkPictureTests {
    /// "o" outline, "x" letter, "." nothing.
    func ink(_ rows: [String], letter: UInt8, outline: UInt8) -> InkPicture? {
        let all = Array(rows.joined())
        return InkPicture(luma: all.map { $0 == "x" ? letter : outline }, alpha: all.map { $0 == "." ? 0 : 255 },
                          width: rows[0].count, height: rows.count)
    }
    let drawing = [".......", ".ooooo.", ".oxxxo.", ".oxoxo.", ".ooooo.", "......."]

    @Test func findsWhiteLettersWithBlackOutline() throws {
        let picture = try #require(ink(drawing, letter: 235, outline: 16))
        #expect(picture.width == 3 && picture.height == 2)
        #expect(picture.pixels == [255, 255, 255, 255, 0, 255])
    }

    @Test func findsBlackLettersWithWhiteOutline() throws {
        let picture = try #require(ink(drawing, letter: 16, outline: 235))
        #expect(picture.pixels == [255, 255, 255, 255, 0, 255])
    }

    @Test func oneColourIsAllLetters() throws {
        let picture = try #require(ink([".....", ".xxx.", "....."], letter: 200, outline: 200))
        #expect(picture.width == 3 && picture.height == 1)
        #expect(picture.pixels == [255, 255, 255])
    }

    @Test func nothingDrawnIsNoPicture() {
        #expect(ink(["....", "...."], letter: 235, outline: 16) == nil)
    }
}

@Suite struct VobSubTests {
    static let header = """
    size: 720x480
    palette: 000000, ffffff, 808080, 101010, 000000, 000000, 000000, 000000, \
    000000, 000000, 000000, 000000, 000000, 000000, 000000, 000000
    """

    /// An 8×4 subtitle: a box of colour 2 (dark) with a 4×2 block of colour 1 (white) in the middle.
    static func packet(colours: [UInt8] = [0x03, 0x10]) -> SubtitlePacket {
        let border: [UInt8] = [0x22] // 8 × colour 2: length and colour in 8 bits
        // 2 × colour 2 = 1010, 4 × colour 1 = 0001 0001, 2 × colour 2 = 1010.
        let line: [UInt8] = [0xA1, 0x1A]
        let top = border + line, bottom = line + border
        let pixels = top + bottom
        let control = 4 + pixels.count
        let last = control + 4 + 2 + 3 + 3 + 7 + 5
        func word(_ value: Int) -> [UInt8] { [UInt8(value >> 8), UInt8(value & 255)] }
        var data = word(0) + word(control) + pixels
        data += word(0) + word(last)                                        // at 0
        data += [0x00, 0x01, 0x03] + colours + [0x04, 0x0F, 0xF0]           // forced, show, colours, alphas
        data += [0x05, 0x00, 0x00, 0x07, 0x00, 0x00, 0x03]                  // x 0…7, y 0…3
        data += [0x06] + word(4) + word(4 + top.count)
        data += word(176) + word(last) + [0x02, 0xFF]                       // 176 × 1024 / 90000 s: hide
        return SubtitlePacket(start: 10, duration: nil, data: data)
    }

    @Test func decodesPictureAndTimes() throws {
        let cue = try #require(VobSubDecoder(header: Self.header).cue(from: Self.packet()))
        #expect(cue.start == 10)
        #expect(abs(try #require(cue.end) - 12.0025) < 0.001)
        #expect(cue.videoHeight == 480)
        #expect(cue.picture.width == 4 && cue.picture.height == 2)
        #expect(cue.picture.pixels.allSatisfy { $0 == 255 })
    }

    @Test func worksWithoutPalette() throws {
        let cue = try #require(VobSubDecoder(header: "").cue(from: Self.packet()))
        #expect(cue.picture.width == 4 && cue.picture.height == 2)
        #expect(cue.videoHeight == 576)
    }

    @Test func damagedPacketsAreHarmless() {
        let good = Self.packet().data
        let decoder = VobSubDecoder(header: Self.header)
        for length in 0..<good.count {
            _ = decoder.cue(from: SubtitlePacket(start: 0, duration: nil, data: Array(good.prefix(length))))
        }
        for i in good.indices {
            for value: UInt8 in [0, 1, 0x7F, 0xFF] {
                var bad = good
                bad[i] = value
                _ = decoder.cue(from: SubtitlePacket(start: 0, duration: nil, data: bad))
            }
        }
    }
}

@Suite struct PGSTests {
    static func segment(_ type: UInt8, _ body: [UInt8]) -> [UInt8] {
        [type, UInt8(body.count >> 8), UInt8(body.count & 255)] + body
    }

    /// 1920×1080 screen with one 6×3 object: white (1) in the middle of black (2).
    static let screen: [UInt8] = {
        let border: [UInt8] = [0, 0x86, 2, 0, 0], middle: [UInt8] = [2, 0, 0x84, 1, 2, 0, 0]
        let data = border + middle + border
        let size = data.count + 4
        return segment(0x16, [0x07, 0x80, 0x04, 0x38, 0x10, 0, 0, 0x80, 0, 0, 1, 0, 0, 0, 0, 1, 0, 3, 0x84])
            + segment(0x14, [0, 0, 1, 235, 128, 128, 255, 2, 16, 128, 128, 255])
            + segment(0x15, [0, 0, 0, 0xC0, 0, 0, UInt8(size), 0, 6, 0, 3] + data)
            + segment(0x80, [])
    }()
    static let clear = segment(0x16, [0x07, 0x80, 0x04, 0x38, 0x10, 0, 1, 0, 0, 0, 0]) + segment(0x80, [])

    @Test func subtitleEndsAtTheNextScreen() throws {
        var decoder = PGSDecoder()
        #expect(decoder.add(SubtitlePacket(start: 5, duration: nil, data: Self.screen)).isEmpty)
        let cue = try #require(decoder.add(SubtitlePacket(start: 7.5, duration: nil, data: Self.clear)).first)
        #expect(cue.start == 5 && cue.end == 7.5 && cue.videoHeight == 1080)
        #expect(cue.picture.width == 4 && cue.picture.height == 1)
        #expect(decoder.finish() == nil)
    }

    @Test func lastSubtitleIsKept() {
        var decoder = PGSDecoder()
        _ = decoder.add(SubtitlePacket(start: 5, duration: nil, data: Self.screen))
        #expect(decoder.finish()?.start == 5)
    }

    @Test func damagedPacketsAreHarmless() {
        for i in Self.screen.indices {
            for value: UInt8 in [0, 1, 0x7F, 0xFF] {
                var bad = Self.screen
                bad[i] = value
                var decoder = PGSDecoder()
                _ = decoder.add(SubtitlePacket(start: 0, duration: nil, data: bad))
                _ = decoder.add(SubtitlePacket(start: 1, duration: nil, data: Array(bad.prefix(i))))
            }
        }
    }
}

@Suite struct PacketDumpTests {
    /// As FFprobe 7.1.1 prints it for an .m2ts (with a note in the packet) and the header of a DVD track.
    static let dump = """
    [PACKET]
    stream_index=1
    pts_time=101.500000
    duration_time=2.000000
    data=
    00000000: 1600 1307 8004 3810 0000 8000 0001 5b2f  ......8.......[/
    00000010: 41                                       A

    [SIDE_DATA]
    side_data_type=MPEGTS Stream ID
    id=189
    [/SIDE_DATA]
    [/PACKET]
    [PACKET]
    stream_index=1
    pts_time=N/A
    data=
    00000000: 16                                       .

    [/PACKET]
    [STREAM]
    index=1
    extradata=
    00000000: 7369 7a65 3a20 3732 3078 3438 300a       size: 720x480.

    [/STREAM]
    [FORMAT]
    start_time=100.000000
    [/FORMAT]

    """

    @Test(arguments: [1, 7, 4096]) func readsPacketsInAnyPieces(size: Int) {
        var parser = PacketDumpParser()
        let data = Data(Self.dump.utf8)
        for start in stride(from: 0, to: data.count, by: size) {
            parser.add(data.subdata(in: start..<min(start + size, data.count)))
        }
        let expected: [UInt8] = [0x16, 0, 0x13, 7, 0x80, 4, 0x38, 0x10, 0, 0, 0x80, 0, 0, 1, 0x5B, 0x2F, 0x41]
        #expect(parser.packets[1] == [SubtitlePacket(start: 101.5, duration: 2, data: expected)])
        #expect(parser.headers[1].map { String(decoding: $0, as: UTF8.self) } == "size: 720x480\n")
        #expect(parser.startTime == 100)
    }

    @Test func timesCountFromTheBeginningOfTheFilm() {
        let bytes = VobSubTests.packet().data
        var text = "[PACKET]\nstream_index=2\npts_time=110.0\ndata=\n"
        for line in stride(from: 0, to: bytes.count, by: 16) {
            text += String(format: "%08x: ", line)
            for (n, byte) in bytes[line..<min(line + 16, bytes.count)].enumerated() {
                text += String(format: "%02x", byte) + (n % 2 == 1 ? " " : "")
            }
            text += "\n"
        }
        text += "\n[/PACKET]\n[FORMAT]\nstart_time=100.0\n[/FORMAT]\n"
        var parser = PacketDumpParser()
        parser.add(Data(text.utf8))
        #expect(parser.cues(stream: 2, codec: "dvd_subtitle").map(\.start) == [10])
    }
}

@Suite struct PacketReadingTests {
    /// Waiting for FFprobe once hung in about 1 of 7 conversions.
    @Test(.enabled(if: FFmpeg.isAvailable), .timeLimit(.minutes(1))) func neverHangs() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).srt")
        defer { try? FileManager.default.removeItem(at: file) }
        try "1\n00:00:01,000 --> 00:00:02,000\nHello\n".write(to: file, atomically: true, encoding: .utf8)
        for _ in 0..<50 {
            try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<4 { group.addTask { try await FFmpeg.subtitlePackets(in: file).packets[0]?.count ?? 0 } }
                for try await count in group { #expect(count == 1) }
            }
        }
    }
}

@Suite struct SubtitleTextTests {
    func piece(_ text: String, x: Double, y: Double) -> RecognisedText {
        RecognisedText(text: text, box: CGRect(x: x, y: y, width: 0.3, height: 0.2))
    }

    @Test func piecesAreReadLineByLine() {
        let text = SubtitleText.layOut([piece("bottom", x: 0.1, y: 0.1), piece("right", x: 0.6, y: 0.62),
                                        piece("left", x: 0.1, y: 0.6)])
        #expect(text == "left right\nbottom")
    }

    @Test func onlySafeRepairs() {
        #expect(SubtitleText.repair("| know, l'm late. l do", language: "eng") == "I know, I'm late. I do")
        #expect(SubtitleText.repair("all l'amour", language: "eng") == "all l'amour")
        #expect(SubtitleText.repair("l'homme", language: "fra") == "l'homme")
    }

    func cue(_ start: Double, _ end: Double?) -> PictureCue {
        let picture = InkPicture(luma: [235], alpha: [255], width: 1, height: 1)!
        return PictureCue(start: start, end: end, picture: picture, videoHeight: 576)
    }

    @Test func writesSubtitles() {
        let cues = SubtitleText.timed([cue(1, 2), cue(2, 3), cue(4, nil), cue(5, 6), cue(20, nil), cue(30, nil)],
                                      filmEnd: 31.5)
        let srt = SubtitleText.srt(cues, texts: ["Same", "Same", "No end", "", "Later", "Last"])
        #expect(srt == """
        1
        00:00:01,000 --> 00:00:03,000
        Same

        2
        00:00:04,000 --> 00:00:05,000
        No end

        3
        00:00:20,000 --> 00:00:26,000
        Later

        4
        00:00:30,000 --> 00:00:31,500
        Last

        """)
    }

    @Test func noteNamesEachLanguageOnce() {
        #expect(PictureSubtitleReader.note(read: ["English", "English", "German"], leftOut: [])
                == "Subtitles read from pictures (English, German), may have small errors")
        #expect(PictureSubtitleReader.note(read: [], leftOut: ["Greek"]) == "Subtitles left out (Greek)")
        #expect(PictureSubtitleReader.note(read: [], leftOut: []) == nil)
    }
}

/// The real text recognition of this Mac, on drawn letters like those of a DVD.
@Suite struct RecognitionTests {
    @Test func knowsTheUsualLanguages() {
        for language in ["eng", "deu", "fra", "ita", "spa"] {
            #expect(PictureSubtitleReader.recognitionLanguages(for: language)?.isEmpty == false, "\(language)")
        }
        #expect(PictureSubtitleReader.recognitionLanguages(for: "lat") == nil)
    }

    /// White letters with a black outline, 26 pixels high.
    func drawn(_ text: String) throws -> InkPicture {
        let width = 720, height = 60
        let font = CTFontCreateWithName("Helvetica" as CFString, 26, nil)
        func layer(_ attributes: [CFString: Any]) throws -> [UInt8] {
            var pixels = [UInt8](repeating: 0, count: width * height)
            let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(
                nil, text as CFString, attributes as CFDictionary)!)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try #require(CGContext(
                    data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
                context.textPosition = CGPoint(x: 20, y: 20)
                CTLineDraw(line, context)
            }
            return pixels
        }
        let white = CGColor(gray: 1, alpha: 1)
        let letters = try layer([kCTFontAttributeName: font, kCTForegroundColorAttributeName: white])
        // A negative stroke width fills the letters too; 15 is per cent of the font size.
        let outlined = try layer([kCTFontAttributeName: font, kCTForegroundColorAttributeName: white,
                                  kCTStrokeColorAttributeName: white, kCTStrokeWidthAttributeName: -15])
        return try #require(InkPicture(luma: letters, alpha: outlined, width: width, height: height))
    }

    @Test(arguments: [("eng", "Where have you been all night?"), ("deu", "Ich weiß nicht, was du gehört hast."),
                      ("fra", "Où est passé le garçon ?")])
    func readsDrawnSubtitles(language: String, text: String) throws {
        let languages = try #require(PictureSubtitleReader.recognitionLanguages(for: language))
        let found = try PictureSubtitleReader.recognise(try drawn(text), scale: 3, languages: languages)
        // Spaces before "?" may differ.
        #expect(found.filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace })
    }
}

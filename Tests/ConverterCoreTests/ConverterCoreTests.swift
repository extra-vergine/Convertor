import CoreMedia
import Testing
@testable import ConverterCore

@Suite struct GeometryTests {
    @Test func fitsInsideTheBoxKeepingTheShape() {
        #expect(Geometry.fit(CGSize(width: 1920, height: 1080), in: CGSize(width: 3840, height: 2160))
                == CGSize(width: 3840, height: 2160))
        // 2.4:1 film: full width, less height.
        #expect(Geometry.fit(CGSize(width: 1920, height: 800), in: CGSize(width: 3840, height: 2160))
                == CGSize(width: 3840, height: 1600))
    }

    @Test func sizesAreEven() {
        #expect(Geometry.even(CGSize(width: 721, height: 479)) == CGSize(width: 722, height: 480))
    }
}

@Suite struct TrimTests {
    @Test func rangeUsesInAndOut() {
        var options = ConversionOptions()
        options.trimStart = 2
        options.trimEnd = 6
        let range = options.timeRange(for: CMTime(seconds: 10, preferredTimescale: 600))
        #expect(abs(range.start.seconds - 2) < 0.001)
        #expect(abs(range.duration.seconds - 4) < 0.001)
    }

    @Test func outBeforeInMeansToTheEnd() {
        var options = ConversionOptions()
        options.trimStart = 5
        options.trimEnd = 3
        let range = options.timeRange(for: CMTime(seconds: 10, preferredTimescale: 600))
        #expect(abs(range.end.seconds - 10) < 0.001)
    }
}

@Suite struct SubtitleTrimTests {
    let srt = """
    1
    00:00:01,000 --> 00:00:03,000
    Straddles the In point

    2
    00:00:05,000 --> 00:00:08,000
    Runs past the Out point

    3
    00:00:09,000 --> 00:00:09,500
    After the Out point
    """

    @Test func cuesAreMovedAndCut() {
        let trimmed = SRT.trim(srt, start: 2, length: 4)
        #expect(trimmed.contains("00:00:00,000 --> 00:00:01,000\nStraddles the In point"))
        #expect(trimmed.contains("00:00:03,000 --> 00:00:04,000\nRuns past the Out point"))
        #expect(!trimmed.contains("After the Out point"))
    }
}

@Suite struct MetadataTests {
    @Test func emptyFieldsAreLeftOut() {
        var metadata = OutputMetadata()
        #expect(metadata.isEmpty)
        metadata.title = "Holiday"
        metadata.year = " "
        #expect(metadata.ffmpegPairs.map(\.0) == ["title"])
    }
}

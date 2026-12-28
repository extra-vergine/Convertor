@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import ConverterCore

@Suite struct TestClipTests {
    @Test func startsAtThePosition() {
        #expect(TestClip(position: 600, from: 0, to: 7200) == TestClip(start: 600, seconds: 30))
    }

    @Test func theVeryStartMeansTheMiddle() {
        #expect(TestClip(position: 0, from: 0, to: 7200) == TestClip(start: 3585, seconds: 30))
        #expect(TestClip(position: 100, from: 100, to: 200) == TestClip(start: 135, seconds: 30))
    }

    @Test func staysInsideTheKeptPart() {
        #expect(TestClip(position: 7195, from: 0, to: 7200) == TestClip(start: 7170, seconds: 30))
        #expect(TestClip(position: 20, from: 100, to: 200) == TestClip(start: 135, seconds: 30))
    }

    @Test func shortMoviesAreConvertedWhole() {
        #expect(TestClip(position: 8, from: 0, to: 12) == TestClip(start: 0, seconds: 12))
    }

    @Test func optionsConvertOnlyTheClip() {
        var options = ConversionOptions()
        options.trimStart = 100
        options.trimEnd = 200
        options.testClip = TestClip(start: 135, seconds: 30)
        let movie = CMTime(seconds: 7200, preferredTimescale: 600)
        #expect(options.timeRange(for: movie).start.seconds == 135)
        #expect(options.timeRange(for: movie).duration.seconds == 30)
        #expect(options.keptRange(for: movie).duration.seconds == 100)
    }
}

@Suite struct TestClipEstimateTests {
    private func measured(clipRate: Double, averageRate: Double) -> TestClip.Measured {
        TestClip.Measured(videoBytes: 30_000_000, otherBytes: 3_000_000, clipSeconds: 30,
                          sourceClipRate: clipRate, sourceAverageRate: averageRate)
    }

    @Test func anAverageClipScalesWithTheLength() {
        #expect(TestClip.estimatedBytes(measured(clipRate: 500, averageRate: 500), fullSeconds: 3000) == 3_300_000_000)
    }

    @Test func aBusyClipCountsForLess() {
        // Twice as busy as the rest: half the picture data, the same sound.
        #expect(TestClip.estimatedBytes(measured(clipRate: 1000, averageRate: 500), fullSeconds: 3000) == 1_800_000_000)
    }

    @Test func aBlackClipIsLimited() {
        #expect(TestClip.estimatedBytes(measured(clipRate: 1, averageRate: 500), fullSeconds: 3000) == 12_300_000_000)
    }

    @Test func aChosenBitRateDecidesTheSize() {
        let bytes = TestClip.estimatedBytes(measured(clipRate: 1000, averageRate: 500), fullSeconds: 3000,
                                            videoBitrate: 8_000_000)
        #expect(bytes == 3_300_000_000)
    }

    @Test func unknownRatesStillGiveAnEstimate() {
        #expect(TestClip.estimatedBytes(measured(clipRate: 0, averageRate: 0), fullSeconds: 30) == 33_000_000)
        #expect(TestClip.estimatedBytes(measured(clipRate: 1, averageRate: 1), fullSeconds: 0) == 0)
    }
}

@Suite struct DolbyVisionWarningTests {
    @Test func saysWhichPictureWasKept() {
        var report = ConversionReport(scalerUsed: .none, sourceSize: .zero, outputSize: .zero, frames: 0,
                                      seconds: 0, outputBytes: 0)
        #expect(report.dolbyVisionWarning == nil)
        report.lostDolbyVision = true
        #expect(report.dolbyVisionWarning == "Dolby Vision was left out, the standard picture was kept")
        report.range = .hdr10
        #expect(report.dolbyVisionWarning == "Dolby Vision was left out, the HDR10 picture was kept")
    }
}

/// Converts a test clip of a generated movie for real.
@Suite(.serialized) struct TestClipConversionTests {
    @Test func convertsOnlyTheClip() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let short = folder.appendingPathComponent("short.mov"), input = folder.appendingPathComponent("in.mov")
        let output = folder.appendingPathComponent("out.mov")
        try await HDRConversionTests.makeMovie(short, range: .sdr)
        try await Self.loop(short, times: 80, to: input)
        let movieSeconds = try await AVURLAsset(url: input).load(.duration).seconds
        #expect(abs(movieSeconds - 40) < 0.2)

        var options = ConversionOptions()
        options.cropBlackBars = false
        let report = try await Converter().convertTestClip(input: input, output: output, options: options, position: 5)

        #expect(FileManager.default.fileExists(atPath: output.path))
        #expect(abs(report.clip.start - 5) < 0.01)
        #expect(abs(report.clip.seconds - TestClip.length) < 0.01)
        let clipSeconds = try await AVURLAsset(url: output).load(.duration).seconds
        #expect(abs(clipSeconds - report.clip.seconds) <= 0.2)
        #expect(report.clipBytes > 0)
        #expect(report.estimatedBytes > 0)
    }

    /// Repeats a movie without encoding it again, to get one longer than a test clip.
    private static func loop(_ movie: URL, times: Int, to output: URL) async throws {
        let asset = AVURLAsset(url: movie)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let range = try await track.load(.timeRange)
        let composition = AVMutableComposition()
        let looped = try #require(composition.addMutableTrack(withMediaType: .video,
                                                              preferredTrackID: kCMPersistentTrackID_Invalid))
        for _ in 0..<times { try looped.insertTimeRange(range, of: track, at: composition.duration) }
        let export = try #require(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: output, as: .mov)
    }
}

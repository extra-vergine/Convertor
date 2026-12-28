import Foundation
import Testing
@testable import ConverterCore

@Suite struct OriginalsPlaceTests {
    let home = URL(fileURLWithPath: "/Users/rene", isDirectory: true)

    @Test func externalDriveKeepsTheFolders() {
        let place = Originals.place(for: URL(fileURLWithPath: "/Volumes/Movies/Films/Alien.mkv"),
                                    volume: URL(fileURLWithPath: "/Volumes/Movies", isDirectory: true), home: home)
        #expect(place.folder.path == "/Volumes/Movies/Convertor Originals")
        #expect(place.file.path == "/Volumes/Movies/Convertor Originals/Films/Alien.mkv")
    }

    @Test func macDiskUsesTheHomeFolder() {
        let root = URL(fileURLWithPath: "/", isDirectory: true)
        let inHome = Originals.place(for: URL(fileURLWithPath: "/Users/rene/Movies/Film.mov"), volume: root, home: home)
        #expect(inHome.file.path == "/Users/rene/Convertor Originals/Movies/Film.mov")
        let elsewhere = Originals.place(for: URL(fileURLWithPath: "/Users/Shared/Film.mov"), volume: root, home: home)
        #expect(elsewhere.file.path == "/Users/rene/Convertor Originals/Users/Shared/Film.mov")
    }

    @Test func holdingFolderIsRecognised() {
        #expect(Originals.isHoldingFolder(URL(fileURLWithPath: "/Volumes/Movies/Convertor Originals")))
        #expect(!Originals.isHoldingFolder(URL(fileURLWithPath: "/Volumes/Movies/Films")))
    }
}

/// Uses real files in a temporary folder.
@Suite struct OriginalsFileTests {
    let root: URL
    let expected = OutputCheck.Expected(seconds: 10, frames: 240, width: 3840, height: 2160, audioTracks: 1)

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("OriginalsTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Films"), withIntermediateDirectories: true)
    }

    func file(_ path: String, _ text: String = "movie") throws -> URL {
        let url = root.appendingPathComponent(path)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func candidate(_ original: URL, _ newFile: URL, checked: Bool = true) -> Originals.Candidate {
        Originals.Candidate(original: original, newFile: newFile, isDone: true, isTrimmed: false, isAudioOnly: false,
                            originalWhenConverted: Originals.Stamp.of(original), expected: expected,
                            newFileWhenChecked: checked ? Originals.Stamp.of(newFile) : nil,
                            checkFailure: nil, alreadyMoved: false)
    }

    @Test func checkedPairIsReady() throws {
        let c = candidate(try file("Films/A.mkv"), try file("Films/A (4K HEVC).mov"))
        #expect(Originals.verdict(for: c) == .ready)
    }

    @Test func uncheckedPairNeedsCheck() throws {
        let c = candidate(try file("Films/A.mkv"), try file("Films/A (4K HEVC).mov"), checked: false)
        #expect(Originals.verdict(for: c) == .needsCheck)
    }

    @Test func anythingDoubtfulKeepsTheOriginal() throws {
        let original = try file("Films/A.mkv")
        let newFile = try file("Films/A (4K HEVC).mov")
        func kept(_ change: (inout Originals.Candidate) -> Void) -> Bool {
            var c = candidate(original, newFile)
            change(&c)
            if case .keep = Originals.verdict(for: c) { return true }
            return false
        }
        #expect(kept { $0.isDone = false })
        #expect(kept { $0.isTrimmed = true })
        #expect(kept { $0.isAudioOnly = true })
        #expect(kept { $0.alreadyMoved = true })
        #expect(kept { $0.expected = nil })
        #expect(kept { $0.checkFailure = "only 3 of 240 frames play" })
        #expect(kept { $0.newFile = original })
        #expect(kept { $0.newFile = root.appendingPathComponent("Films/missing.mov") })
        #expect(kept { $0.original = root.appendingPathComponent("Films/missing.mkv") })
        #expect(kept { $0.originalWhenConverted = Originals.Stamp(bytes: 1, modified: .distantPast) })
    }

    @Test func emptyNewFileKeepsTheOriginal() throws {
        let c = candidate(try file("Films/A.mkv"), try file("Films/A (4K HEVC).mov", ""))
        #expect(Originals.verdict(for: c) == .keep("New file not found"))
    }

    @Test func newFileChangedAfterCheckNeedsCheckAgain() throws {
        let newFile = try file("Films/A (4K HEVC).mov")
        let c = candidate(try file("Films/A.mkv"), newFile)
        try "a longer movie".write(to: newFile, atomically: true, encoding: .utf8)
        #expect(Originals.verdict(for: c) == .needsCheck)
    }

    @Test func moveAndPutBack() throws {
        let original = try file("Films/A.mkv")
        let newFile = try file("Films/A (4K HEVC).mov")
        let record = try Originals.move(original, newFile: newFile, volume: root, home: root)
        let fileManager = FileManager.default
        #expect(!fileManager.fileExists(atPath: original.path))
        #expect(record.movedTo == root.appendingPathComponent("Convertor Originals/Films/A.mkv").path)
        #expect(fileManager.fileExists(atPath: record.movedTo))
        #expect(fileManager.fileExists(atPath: newFile.path))
        let folder = URL(fileURLWithPath: record.folder)
        #expect(fileManager.fileExists(atPath: folder.appendingPathComponent("Read Me.txt").path))
        let log = try String(contentsOf: folder.appendingPathComponent("Record.txt"), encoding: .utf8)
        #expect(log.contains(original.path))

        try Originals.putBack(record)
        #expect(fileManager.fileExists(atPath: original.path))
        #expect(!fileManager.fileExists(atPath: record.movedTo))
        #expect(try String(contentsOf: original, encoding: .utf8) == "movie")
    }

    @Test func neverMovesWithoutTheNewFile() throws {
        let original = try file("Films/A.mkv")
        #expect(throws: Originals.MoveError.self) {
            try Originals.move(original, newFile: root.appendingPathComponent("Films/missing.mov"), volume: root, home: root)
        }
        #expect(FileManager.default.fileExists(atPath: original.path))
    }

    @Test func putBackNeverReplacesAFile() throws {
        let original = try file("Films/A.mkv")
        let record = try Originals.move(original, newFile: try file("Films/A (4K HEVC).mov"), volume: root, home: root)
        _ = try file("Films/A.mkv", "something new")
        #expect(throws: Originals.MoveError.occupied("A.mkv")) { try Originals.putBack(record) }
        #expect(FileManager.default.fileExists(atPath: record.movedTo))
    }

    @Test func sameNameTwiceGetsANumber() throws {
        let newFile = try file("Films/A (4K HEVC).mov")
        let first = try Originals.move(try file("Films/A.mkv"), newFile: newFile, volume: root, home: root)
        let second = try Originals.move(try file("Films/A.mkv"), newFile: newFile, volume: root, home: root)
        #expect(first.movedTo != second.movedTo)
        #expect(second.movedTo.hasSuffix("Films/A 2.mkv"))
    }
}

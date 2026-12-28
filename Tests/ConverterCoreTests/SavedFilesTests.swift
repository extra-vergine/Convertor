import Foundation
import Testing
@testable import ConverterCore

/// Uses real files in a temporary "Save to" folder. The films themselves needn't exist.
@Suite struct SavedFilesTests {
    let root: URL
    let name = "Alien (4K HEVC)"
    var saved = SavedFiles()

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("SavedFilesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func film(_ path: String) -> URL { URL(fileURLWithPath: "/Volumes/Movies/\(path)") }
    func stamp(_ bytes: Int64) -> Originals.Stamp { .init(bytes: bytes, modified: Date(timeIntervalSince1970: 1_000_000)) }

    func write(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("movie".utf8).write(to: url)
        return url
    }

    func place(_ source: URL, _ bytes: Int64, in subfolder: String?, taken: Set<String> = []) -> SavedFiles.Place {
        saved.place(for: source, stamp: stamp(bytes), name: name, ext: "mov", root: root, subfolder: subfolder, taken: taken)
    }

    func converted(_ place: SavedFiles.Place) -> String? {
        if case .converted(let url) = place { url.path } else { nil }
    }

    @Test func droppedFolderIsRecreated() {
        let dropped = URL(fileURLWithPath: "/Volumes/SSD/Movies", isDirectory: true)
        #expect(SavedFiles.subfolder(dropped: dropped, file: dropped.appendingPathComponent("Films/Alien.mkv"), level: 2)
                == "Movies/Films")
        #expect(SavedFiles.subfolder(dropped: dropped, file: dropped.appendingPathComponent("Alien.mkv"), level: 1) == "Movies")
        let disk = URL(fileURLWithPath: "/", isDirectory: true)
        #expect(SavedFiles.subfolder(dropped: disk, file: URL(fileURLWithPath: "/Alien.mkv"), level: 1) == nil)
    }

    @Test func sameFilmIsSkippedAnotherGetsANumber() throws {
        var test = self
        let first = film("A/Alien.mkv"), second = film("B/Alien.mkv")
        #expect(test.place(first, 1, in: nil) == .free(number: 1))
        let file = try write("Alien (4K HEVC).mov")
        test.saved.record(file, from: first, stamp: stamp(1))
        #expect(test.converted(test.place(first, 1, in: nil)) == file.path)
        #expect(test.place(second, 2, in: nil) == .free(number: 2))

        let numbered = try write("Alien (4K HEVC) 2.mov")
        test.saved.record(numbered, from: second, stamp: stamp(2))
        #expect(test.converted(test.place(second, 2, in: nil)) == numbered.path)
        #expect(test.place(film("C/Alien.mkv"), 3, in: nil) == .free(number: 3))

        // The second film is still known when the first one's file is gone.
        try FileManager.default.removeItem(at: file)
        #expect(test.converted(test.place(second, 2, in: nil)) == numbered.path)
        #expect(test.place(first, 1, in: nil) == .free(number: 1))
    }

    @Test func sameNameInDifferentFoldersNeedsNoNumber() throws {
        var test = self
        test.saved.record(try write("Movies/A/Alien (4K HEVC).mov"), from: film("A/Alien.mkv"), stamp: stamp(1))
        #expect(test.place(film("B/Alien.mkv"), 2, in: "Movies/B") == .free(number: 1))
    }

    @Test func sameFilmIsKnownWhenItsDriveOrDroppedFolderDiffers() throws {
        var test = self
        let file = try write("Movies/Films/Alien (4K HEVC).mov")
        test.saved.record(file, from: film("Films/Alien.mkv"), stamp: stamp(1))
        // The drive was renamed: another path, but the same size and date.
        #expect(test.converted(test.place(URL(fileURLWithPath: "/Volumes/SSD/Films/Alien.mkv"), 1, in: "Movies/Films")) == file.path)
        // Only the inner folder was dropped this time.
        #expect(test.converted(test.place(film("Films/Alien.mkv"), 1, in: "Films")) == file.path)
    }

    @Test func resultsFromBeforeTheRecordAreNotConvertedAgain() throws {
        var test = self
        let flat = try write("Alien (4K HEVC).mov")
        let first = film("A/Alien.mkv")
        #expect(test.converted(test.place(first, 1, in: "Movies/A")) == flat.path)
        test.saved.record(flat, from: first, stamp: stamp(1))
        // Now that it belongs to the first film, another one isn't skipped because of it.
        #expect(test.place(film("B/Alien.mkv"), 2, in: "Movies/B") == .free(number: 1))
    }

    @Test func aNameTakenByAFinishedFilmStaysTaken() {
        let key = SavedFiles.key(root.appendingPathComponent("Alien (4K HEVC).mov"))
        #expect(place(film("B/Alien.mkv"), 2, in: nil, taken: [key]) == .free(number: 2))
    }

    @Test func numbers() {
        #expect(SavedFiles.numbered("Alien (HEVC)", 1) == "Alien (HEVC)")
        #expect(SavedFiles.numbered("Alien (HEVC)", 2) == "Alien (HEVC) 2")
        #expect(SavedFiles.withoutNumber("Alien (HEVC) 2") == "Alien (HEVC)")
        #expect(SavedFiles.withoutNumber("Alien 2") == "Alien 2")
        #expect(SavedFiles.withoutNumber("Alien (HEVC)") == "Alien (HEVC)")
    }

    @Test func onlyNewEmptyFoldersAreRemoved() throws {
        _ = try write("Movies/Films/Other.mov")
        let created = try SavedFiles.createFolders(root: root, subfolder: "Movies/Series/One")
        #expect(created.map(\.lastPathComponent) == ["Series", "One"])
        let kept = try write("Movies/Series/Film.mov")
        SavedFiles.removeIfEmpty(created)
        #expect(!FileManager.default.fileExists(atPath: created[1].path))
        #expect(FileManager.default.fileExists(atPath: kept.path))
        #expect(throws: (any Error).self) {
            try SavedFiles.createFolders(root: root.appendingPathComponent("Missing"), subfolder: "Movies")
        }
    }

    @Test func recordSurvivesSaving() throws {
        var test = self
        let file = try write("Alien (4K HEVC).mov")
        test.saved.record(file, from: film("Alien.mkv"), stamp: stamp(1))
        test.saved = try JSONDecoder().decode(SavedFiles.self, from: JSONEncoder().encode(test.saved))
        #expect(test.saved.isRecorded(file))
        #expect(test.place(film("B/Alien.mkv"), 2, in: nil) == .free(number: 2))
    }
}

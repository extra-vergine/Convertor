import Foundation

/// Moving originals aside once their new files have passed every check, and putting them back.
///
/// Nothing here ever deletes a movie. An original is only renamed into a "Convertor Originals" folder at the
/// top of the same drive (instant, no copying), keeping its folders, e.g.
/// `/Volumes/Movies/Films/A.mkv` → `/Volumes/Movies/Convertor Originals/Films/A.mkv`.
/// René deletes that folder in Finder once the new files are good.
public enum Originals {
    public static let folderName = "Convertor Originals"
    static let readMeName = "Read Me.txt"
    static let recordName = "Record.txt"

    // MARK: Telling whether a file changed

    /// Size and modification date of a file at one moment.
    public struct Stamp: Codable, Equatable, Sendable {
        public var bytes: Int64
        public var modified: Date

        public init(bytes: Int64, modified: Date) {
            self.bytes = bytes
            self.modified = modified
        }

        /// Read fresh from disk (no cached values), or nil if the file isn't there.
        public static func of(_ url: URL) -> Stamp? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  (attributes[.type] as? FileAttributeType) == .typeRegular,
                  let size = (attributes[.size] as? NSNumber)?.int64Value,
                  let date = attributes[.modificationDate] as? Date else { return nil }
            return Stamp(bytes: size, modified: date)
        }

        /// Same size, and the same date to within 2 seconds (exFAT drives store dates in 2-second steps).
        public func matches(_ other: Stamp?) -> Bool {
            guard let other else { return false }
            return bytes == other.bytes && abs(modified.timeIntervalSince(other.modified)) <= 2
        }
    }

    // MARK: Which originals may be moved

    /// Everything known about one converted file.
    public struct Candidate: Sendable {
        public var original: URL
        public var newFile: URL
        public var isDone: Bool
        public var isTrimmed: Bool
        public var isAudioOnly: Bool
        /// The original when it was converted (nil: converted before this was recorded).
        public var originalWhenConverted: Stamp?
        /// What the new file should contain (nil: converted before this was recorded).
        public var expected: OutputCheck.Expected?
        /// The new file when it passed the full check; nil if it hasn't yet.
        public var newFileWhenChecked: Stamp?
        /// Why the full check failed, if it did.
        public var checkFailure: String?
        public var alreadyMoved: Bool

        public init(original: URL, newFile: URL, isDone: Bool, isTrimmed: Bool, isAudioOnly: Bool,
                    originalWhenConverted: Stamp?, expected: OutputCheck.Expected?, newFileWhenChecked: Stamp?,
                    checkFailure: String?, alreadyMoved: Bool) {
            self.original = original
            self.newFile = newFile
            self.isDone = isDone
            self.isTrimmed = isTrimmed
            self.isAudioOnly = isAudioOnly
            self.originalWhenConverted = originalWhenConverted
            self.expected = expected
            self.newFileWhenChecked = newFileWhenChecked
            self.checkFailure = checkFailure
            self.alreadyMoved = alreadyMoved
        }
    }

    public enum Verdict: Equatable, Sendable {
        /// May be moved.
        case ready
        /// Everything else is fine; the new file only needs the full check.
        case needsCheck
        /// Must stay, for this reason.
        case keep(String)
    }

    /// The rules, strictest first. Reads the disk (both files' current size and date).
    public static func verdict(for c: Candidate) -> Verdict {
        if c.alreadyMoved { return .keep("Already moved to \(folderName)") }
        guard c.isDone else { return .keep("Not converted") }
        if c.isAudioOnly { return .keep("Audio only: the new file has no picture") }
        if c.isTrimmed { return .keep("Trimmed: the new file isn't the whole film") }
        if c.original.standardizedFileURL.path == c.newFile.standardizedFileURL.path {
            return .keep("The new file has the same name as the original")
        }
        guard let original = Stamp.of(c.original) else { return .keep("Original not found (is the drive connected?)") }
        if let then = c.originalWhenConverted, !then.matches(original) {
            return .keep("The original changed after it was converted")
        }
        guard let newFile = Stamp.of(c.newFile), newFile.bytes > 0 else { return .keep("New file not found") }
        guard c.expected != nil else { return .keep("Converted by an older Convertor, so it can't be checked") }
        if let failure = c.checkFailure { return .keep("Failed its check: \(failure)") }
        guard let checked = c.newFileWhenChecked else { return .needsCheck }
        if !checked.matches(newFile) { return .needsCheck } // changed since: check again
        return .ready
    }

    // MARK: Where an original goes

    public struct Place: Equatable, Sendable {
        /// The "Convertor Originals" folder.
        public var folder: URL
        /// Where the original itself goes inside it.
        public var file: URL
    }

    /// At the top of the original's drive, keeping its folders. On the Mac's own disk, where the top can't
    /// be written to, it is the home folder instead.
    public static func place(for original: URL, volume: URL, home: URL) -> Place {
        let path = original.standardizedFileURL.path
        let volumePath = volume.standardizedFileURL.path
        let folder: URL
        var relative: String
        if volumePath == "/" || volumePath.hasPrefix("/System/Volumes/") {
            folder = home.appendingPathComponent(folderName, isDirectory: true)
            let homePath = home.standardizedFileURL.path
            relative = path.hasPrefix(homePath + "/") ? String(path.dropFirst(homePath.count + 1)) : String(path.dropFirst())
        } else {
            folder = volume.appendingPathComponent(folderName, isDirectory: true)
            relative = path.hasPrefix(volumePath + "/") ? String(path.dropFirst(volumePath.count + 1)) : original.lastPathComponent
        }
        if relative.isEmpty { relative = original.lastPathComponent }
        return Place(folder: folder, file: folder.appendingPathComponent(relative))
    }

    /// The drive a file is on, e.g. /Volumes/Movies, or / for the Mac's own disk.
    public static func volume(of url: URL) -> URL? {
        try? url.resourceValues(forKeys: [.volumeURLKey]).volume
    }

    /// True if both are on the same drive. False when that can't be told.
    static func sameDrive(_ a: URL, _ b: URL) -> Bool {
        guard let first = try? a.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
              let second = try? b.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier else { return false }
        return first.isEqual(second)
    }

    /// True for the "Convertor Originals" folder, which is never scanned for movies.
    public static func isHoldingFolder(_ url: URL) -> Bool {
        url.lastPathComponent == folderName
    }

    // MARK: Record

    /// One original that was moved.
    public struct Record: Codable, Identifiable, Equatable, Sendable {
        public var id: UUID
        /// Where it was, and goes back to.
        public var original: String
        /// Where it is now, inside "Convertor Originals".
        public var movedTo: String
        /// The "Convertor Originals" folder it is in.
        public var folder: String
        /// The checked new file that replaces it.
        public var newFile: String
        public var bytes: Int64
        public var moved: Date
        /// When it was put back; nil while it is in "Convertor Originals".
        public var putBack: Date?

        public init(id: UUID = UUID(), original: String, movedTo: String, folder: String, newFile: String,
                    bytes: Int64, moved: Date, putBack: Date? = nil) {
            self.id = id
            self.original = original
            self.movedTo = movedTo
            self.folder = folder
            self.newFile = newFile
            self.bytes = bytes
            self.moved = moved
            self.putBack = putBack
        }
    }

    public enum MoveError: LocalizedError, Equatable {
        case missing(String)
        case newFileMissing(String)
        case occupied(String)
        case notInFolder(String)
        case otherDrive(String)

        public var errorDescription: String? {
            switch self {
            case .missing(let name): "\(name) can't be found (is the drive connected?)."
            case .newFileMissing(let name): "\(name) was not moved: its new file can't be found."
            case .occupied(let name): "\(name) can't be put back: a file with that name is already there."
            case .notInFolder(let name): "\(name) isn't in \(folderName) any more (was the folder deleted?)."
            case .otherDrive(let name): "\(name) was not moved: \(folderName) would be on another drive."
            }
        }
    }

    // MARK: Moving and putting back

    /// Renames `original` into "Convertor Originals" on its drive and notes it in the folder's Record.txt.
    /// Refuses if the new file is missing. The caller checks `verdict` first and keeps the returned record.
    public static func move(_ original: URL, newFile: URL, volume: URL? = nil,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            now: Date = Date()) throws -> Record {
        let fileManager = FileManager.default
        guard let stamp = Stamp.of(original) else { throw MoveError.missing(original.lastPathComponent) }
        guard let newStamp = Stamp.of(newFile), newStamp.bytes > 0 else {
            throw MoveError.newFileMissing(original.lastPathComponent)
        }
        guard let drive = volume ?? Self.volume(of: original) else { throw MoveError.missing(original.lastPathComponent) }
        let target = Self.place(for: original, volume: drive, home: home)
        try fileManager.createDirectory(at: target.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Never a copy between drives: that would be slow and briefly leave two half-states.
        if volume == nil, !sameDrive(original, target.folder) {
            throw MoveError.otherDrive(original.lastPathComponent)
        }
        writeReadMe(in: target.folder)
        let destination = freeName(for: target.file)
        // Same drive, so this is a rename: instant, and the file is never copied.
        try fileManager.moveItem(at: original, to: destination)
        let record = Record(original: original.path, movedTo: destination.path, folder: target.folder.path,
                            newFile: newFile.path, bytes: stamp.bytes, moved: now)
        note("Moved     \(original.path)\n          to \(destination.path)\n          new file: \(newFile.path)",
             in: target.folder, at: now)
        return record
    }

    /// Moves an original back to where it was. Never replaces a file that is there now.
    public static func putBack(_ record: Record, now: Date = Date()) throws {
        let fileManager = FileManager.default
        let original = URL(fileURLWithPath: record.original)
        let movedTo = URL(fileURLWithPath: record.movedTo)
        guard fileManager.fileExists(atPath: movedTo.path) else { throw MoveError.notInFolder(original.lastPathComponent) }
        guard !fileManager.fileExists(atPath: original.path) else { throw MoveError.occupied(original.lastPathComponent) }
        try fileManager.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.moveItem(at: movedTo, to: original)
        note("Put back  \(original.path)", in: URL(fileURLWithPath: record.folder, isDirectory: true), at: now)
    }

    /// "Film.mkv", or "Film 2.mkv" if that is taken (the same name from an earlier batch).
    static func freeName(for url: URL) -> URL {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return url }
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var number = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            number += 1
        }
    }

    private static func writeReadMe(in folder: URL) {
        let url = folder.appendingPathComponent(readMeName)
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        let text = """
        Convertor Originals

        Convertor moved these originals here after their new HEVC files were converted and
        played through without errors. Nothing has been deleted.

        Record.txt lists every original, where it came from and its new file.

        To get originals back: Convertor > Review Originals > Moved > Put Back.
        Once you are happy with the new files, delete this folder in Finder and empty the Trash
        to free the space.

        """
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Appends a dated entry to Record.txt, a plain-text log anyone can read.
    private static func note(_ text: String, in folder: URL, at date: Date) {
        let url = folder.appendingPathComponent(recordName)
        let stamp = date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
            .dateSeparator(.dash).timeSeparator(.colon).dateTimeSeparator(.space))
        guard let data = "\(stamp)  \(text)\n".data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

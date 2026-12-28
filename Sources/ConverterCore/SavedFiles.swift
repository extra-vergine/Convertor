import Foundation

/// Which film each file in a "Save to" folder was made from, and where the next one goes.
///
/// Films from different folders can have the same name. This record tells "this film was already converted"
/// (skip it) from "another film has that name" (give this one a number: "Alien (4K HEVC) 2.mov").
public struct SavedFiles: Codable, Sendable {
    struct Entry: Codable, Sendable {
        var file: String
        var source: String
        var stamp: Originals.Stamp?
    }

    public enum Place: Equatable, Sendable {
        /// Nothing is there yet. 1 means no number in the name.
        case free(number: Int)
        /// This film was converted before, to this file.
        case converted(URL)
    }

    /// By `key(file)`.
    private var entries: [String: Entry] = [:]

    public init() {}

    /// Drives on the Mac usually ignore case, and may store accents differently.
    public static func key(_ url: URL) -> String { key(url.path) }
    private static func key(_ text: String) -> String { text.precomposedStringWithCanonicalMapping.lowercased() }

    // MARK: Recording

    public mutating func record(_ file: URL, from source: URL, stamp: Originals.Stamp?) {
        entries[Self.key(file)] = Entry(file: file.path, source: source.path, stamp: stamp)
    }

    public func isRecorded(_ file: URL) -> Bool { entries[Self.key(file)] != nil }

    // MARK: Finding a place

    /// Where the film `source` goes as `name`.`ext`, in `subfolder` of the Save to folder `root`.
    /// `taken` holds the keys of files that belong to other films in the queue, even if they are gone now.
    public func place(for source: URL, stamp: Originals.Stamp?, name: String, ext: String, root: URL,
                      subfolder: String?, taken: Set<String> = [],
                      exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> Place {
        func isThisFilm(_ entry: Entry) -> Bool {
            entry.source == source.path || (stamp?.matches(entry.stamp) ?? false)
        }

        // Converted before, perhaps into another subfolder (the film was dropped with a different folder).
        let inRoot = Self.key(root) + "/"
        for (key, entry) in entries where entry.source == source.path && key.hasPrefix(inRoot) {
            let file = URL(fileURLWithPath: entry.file)
            if Self.isNamed(file, name: name, ext: ext) && exists(file) { return .converted(file) }
        }

        let folder = Self.folder(root: root, subfolder: subfolder)
        var number = 1
        while true {
            let file = folder.appendingPathComponent(Self.numbered(name, number)).appendingPathExtension(ext)
            let key = Self.key(file)
            if !exists(file) {
                if !taken.contains(key) { break }
            } else if let entry = entries[key] {
                if isThisFilm(entry) { return .converted(file) }
            } else if !taken.contains(key) {
                // From before this record existed: assume it is this film, rather than convert it again.
                return .converted(file)
            }
            number += 1
        }

        // Before folders were kept, every result went straight into the Save to folder.
        if subfolder != nil {
            let flat = root.appendingPathComponent(name).appendingPathExtension(ext)
            let key = Self.key(flat)
            if !taken.contains(key), exists(flat), entries[key].map(isThisFilm) ?? true { return .converted(flat) }
        }
        return .free(number: number)
    }

    // MARK: Names and folders

    public static func folder(root: URL, subfolder: String?) -> URL {
        subfolder.map { root.appendingPathComponent($0, isDirectory: true) } ?? root
    }

    /// "Alien (4K HEVC)", "Alien (4K HEVC) 2", … The number goes last, so the film can't be mistaken for a sequel.
    public static func numbered(_ name: String, _ number: Int) -> String {
        number > 1 ? "\(name) \(number)" : name
    }

    /// "Alien (4K HEVC) 2" → "Alien (4K HEVC)". Only a number after a bracket counts: "Alien 2" stays.
    public static func withoutNumber(_ name: String) -> String {
        guard let space = name.lastIndex(of: " "), name[..<space].hasSuffix(")"),
              let number = Int(name[name.index(after: space)...]), number > 1 else { return name }
        return String(name[..<space])
    }

    private static func isNamed(_ file: URL, name: String, ext: String) -> Bool {
        guard key(file.pathExtension) == key(ext) else { return false }
        let found = key(file.deletingPathExtension().lastPathComponent), wanted = key(name)
        if found == wanted { return true }
        guard found.hasPrefix(wanted + " "), let number = Int(found.dropFirst(wanted.count + 1)) else { return false }
        return number > 1
    }

    /// The folders to recreate in Save to: dropping "Movies" gives "Movies/Films" for Movies/Films/Alien.mkv.
    /// `level` is how deep the file is inside the dropped folder (1 = directly in it).
    public static func subfolder(dropped: URL, file: URL, level: Int) -> String? {
        var folders = Array(file.pathComponents.suffix(max(level, 1)).dropLast())
        if dropped.lastPathComponent != "/" { folders.insert(dropped.lastPathComponent, at: 0) }
        return folders.isEmpty ? nil : folders.joined(separator: "/")
    }

    /// Creates the subfolder (never the Save to folder itself) and returns the folders that are new, outermost first.
    public static func createFolders(root: URL, subfolder: String?) throws -> [URL] {
        guard let subfolder else { return [] }
        var folder = root
        var created: [URL] = []
        for part in subfolder.split(separator: "/") {
            folder.appendPathComponent(String(part), isDirectory: true)
            if FileManager.default.fileExists(atPath: folder.path) { continue }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            } catch {
                removeIfEmpty(created)
                throw error
            }
            created.append(folder)
        }
        return created
    }

    /// Takes folders from `createFolders` away again when nothing was saved in them. rmdir refuses a folder
    /// that isn't empty, so this can't remove a file.
    public static func removeIfEmpty(_ folders: [URL]) {
        for folder in folders.reversed() { rmdir(folder.path) }
    }
}

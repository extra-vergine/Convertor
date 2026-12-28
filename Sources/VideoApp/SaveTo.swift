import ConverterCore
import Foundation

/// The record of which film each file in a Save to folder came from, kept in Application Support.
/// If it is lost, files that exist count as already converted, as before there was a record.
@MainActor
final class SavedFilesLedger {
    private(set) var files = SavedFiles()

    init() {
        guard let data = try? Data(contentsOf: Self.url) else { return }
        do {
            files = try JSONDecoder().decode(SavedFiles.self, from: data)
        } catch {
            Log.write("Could not read the record of saved files: \(error.localizedDescription)")
        }
    }

    func record(_ file: URL, from source: URL, stamp: Originals.Stamp?) {
        files.record(file, from: source, stamp: stamp)
        do {
            try JSONEncoder().encode(files).write(to: Self.url, options: .atomic)
        } catch {
            Log.write("Could not save the record of saved files: \(error.localizedDescription)")
        }
    }

    private static var url: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Convertor", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("saved-files.json")
    }
}

extension ConversionQueue {
    /// Where a file's result goes, looking at what is on the drive now.
    func place(for job: Job) -> SavedFiles.Place {
        guard let root = job.saveTo else {
            // Next to the original: a file with the result's name means it was converted before.
            return FileManager.default.fileExists(atPath: job.output.path) ? .converted(job.output) : .free(number: 1)
        }
        // A finished film keeps its name while it is in the queue, so Review Originals never compares it
        // with another film's file.
        let taken = Set(jobs.filter { $0.state == .done && $0.input != job.input }.map { SavedFiles.key($0.output) })
        return savedFiles.files.place(for: job.input, stamp: Originals.Stamp.of(job.input), name: job.outputName,
                                      ext: job.choice.outputExtension, root: root, subfolder: job.subfolder, taken: taken)
    }

    /// Why nothing can be saved for this file right now, or nil if its Save to folder is there.
    func missingSaveTo(for job: Job) -> String? {
        guard let root = job.saveTo else { return nil }
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue { return nil }
        let components = root.pathComponents
        if components.count > 2, components[1] == "Volumes",
           !FileManager.default.fileExists(atPath: "/Volumes/\(components[2])") {
            return "Waiting for \(components[2]) to be connected"
        }
        return "The Save to folder “\(root.lastPathComponent)” can't be found"
    }
}

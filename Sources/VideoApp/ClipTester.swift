import ConverterCore
import Foundation
import Observation

/// Converts a 30-second test clip for the Preview window. The clip is temporary: it is deleted when
/// another test starts and when the window closes.
@MainActor @Observable
final class ClipTester {
    enum State: Equatable {
        case idle, running
        case done
        case failed(String)
    }

    struct Result {
        var url: URL
        var report: TestClipReport
        /// The preset it was made with.
        var title: String
        /// Length of the part of the movie the estimate is for, in seconds.
        var keptSeconds: Double

        /// The estimate, adjusted if the trim has changed since.
        func estimatedBytes(keeping seconds: Double) -> Int64 {
            keptSeconds > 0 ? Int64(Double(report.estimatedBytes) * seconds / keptSeconds) : report.estimatedBytes
        }
    }

    private(set) var state: State = .idle
    private(set) var progress: Double = 0
    private(set) var result: Result?
    private var task: Task<Void, Never>?

    static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Convertor/Preview", isDirectory: true)
    }

    /// `unpacked`: the copy of an MKV the preview plays, so it isn't unpacked again.
    func start(movie: URL, unpacked: URL?, choice: PresetChoice, options: ConversionOptions,
               position: Double, keptSeconds: Double,
               finished: @escaping @MainActor () -> Void) {
        clear()
        state = .running
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let url = Self.folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(choice.outputExtension)
        Log.write("Test clip: \(movie.path) → \(choice.custom?.summary ?? choice.title)")
        task = Task {
            do {
                let report = try await Converter().convertTestClip(
                    input: movie, unpacked: unpacked, output: url, options: options, position: position,
                    log: { Log.write("  " + $0) },
                    progress: { p in Task { @MainActor in self.progress = p.fraction } })
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: url)
                    return
                }
                result = Result(url: url, report: report, title: choice.title, keptSeconds: keptSeconds)
                state = .done
                Log.write("Test clip done: \(Self.size(report.clipBytes)), whole movie about \(Self.size(report.estimatedBytes))")
                finished()
            } catch {
                try? FileManager.default.removeItem(at: url)
                // Cancelled: `clear` has already reset the state, perhaps for a new test.
                guard !Task.isCancelled else { return }
                state = .failed(error.localizedDescription)
                Log.write("Test clip failed: \(error.localizedDescription)")
            }
        }
    }

    /// Stops a running test and deletes the last clip.
    func clear() {
        task?.cancel()
        task = nil
        if let result { try? FileManager.default.removeItem(at: result.url) }
        result = nil
        progress = 0
        state = .idle
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}

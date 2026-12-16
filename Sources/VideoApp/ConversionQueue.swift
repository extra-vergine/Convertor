import ConverterCore
import Foundation
import Observation

enum Preset: String, CaseIterable, Identifiable {
    case uhd = "4k"
    case sameSize = "same"

    var id: Self { self }

    var title: String {
        switch self {
        case .uhd: "HEVC, 4K"
        case .sameSize: "HEVC, same size"
        }
    }

    var detail: String {
        switch self {
        case .uhd: "Upscales to fit 3840×2160 and converts to HEVC."
        case .sameSize: "Converts to HEVC and keeps the original size. Usually a much smaller file."
        }
    }

    var fileSuffix: String {
        switch self {
        case .uhd: "4K HEVC"
        case .sameSize: "HEVC"
        }
    }

    func options(settings: EngineSettings) -> ConversionOptions {
        var options = ConversionOptions()
        options.encoder = settings.encoder
        switch self {
        case .uhd:
            options.targetBox = CGSize(width: 3840, height: 2160)
            options.scaler = settings.scaler
        case .sameSize:
            options.targetBox = nil
            options.scaler = .none
        }
        return options
    }
}

@MainActor @Observable
final class Job: Identifiable {
    enum State: Equatable {
        case waiting, running, done, cancelled
        case failed(String)
    }

    let id = UUID()
    let input: URL
    let output: URL
    let preset: Preset
    let settings: EngineSettings
    var state: State = .waiting
    var progress: Double = 0
    var live: ConversionProgress?
    var summary = ""
    var task: Task<Void, Never>?

    init(input: URL, preset: Preset, settings: EngineSettings) {
        self.input = input
        self.preset = preset
        self.settings = settings
        output = Job.freeOutputURL(for: input, suffix: preset.fileSuffix)
    }

    func cancel() {
        if state == .waiting { state = .cancelled }
        task?.cancel()
    }

    /// "Holiday.mp4" → "Holiday (4K HEVC).mov", or "Holiday (4K HEVC) 2.mov" if that exists.
    private static func freeOutputURL(for input: URL, suffix: String) -> URL {
        let folder = input.deletingLastPathComponent()
        let base = "\(input.deletingPathExtension().lastPathComponent) (\(suffix))"
        var candidate = folder.appendingPathComponent(base).appendingPathExtension("mov")
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) \(number)").appendingPathExtension("mov")
            number += 1
        }
        return candidate
    }
}

/// Runs dropped files one after another (the Media Engine is the bottleneck, so parallel jobs wouldn't help).
@MainActor @Observable
final class ConversionQueue {
    var jobs: [Job] = []
    var preset: Preset = Preset(rawValue: UserDefaults.standard.string(forKey: "preset") ?? "") ?? .uhd {
        didSet { UserDefaults.standard.set(preset.rawValue, forKey: "preset") }
    }
    private(set) var isRunning = false

    var runningJob: Job? { jobs.first { $0.state == .running } }

    func add(_ urls: [URL]) {
        for url in urls where !url.hasDirectoryPath {
            jobs.append(Job(input: url, preset: preset, settings: .current))
        }
        runNext()
    }

    func clearFinished() {
        jobs.removeAll { $0.state != .waiting && $0.state != .running }
    }

    private func runNext() {
        guard !isRunning, let job = jobs.first(where: { $0.state == .waiting }) else { return }
        isRunning = true
        job.state = .running
        job.task = Task {
            do {
                let report = try await Converter().convert(
                    input: job.input, output: job.output, options: job.preset.options(settings: job.settings),
                    progress: { p in Task { @MainActor in job.progress = p.fraction; job.live = p } })
                job.progress = 1
                job.state = .done
                job.summary = String(format: "%d×%d · %.0f MB · %.0f s (%.0f fps) · %@",
                                     Int(report.outputSize.width), Int(report.outputSize.height),
                                     Double(report.outputBytes) / 1_000_000, report.seconds,
                                     report.framesPerSecond, job.settings.shortDescription(upscaled: job.preset == .uhd))
            } catch is CancellationError {
                job.state = .cancelled
            } catch {
                job.state = .failed(error.localizedDescription)
            }
            isRunning = false
            runNext()
        }
    }
}

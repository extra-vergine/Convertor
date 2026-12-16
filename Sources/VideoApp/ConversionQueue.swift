import AppKit
import ConverterCore
import Foundation
import Observation

enum Preset: String, CaseIterable, Identifiable, Codable {
    case uhd = "4k"
    case sameSize = "same"
    case audio
    case custom

    var id: Self { self }

    var title: String {
        switch self {
        case .uhd: "HEVC, 4K"
        case .sameSize: "HEVC, same size"
        case .audio: "Audio only"
        case .custom: "Custom"
        }
    }

    var detail: String {
        switch self {
        case .uhd: "Upscales to fit 3840×2160 and converts to HEVC."
        case .sameSize: "Converts to HEVC and keeps the original size. Usually a much smaller file."
        case .audio: "Saves just the sound as .m4a (AAC). AAC soundtracks are copied without re-encoding."
        case .custom: CustomSettings.current.summary
        }
    }

    var fileSuffix: String {
        switch self {
        case .uhd: "4K HEVC"
        case .sameSize: "HEVC"
        case .audio: "Audio"
        case .custom: "Custom HEVC"
        }
    }

    func options(settings: EngineSettings, custom: CustomSettings?) -> ConversionOptions {
        var options = ConversionOptions()
        options.encoder = settings.encoder
        switch self {
        case .audio:
            options.audioOnly = true
            options.audio = .keep
        case .custom:
            let custom = custom ?? CustomSettings()
            options.targetBox = custom.size.box
            options.scaler = custom.size == .original ? .none : settings.scaler
            options.quality = custom.quality
            options.rateControl = custom.rateControl
            options.videoBitrate = max(custom.videoBitrate, 100) * 1000
            options.audio = custom.audio
            options.includeSubtitles = custom.subtitles
            options.cropBlackBars = custom.removesBlackBars
            options.deinterlace = custom.deinterlace
            options.denoise = custom.denoise > 0 ? custom.denoise : nil
            options.audioBitrate = custom.audioBitrate * 1000
        case .uhd:
            options.targetBox = CGSize(width: 3840, height: 2160)
            options.scaler = settings.scaler
        case .sameSize:
            options.targetBox = nil
            options.scaler = .none
            options.skipIfAlreadyHEVC = true
        }
        return options
    }

    /// True if `url` looks like a file this app wrote, e.g. "Film (4K HEVC).mov" or "Film (1080p HEVC).mp4".
    static func isOutput(_ url: URL) -> Bool {
        let name = url.deletingPathExtension().lastPathComponent
        return name.hasSuffix(" HEVC)") || name.hasSuffix("(Audio)")
    }
}

@MainActor @Observable
final class Job: Identifiable {
    enum State: Equatable {
        case waiting, running, done, cancelled
        case skipped(String)
        case failed(String)
    }

    let id: UUID
    let input: URL
    let preset: Preset
    let settings: EngineSettings
    /// The Custom settings at the time the file was added (nil for the fixed presets).
    let custom: CustomSettings?
    var state: State = .waiting
    var progress: Double = 0
    var live: ConversionProgress?
    var summary = ""
    var task: Task<Void, Never>?

    /// Always the same name, so a re-run finds an earlier result and skips the file.
    var output: URL {
        let folder = custom?.outputFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? input.deletingLastPathComponent()
        let suffix = custom?.fileSuffix ?? preset.fileSuffix
        return folder
            .appendingPathComponent("\(input.deletingPathExtension().lastPathComponent) (\(suffix))")
            .appendingPathExtension(preset == .audio ? "m4a" : custom?.container.rawValue ?? "mov")
    }

    var options: ConversionOptions { preset.options(settings: settings, custom: custom) }

    var isFinished: Bool { state != .waiting && state != .running }

    init(id: UUID = UUID(), input: URL, preset: Preset, settings: EngineSettings, custom: CustomSettings? = nil) {
        self.id = id
        self.input = input
        self.preset = preset
        self.settings = settings
        self.custom = preset == .custom ? (custom ?? CustomSettings.current) : nil
    }

    func cancel() {
        if state == .waiting { state = .cancelled }
        task?.cancel()
    }
}

/// Runs files one after another (the Media Engine is the bottleneck, so parallel jobs wouldn't help).
/// The queue is saved to disk after every change, so it survives quitting, crashes and restarts.
@MainActor @Observable
final class ConversionQueue {
    static let movieExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mkv", "avi", "mts", "m2ts", "ts", "mpg", "mpeg", "wmv", "webm", "3gp", "flv", "vob",
    ]

    var jobs: [Job] = []
    var preset: Preset = Preset(rawValue: UserDefaults.standard.string(forKey: "preset") ?? "") ?? .uhd {
        didSet { UserDefaults.standard.set(preset.rawValue, forKey: "preset") }
    }
    /// Why the queue is on hold, e.g. a disconnected drive. nil while it runs normally.
    private(set) var pauseReason: String?
    private(set) var isScanning = false
    private var isRunning = false
    private var activity: NSObjectProtocol?

    var runningJob: Job? { jobs.first { $0.state == .running } }
    var waitingCount: Int { jobs.lazy.filter { $0.state == .waiting }.count }
    var doneCount: Int { jobs.lazy.filter { $0.state == .done }.count }
    var failedCount: Int { jobs.lazy.filter { if case .failed = $0.state { true } else { false } }.count }
    var skippedCount: Int { jobs.lazy.filter { if case .skipped = $0.state { true } else { false } }.count }

    init() {
        load()
        // A reconnected drive resumes a queue that was waiting for it.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let reason = self.pauseReason, reason != Self.userPause else { return }
                Log.write("A drive was connected; resuming.")
                self.resume()
            }
        }
        runNext()
    }

    static let userPause = "Paused"

    // MARK: Adding

    /// Adds files, and every movie inside dropped folders (scanned in the background).
    func add(_ urls: [URL]) {
        let preset = preset
        let settings = EngineSettings.current
        let custom = preset == .custom ? CustomSettings.current : nil
        isScanning = true
        Task.detached(priority: .userInitiated) {
            let files = urls.flatMap { Self.movies(in: $0) }
            await MainActor.run {
                let known = Set(self.jobs.filter { $0.state != .cancelled }.map(\.output.path))
                let new = files.map { Job(input: $0, preset: preset, settings: settings, custom: custom) }
                    .filter { !known.contains($0.output.path) }
                self.jobs.append(contentsOf: new)
                self.isScanning = false
                if !new.isEmpty { Log.write("Added \(new.count) file(s) as \(preset.title).") }
                self.save()
                self.runNext()
            }
        }
    }

    nonisolated private static func movies(in url: URL) -> [URL] {
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        guard isDirectory else { return isMovie(url) ? [url] : [] }
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var found: [URL] = []
        for case let file as URL in enumerator where isMovie(file) { found.append(file) }
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    nonisolated private static func isMovie(_ url: URL) -> Bool {
        movieExtensions.contains(url.pathExtension.lowercased()) && !Preset.isOutput(url)
            && !url.lastPathComponent.hasPrefix(".")
    }

    // MARK: Controls

    func pause(_ reason: String = ConversionQueue.userPause) {
        pauseReason = reason
        save()
    }

    func resume() {
        pauseReason = nil
        save()
        runNext()
    }

    func retryFailed() {
        for job in jobs {
            if case .failed = job.state { job.state = .waiting; job.progress = 0 }
        }
        save()
        runNext()
    }

    func clearFinished() {
        jobs.removeAll { $0.isFinished }
        save()
    }

    // MARK: Running

    private func runNext() {
        guard !isRunning, pauseReason == nil, let job = jobs.first(where: { $0.state == .waiting }) else {
            if !isRunning { endActivity() }
            return
        }
        isRunning = true
        beginActivity()
        job.state = .running
        job.progress = 0
        save()
        Log.write("Start: \(job.input.path) → \(job.custom?.summary ?? job.preset.title), \(job.settings.shortDescription(upscaled: job.preset != .sameSize))")

        job.task = Task {
            if FileManager.default.fileExists(atPath: job.output.path) {
                job.state = .skipped("Already converted")
                Log.write("Skipped (already converted): \(job.input.path)")
            } else {
                await convert(job)
            }
            isRunning = false
            save()
            runNext()
        }
    }

    private func convert(_ job: Job) async {
        do {
            let report = try await Converter().convert(
                input: job.input, output: job.output, options: job.options,
                progress: { p in Task { @MainActor in job.progress = p.fraction; job.live = p } })
            job.progress = 1
            job.state = .done
            let size = ByteCountFormatter.string(fromByteCount: report.outputBytes, countStyle: .file)
            let time = Duration.seconds(report.seconds).formatted(.time(pattern: .hourMinuteSecond))
            job.summary = job.preset == .audio
                ? "Audio · \(size) · \(time)"
                : String(format: "%d×%d · %@ · %@ (%.0f fps)", Int(report.outputSize.width),
                         Int(report.outputSize.height), size, time, report.framesPerSecond)
            Log.write("Done: \(job.output.path) — \(job.summary)")
        } catch is CancellationError {
            job.state = .cancelled
            Log.write("Cancelled: \(job.input.path)")
        } catch ConverterError.skipped(let why) {
            job.state = .skipped(why.prefix(1).uppercased() + why.dropFirst())
            Log.write("Skipped (\(why)): \(job.input.path)")
        } catch let error as ConverterError {
            handle(error, for: job)
        } catch {
            handle(error, for: job)
        }
    }

    private func handle(_ error: Error, for job: Job) {
        if case ConverterError.insufficientSpace = error {
            // Not this file's fault: put it back and hold the queue.
            job.state = .waiting
            pause(error.localizedDescription)
            Log.write("Paused: \(error.localizedDescription)")
        } else if !FileManager.default.fileExists(atPath: job.input.path) {
            // The drive went away mid-run: keep the file queued and wait for the drive.
            job.state = .waiting
            let components = job.input.pathComponents
            let volume = components.count > 2 && components[1] == "Volumes" ? components[2] : "the drive"
            pause("Waiting for \(volume) to be connected")
            Log.write("Paused: \(job.input.path) disappeared (drive disconnected?)")
        } else {
            job.state = .failed(error.localizedDescription)
            Log.write("Failed: \(job.input.path) — \(error.localizedDescription)")
        }
    }

    /// Keeps the Mac from sleeping while files convert (the display may still sleep).
    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting videos")
    }

    private func endActivity() {
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    // MARK: Saving

    private struct Saved: Codable {
        struct Entry: Codable {
            var id: UUID
            var input: String
            var preset: Preset
            var encoder: String
            var scaler: String
            var state: String
            var message: String?
            var summary: String?
            var custom: CustomSettings?
        }
        var entries: [Entry]
        var pauseReason: String?
    }

    private static var saveURL: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Convertor", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("queue.json")
    }

    private func save() {
        let entries = jobs.map { job -> Saved.Entry in
            let (state, message): (String, String?) = switch job.state {
            case .waiting, .running: ("waiting", nil) // a running job starts over after a restart
            case .done: ("done", nil)
            case .cancelled: ("cancelled", nil)
            case .skipped(let why): ("skipped", why)
            case .failed(let why): ("failed", why)
            }
            return Saved.Entry(id: job.id, input: job.input.path, preset: job.preset,
                               encoder: job.settings.encoder.rawValue, scaler: job.settings.scaler.rawValue,
                               state: state, message: message, summary: job.summary.isEmpty ? nil : job.summary,
                               custom: job.custom)
        }
        // A pause the user chose stays; a drive or space pause is re-checked on the next launch.
        let saved = Saved(entries: entries, pauseReason: pauseReason == Self.userPause ? pauseReason : nil)
        do {
            try JSONEncoder().encode(saved).write(to: Self.saveURL, options: .atomic)
        } catch {
            Log.write("Could not save the queue: \(error.localizedDescription)")
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.saveURL),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        jobs = saved.entries.map { entry in
            let settings = EngineSettings(encoder: EncoderKind(rawValue: entry.encoder) ?? .mediaEngine,
                                          scaler: ScalerKind(rawValue: entry.scaler) ?? .hardware)
            let job = Job(id: entry.id, input: URL(fileURLWithPath: entry.input), preset: entry.preset,
                          settings: settings, custom: entry.custom)
            switch entry.state {
            case "done": job.state = .done; job.progress = 1
            case "cancelled": job.state = .cancelled
            case "skipped": job.state = .skipped(entry.message ?? "")
            case "failed": job.state = .failed(entry.message ?? "")
            default: job.state = .waiting
            }
            job.summary = entry.summary ?? ""
            return job
        }
        pauseReason = saved.pauseReason
        if !jobs.isEmpty { Log.write("Restored a queue of \(jobs.count) file(s), \(waitingCount) waiting.") }
    }
}

/// A plain-text log at ~/Library/Logs/Convertor/Convertor.log (open it with Console or any editor).
enum Log {
    static let url: URL = {
        let folder = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Convertor", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("Convertor.log")
    }()

    private static let lock = NSLock()

    static func write(_ line: String) {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
            .dateSeparator(.dash).timeSeparator(.colon).dateTimeSeparator(.space))
        guard let data = "\(stamp)  \(line)\n".data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }
}

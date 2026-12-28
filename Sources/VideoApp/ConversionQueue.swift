import AppKit
import ConverterCore
import Foundation
import Observation
import UserNotifications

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
        let name = SavedFiles.withoutNumber(url.deletingPathExtension().lastPathComponent)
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
    /// The preset, with the Custom settings at the time the file was added. Can be changed in the Preview window.
    var choice: PresetChoice
    let settings: EngineSettings
    /// The folders to recreate in Save to, e.g. "Movies/Films"; nil for a file dropped by itself.
    let subfolder: String?
    /// Set when another film already has this one's name in Save to: "Alien (4K HEVC) 2.mov".
    var number: Int?
    var state: State = .waiting
    var progress: Double = 0
    var live: ConversionProgress?
    var summary = ""
    var task: Task<Void, Never>?
    /// Set in the Preview window.
    var edits = JobEdits()
    /// Not started while its Preview window is open.
    var isHeld = false
    /// Cancelled only so it can start over with new edits.
    var restartAfterCancel = false

    // For Review Originals (see Originals in ConverterCore).
    /// The original's size and date when its conversion started.
    var originalWhenConverted: Originals.Stamp?
    /// What the new file should contain, from the conversion.
    var expected: OutputCheck.Expected?
    /// The new file's size and date when it passed the full check; nil if it hasn't (yet).
    var newFileWhenChecked: Originals.Stamp?
    var checkFailure: String?
    /// Set when the file was skipped because of its video format, e.g. "VP9".
    var unsupportedFormat: String?
    /// Something the new file doesn't have, e.g. Dolby Vision. Shown on the row and in Review Originals.
    var warning: String?
    /// Which subtitles were read from pictures or left out. Shown in the same places.
    var subtitleNote: String?
    /// Where the original went in Convertor Originals, once moved.
    var originalMovedTo: String?
    /// While Review Originals plays the new file through (0...1).
    var checkProgress: Double?

    /// Forgets a previous result, before converting again.
    func resetResult() {
        summary = ""
        expected = nil
        newFileWhenChecked = nil
        checkFailure = nil
        unsupportedFormat = nil
        warning = nil
        subtitleNote = nil
        number = nil
    }

    var removalCandidate: Originals.Candidate {
        Originals.Candidate(original: input, newFile: output, isDone: state == .done, isTrimmed: options.isTrimmed,
                            isAudioOnly: preset == .audio, originalWhenConverted: originalWhenConverted,
                            expected: expected, newFileWhenChecked: newFileWhenChecked, checkFailure: checkFailure,
                            alreadyMoved: originalMovedTo != nil)
    }

    var preset: Preset { choice.preset }
    var custom: CustomSettings? { choice.custom }
    /// The folder chosen with Save to; nil saves next to the original.
    var saveTo: URL? { custom?.outputFolder.map { URL(fileURLWithPath: $0, isDirectory: true) } }

    var outputFolder: URL {
        saveTo.map { SavedFiles.folder(root: $0, subfolder: subfolder) } ?? input.deletingLastPathComponent()
    }

    /// Without a number.
    var outputName: String { edits.cleanName ?? choice.defaultOutputName(for: input) }

    var output: URL {
        outputFolder.appendingPathComponent(SavedFiles.numbered(outputName, number ?? 1))
            .appendingPathExtension(choice.outputExtension)
    }

    /// Two files in the queue with the same key would do the same work twice. Files with the same name in
    /// Save to can be different films, so there the original counts too.
    var duplicateKey: String {
        guard let saveTo else { return output.path }
        return [input.path, saveTo.path, outputName, choice.outputExtension].joined(separator: "\n")
    }

    var options: ConversionOptions {
        var options = preset.options(settings: settings, custom: custom)
        options.trimStart = edits.trimStart
        options.trimEnd = edits.trimEnd
        options.metadata = edits.metadata
        // The full check is part of every conversion while removing originals is turned on.
        options.playThroughCheck = OriginalsSettings.isOn && preset != .audio && !options.isTrimmed
        return options
    }

    var isFinished: Bool { state != .waiting && state != .running }

    init(id: UUID = UUID(), input: URL, choice: PresetChoice, settings: EngineSettings, subfolder: String? = nil) {
        self.id = id
        self.input = input
        self.choice = choice
        self.settings = settings
        self.subfolder = subfolder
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
    nonisolated static let movieExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mkv", "avi", "mts", "m2ts", "ts", "mpg", "mpeg", "wmv", "webm", "3gp", "flv", "vob",
    ]

    var jobs: [Job] = [] { didSet { updateDockBadge() } }
    var preset: Preset = Preset(rawValue: UserDefaults.standard.string(forKey: "preset") ?? "") ?? .uhd {
        didSet { UserDefaults.standard.set(preset.rawValue, forKey: "preset") }
    }
    /// Why the queue is on hold, e.g. a disconnected drive. nil while it runs normally.
    private(set) var pauseReason: String?
    private(set) var isScanning = false
    private var isRunning = false
    private var activity: NSObjectProtocol?

    var runningJob: Job? { jobs.first { $0.state == .running } }
    /// Originals moved to Convertor Originals, for Put Back (OriginalsReview.swift).
    let originals = OriginalsLedger()
    /// Which film each file in a Save to folder came from (SaveTo.swift).
    let savedFiles = SavedFilesLedger()
    /// Set to open Review Originals, e.g. from the "finished" notification.
    var wantsOriginalsReview = false
    /// Checks started in Review Originals; they go on when the window is closed.
    var originalsCheck: Task<Void, Never>?
    /// Counts finished checks, so Review Originals knows to look again.
    var checksFinished = 0
    /// Seconds each finished file took in this batch, for the overall estimate.
    private var batchTimes: [Double] = []
    private var batchStarted = false

    /// "File 12 of 240 · about 9 h left" while a batch runs.
    var overview: String? {
        let active = jobs.filter { $0.state != .cancelled }
        let left = waitingCount + (runningJob == nil ? 0 : 1)
        guard left > 0 else { return nil }
        var text = "File \(active.count - waitingCount) of \(active.count)"
        if runningJob == nil { text = "\(left) file\(left == 1 ? "" : "s") waiting" }
        if let seconds = secondsLeft { text += " · about \(Self.roughDuration(seconds)) left" }
        return text
    }

    /// Estimate for the whole queue, once one file of this batch has finished.
    var secondsLeft: Double? {
        guard !batchTimes.isEmpty else { return nil }
        let average = batchTimes.reduce(0, +) / Double(batchTimes.count)
        let current = runningJob?.live?.secondsLeft ?? (runningJob == nil ? 0 : average)
        return current + Double(waitingCount) * average
    }

    /// Dock-sized: "45m", "9h", "2d".
    static func compactDuration(_ seconds: Double) -> String {
        if seconds < 3600 { return "\(max(Int((seconds / 60).rounded()), 1))m" }
        if seconds < 86_400 * 2 { return "\(Int((seconds / 3600).rounded()))h" }
        return "\(Int((seconds / 86_400).rounded()))d"
    }

    static func roughDuration(_ seconds: Double) -> String {
        if seconds < 90 { return "1 min" }
        if seconds < 3600 { return "\(Int((seconds / 60).rounded())) min" }
        let hours = seconds / 3600
        return hours < 10 ? String(format: "%.1f h", hours) : "\(Int(hours.rounded())) h"
    }
    var waitingCount: Int { jobs.lazy.filter { $0.state == .waiting }.count }
    var doneCount: Int { jobs.lazy.filter { $0.state == .done }.count }
    var failedCount: Int { jobs.lazy.filter { if case .failed = $0.state { true } else { false } }.count }
    var skippedCount: Int { jobs.lazy.filter { if case .skipped = $0.state { true } else { false } }.count }

    /// "3 files skipped, because … : 2 VP9, 1 VC-1.", or nil.
    var unsupportedSummary: String? { VideoFormat.skippedSummary(jobs.compactMap(\.unsupportedFormat)) }

    init() {
        // Preview and unpacked copies of MKV files left over from a crash.
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        for folder in ["Convertor/Preview", "Convertor/Remux"] {
            try? FileManager.default.removeItem(at: caches.appendingPathComponent(folder))
        }
        load()
        Notifier.setUp(queue: self)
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

    nonisolated static let userPause = "Paused"

    // MARK: Adding

    /// Adds files, and every movie inside dropped folders (scanned in the background).
    func add(_ urls: [URL]) {
        let choice = PresetChoice(preset, name: CustomPresets.shared.activeName)
        let settings = EngineSettings.current
        isScanning = true
        Task.detached(priority: .userInitiated) {
            let files = urls.flatMap { Self.movies(in: $0) }
            await MainActor.run {
                var known = Set(self.jobs.filter { $0.state != .cancelled }.map(\.duplicateKey))
                let new = files.map { Job(input: $0.url, choice: choice, settings: settings,
                                          subfolder: $0.subfolder) }
                    .filter { job in
                        if known.contains(job.duplicateKey) { return false }
                        // A film dropped twice at once, e.g. with its folder and by itself.
                        if job.saveTo != nil { known.insert(job.duplicateKey) }
                        return true
                    }
                self.jobs.append(contentsOf: new)
                self.isScanning = false
                if !new.isEmpty { Log.write("Added \(new.count) file(s) as \(choice.title).") }
                self.save()
                self.runNext()
            }
        }
    }

    /// Movies with the folders they were in, starting with the dropped folder itself.
    nonisolated private static func movies(in url: URL) -> [(url: URL, subfolder: String?)] {
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        guard isDirectory else { return isMovie(url) ? [(url, nil)] : [] }
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var found: [(url: URL, subfolder: String?)] = []
        for case let file as URL in enumerator {
            // Originals moved aside are never converted again.
            if Originals.isHoldingFolder(file) { enumerator.skipDescendants(); continue }
            if isMovie(file) {
                found.append((file, SavedFiles.subfolder(dropped: url, file: file, level: enumerator.level)))
            }
        }
        return found.sorted { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
    }

    nonisolated private static func isMovie(_ url: URL) -> Bool {
        movieExtensions.contains(url.pathExtension.lowercased()) && !Preset.isOutput(url)
            && !url.lastPathComponent.hasPrefix(".")
    }

    // MARK: Controls

    func pause(_ reason: String = ConversionQueue.userPause) {
        pauseReason = reason
        save()
        if reason != Self.userPause { Notifier.post(title: "Convertor paused", body: reason) }
    }

    private func batchFinished() {
        batchStarted = false
        let done = jobs.filter { $0.state == .done }.count
        let failed = failedCount
        var body = "\(done) file\(done == 1 ? "" : "s") converted."
        if failed > 0 { body += " \(failed) failed." }
        if let unsupportedSummary { body += " " + unsupportedSummary }
        let warnings = jobs.lazy.filter { $0.warning != nil }.count
        if warnings > 0 { body += " \(warnings) without Dolby Vision, see the list." }
        let reviewable = OriginalsSettings.isOn && jobs.contains { $0.state == .done && $0.originalMovedTo == nil }
        if reviewable { body += " Review the originals when you're ready." }
        Notifier.post(title: "Convertor is finished", body: body, offersReview: reviewable)
        Log.write("Queue finished. \(body)")
    }

    /// Files left, plus the time left once there is an estimate: "12 · 9h".
    func updateDockBadge() {
        let left = jobs.lazy.filter { $0.state == .waiting || $0.state == .running }.count
        var label = left > 0 ? "\(left)" : nil
        if left > 0, let seconds = secondsLeft { label! += " · " + Self.compactDuration(seconds) }
        if NSApp?.dockTile.badgeLabel != label { NSApp?.dockTile.badgeLabel = label }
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

    /// Applies edits from the Preview window. A running file starts over; a finished one is queued again.
    func apply(_ edits: JobEdits, choice: PresetChoice, to job: Job) {
        job.edits = edits
        job.choice = choice
        switch job.state {
        case .running:
            job.restartAfterCancel = true
            job.task?.cancel()
        case .waiting:
            break
        default:
            job.state = .waiting
            job.progress = 0
            job.resetResult()
        }
        save()
        runNext()
    }

    /// Cancels a file, and the copy being unpacked ahead for it, if any.
    func cancel(_ job: Job) {
        job.cancel()
        if let current = ahead, current.id == job.id {
            ahead = nil
            current.task.cancel()
            let url = current.url
            Task { _ = await current.task.value; try? FileManager.default.removeItem(at: url) }
        }
        save()
    }

    func hold(_ job: Job, _ held: Bool) {
        job.isHeld = held
        if !held { runNext() }
    }

    // MARK: Running

    private func runNext() {
        guard !isRunning, pauseReason == nil,
              let job = jobs.first(where: { $0.state == .waiting && !$0.isHeld }) else {
            if !isRunning {
                endActivity()
                if pauseReason == nil && waitingCount == 0 && batchStarted { batchFinished() }
            }
            return
        }
        if let reason = missingSaveTo(for: job) {
            endActivity()
            pause(reason)
            Log.write("Paused: \(reason)")
            return
        }
        if !batchStarted {
            batchStarted = true
            batchTimes = []
            Notifier.requestPermission()
        }
        isRunning = true
        beginActivity()
        job.state = .running
        job.progress = 0
        job.resetResult()
        job.originalWhenConverted = Originals.Stamp.of(job.input)
        save()
        Log.write("Start: \(job.input.path) → \(job.custom?.summary ?? job.preset.title), \(job.settings.shortDescription(upscaled: job.preset != .sameSize))")

        // An unpacked copy made ahead of time is only for this file; drop any other.
        let ahead = takeUnpacked(for: job)
        job.task = Task {
            let started = Date()
            let found = place(for: job)
            if case .converted(let file) = found {
                let saveTo = job.saveTo
                let elsewhere = file.deletingLastPathComponent().path != job.outputFolder.path
                job.state = .skipped(elsewhere ? "Already converted: \(Self.path(of: file, in: saveTo))" : "Already converted")
                if saveTo != nil, !savedFiles.files.isRecorded(file) {
                    savedFiles.record(file, from: job.input, stamp: job.originalWhenConverted)
                }
                Log.write("Skipped (already converted): \(job.input.path)")
                if let ahead { ahead.task.cancel(); try? FileManager.default.removeItem(at: ahead.url) }
            } else {
                if case .free(let number) = found, number > 1 { job.number = number }
                var unpacked: URL?
                if let ahead, await ahead.task.value { unpacked = ahead.url }
                // Start on the next MKV now, so it is ready when this file is done.
                unpackAhead(after: job)
                await convert(job, unpacked: unpacked)
                if let unpacked { try? FileManager.default.removeItem(at: unpacked) }
                if job.state == .done { batchTimes.append(Date().timeIntervalSince(started)) }
            }
            if job.restartAfterCancel {
                job.restartAfterCancel = false
                if job.state == .cancelled { job.state = .waiting; job.progress = 0; job.live = nil }
                Log.write("Restarting with new settings: \(job.input.path)")
            }
            isRunning = false
            save()
            runNext()
        }
    }

    // MARK: Unpacking ahead

    /// While one file encodes on the Media Engine, FFmpeg unpacks the next MKV into a temporary
    /// MOV on the internal SSD, so its conversion can start straight away.
    private var ahead: (id: UUID, url: URL, task: Task<Bool, Never>)?

    private static var unpackFolder: URL {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Convertor/Remux", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func takeUnpacked(for job: Job) -> (url: URL, task: Task<Bool, Never>)? {
        guard let current = ahead else { return nil }
        ahead = nil
        if current.id == job.id { return (current.url, current.task) }
        current.task.cancel()
        let url = current.url
        Task { _ = await current.task.value; try? FileManager.default.removeItem(at: url) }
        return nil
    }

    private func unpackAhead(after current: Job) {
        guard ahead == nil, FFmpeg.isAvailable,
              let next = jobs.first(where: { $0 !== current && $0.state == .waiting && !$0.isHeld }),
              FFmpeg.needsPreviewCopy(next.input),
              case .free = place(for: next) else { return }
        let size = (try? next.input.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        let folder = Self.unpackFolder
        // Leave room on the internal SSD for the current file's own copy too.
        guard let space = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage,
              space > size * 2 + 20_000_000_000 else { return }
        let url = folder.appendingPathComponent("\(next.id.uuidString).mov")
        let input = next.input
        Log.write("Unpacking ahead: \(input.path)")
        let task = Task.detached(priority: .utility) { () -> Bool in
            do {
                try await FFmpeg.unpack(input, to: url)
                return !Task.isCancelled
            } catch {
                try? FileManager.default.removeItem(at: url)
                Log.write("Unpacking ahead failed (will unpack when its turn comes): \(error.localizedDescription)")
                return false
            }
        }
        ahead = (next.id, url, task)
    }

    private func convert(_ job: Job, unpacked: URL? = nil) async {
        var options = job.options
        options.unpackedSource = unpacked
        var newFolders: [URL] = []
        // Don't leave empty folders behind for a film that was skipped, cancelled or failed.
        defer { if job.state != .done { SavedFiles.removeIfEmpty(newFolders) } }
        do {
            if let saveTo = job.saveTo {
                newFolders = try SavedFiles.createFolders(root: saveTo, subfolder: job.subfolder)
            }
            let report = try await Converter().convert(
                input: job.input, output: job.output, options: options,
                log: { Log.write("  " + $0) },
                progress: { p in Task { @MainActor in job.progress = p.fraction; job.live = p; self.updateDockBadge() } })
            job.progress = 1
            job.state = .done
            job.expected = report.expected
            if job.saveTo != nil { savedFiles.record(job.output, from: job.input, stamp: job.originalWhenConverted) }
            if report.playedThrough { job.newFileWhenChecked = Originals.Stamp.of(job.output) }
            job.warning = report.dolbyVisionWarning
            job.subtitleNote = report.subtitleNote
            let size = ByteCountFormatter.string(fromByteCount: report.outputBytes, countStyle: .file)
            let time = Duration.seconds(report.seconds).formatted(.time(pattern: .hourMinuteSecond))
            job.summary = job.preset == .audio
                ? "Audio · \(size) · \(time)"
                : String(format: "%d×%d%@ · %@ · %@ (%.0f fps)", Int(report.outputSize.width),
                         Int(report.outputSize.height), report.range.isHDR ? " \(report.range.displayName)" : "", size, time, report.framesPerSecond)
            Log.write("Done: \(job.output.path) — \(job.summary)")
        } catch is CancellationError {
            job.state = .cancelled
            Log.write("Cancelled: \(job.input.path)")
        } catch ConverterError.skipped(let why) {
            job.state = .skipped(why.prefix(1).uppercased() + why.dropFirst())
            Log.write("Skipped (\(why)): \(job.input.path)")
        } catch ConverterError.unsupported(let format, let why) {
            job.unsupportedFormat = format
            job.state = .skipped(why.prefix(1).uppercased() + why.dropFirst())
            Log.write("Skipped (\(why)): \(job.input.path)")
        } catch let error as ConverterError {
            await handle(error, for: job)
        } catch {
            await handle(error, for: job)
        }
    }

    /// "Movies/Films/Alien (4K HEVC).mov" for a file in Save to.
    private static func path(of file: URL, in saveTo: URL?) -> String {
        guard let saveTo, file.path.hasPrefix(saveTo.path + "/") else { return file.lastPathComponent }
        return String(file.path.dropFirst(saveTo.path.count + 1))
    }

    /// Decides what an error means for the queue: a missing drive, a missing Save to folder or a full drive holds
    /// it, because every next file would fail too. Anything else is only about this file, and the queue carries on.
    private func handle(_ error: Error, for job: Job) async {
        if case ConverterError.insufficientSpace = error {
            // Not this file's fault: put it back and hold the queue.
            putBackAndPause(job, error.localizedDescription)
            return
        }
        var wasMissing = false
        if case ConverterError.inputMissing = error { wasMissing = true }
        if !wasMissing, Drive.name(of: job.input) != nil || job.saveTo.flatMap(Drive.name) != nil {
            // Reading or writing can fail a moment before macOS notices that the drive was pulled out.
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled {
                job.state = .cancelled
                Log.write("Cancelled: \(job.input.path)")
                return
            }
        }
        if let drive = Drive.disconnected(for: job.input) {
            putBackAndPause(job, Self.waiting(for: drive))
        } else if let reason = missingSaveTo(for: job) {
            putBackAndPause(job, reason)
        } else {
            // The drive is there but the file isn't: it was moved, renamed or deleted, and waiting won't bring it back.
            let isGone = !FileManager.default.fileExists(atPath: job.input.path)
            let why = isGone ? ConverterError.inputMissing(job.input).localizedDescription : error.localizedDescription
            job.state = .failed(why)
            Log.write("Failed: \(job.input.path) — \(why)")
        }
    }

    /// Puts a file back in the queue and pauses, for a problem that isn't the file's own.
    private func putBackAndPause(_ job: Job, _ reason: String) {
        job.state = .waiting
        job.progress = 0
        pause(reason)
        Log.write("Paused: \(reason) (at \(job.input.path))")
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
            var presetName: String?
            var subfolder: String?
            var number: Int?
            var edits: JobEdits?
            var originalWhenConverted: Originals.Stamp?
            var expected: OutputCheck.Expected?
            var newFileWhenChecked: Originals.Stamp?
            var checkFailure: String?
            var originalMovedTo: String?
            var unsupportedFormat: String?
            var warning: String?
            var subtitleNote: String?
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

    func save() {
        updateDockBadge()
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
                               custom: job.custom, presetName: job.choice.name,
                               subfolder: job.subfolder, number: job.number,
                               edits: job.edits.isEmpty ? nil : job.edits,
                               originalWhenConverted: job.originalWhenConverted, expected: job.expected,
                               newFileWhenChecked: job.newFileWhenChecked, checkFailure: job.checkFailure,
                               originalMovedTo: job.originalMovedTo, unsupportedFormat: job.unsupportedFormat,
                               warning: job.warning, subtitleNote: job.subtitleNote)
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
            let job = Job(id: entry.id, input: URL(fileURLWithPath: entry.input),
                          choice: PresetChoice(entry.preset, custom: entry.custom, name: entry.presetName),
                          settings: settings, subfolder: entry.subfolder)
            job.number = entry.number
            switch entry.state {
            case "done": job.state = .done; job.progress = 1
            case "cancelled": job.state = .cancelled
            case "skipped": job.state = .skipped(entry.message ?? "")
            case "failed": job.state = .failed(entry.message ?? "")
            default: job.state = .waiting
            }
            job.summary = entry.summary ?? ""
            job.edits = entry.edits ?? JobEdits()
            job.originalWhenConverted = entry.originalWhenConverted
            job.expected = entry.expected
            job.newFileWhenChecked = entry.newFileWhenChecked
            job.checkFailure = entry.checkFailure
            job.originalMovedTo = entry.originalMovedTo
            job.unsupportedFormat = entry.unsupportedFormat
            job.warning = entry.warning
            job.subtitleNote = entry.subtitleNote
            return job
        }
        // Files saved before there was a record of them.
        for job in jobs where job.state == .done && job.saveTo != nil && !savedFiles.files.isRecorded(job.output) {
            savedFiles.record(job.output, from: job.input, stamp: job.originalWhenConverted)
        }
        pauseReason = saved.pauseReason
        if !jobs.isEmpty { Log.write("Restored a queue of \(jobs.count) file(s), \(waitingCount) waiting.") }
    }
}

/// What the Preview window changes for one file.
struct JobEdits: Codable, Equatable {
    var trimStart: Double?
    var trimEnd: Double?
    /// Output file name without extension; nil = the automatic "Film (4K HEVC)".
    var name: String?
    var metadata = OutputMetadata()

    var isEmpty: Bool { self == JobEdits() }

    /// The name with characters macOS doesn't allow in file names replaced, or nil if blank.
    var cleanName: String? {
        guard let name else { return nil }
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, !cleaned.hasPrefix(".") else { return nil }
        return cleaned
    }
}

/// Banners for "finished" and "paused" (the first batch asks for permission).
enum Notifier {
    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    static let reviewCategory = "finished-review"
    static let reviewAction = "review-originals"

    /// Adds the "Review Originals" button to the "finished" banner and listens for it.
    static func setUp(queue: ConversionQueue) {
        guard Bundle.main.bundleIdentifier != nil else { return } // not when run outside the app bundle
        let review = UNNotificationAction(identifier: reviewAction, title: "Review Originals", options: [.foreground])
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([
            UNNotificationCategory(identifier: reviewCategory, actions: [review], intentIdentifiers: []),
        ])
        NotificationHandler.shared.queue = queue
        center.delegate = NotificationHandler.shared
    }

    static func post(title: String, body: String, offersReview: Bool = false) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if offersReview { content.categoryIdentifier = reviewCategory }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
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

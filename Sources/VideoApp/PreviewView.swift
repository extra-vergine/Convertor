import AppKit
import AVKit
import ConverterCore
import SwiftUI

/// Drops down over the main window for one file: play and scrub through it, set In (I) and Out (O)
/// to trim, convert a test clip, and choose the preset, file name and tags. Nothing changes until Apply.
struct PreviewView: View {
    let job: Job
    @Environment(ConversionQueue.self) private var queue
    @Environment(\.dismiss) private var dismiss

    @State private var edits = JobEdits()
    @State private var nameText = ""
    @State private var player: AVPlayer?
    @State private var duration: Double = 0
    @State private var now: Double = 0
    @State private var status = "Opening…"
    @State private var previewCopy: URL?
    @State private var timeObserver: Any?
    @State private var keyMonitor: Any?
    @State private var loadTask: Task<Void, Never>?
    /// What the player opens: the original, or an unpacked copy of an MKV.
    @State private var movie: URL?
    @State private var choices: [PresetChoice] = []
    @State private var choiceIndex = 0
    @State private var tester = ClipTester()
    /// The player shows the test clip instead of the original.
    @State private var showsConverted = false
    /// The original's own tags: kept for every field that stays empty.
    @State private var originalTags = OutputMetadata()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(job.input.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)

            ZStack {
                Rectangle().fill(.black)
                if let player {
                    PlayerView(player: player)
                } else {
                    Text(status).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
                }
            }
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            trimBar
            trimControls

            Divider()
            outputForm

            if let note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(applyTitle) {
                    var final = edits
                    final.name = nameText.isEmpty ? nil : nameText
                    queue.apply(final, choice: choice, to: job)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 640)
        .onAppear(perform: open)
        .onDisappear(perform: close)
    }

    // MARK: Trim

    private var inPoint: Double { edits.trimStart ?? 0 }
    private var outPoint: Double { edits.trimEnd ?? duration }

    private var trimBar: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let scale = duration > 0 ? width / duration : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 8)
                Rectangle().fill(Color.accentColor.opacity(0.6))
                    .frame(width: max((outPoint - inPoint) * scale, 2), height: 8)
                    .offset(x: inPoint * scale)
                Rectangle().fill(.primary).frame(width: 2, height: 18).offset(x: min(now * scale, width - 2))
            }
            .frame(height: 18)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard duration > 0 else { return }
                seek(to: min(max(value.location.x / width, 0), 1) * duration)
            })
        }
        .frame(height: 18)
        .disabled(player == nil)
        .help("Click or drag to move through the movie")
    }

    private var trimControls: some View {
        HStack(spacing: 8) {
            Button("Set In (⌥I)") { setIn() }
            Button { seek(to: inPoint) } label: { Text("In " + Self.clock(inPoint)).monospacedDigit() }
                .buttonStyle(.link).help("Go to the In point")
            Spacer()
            Text(Self.clock(now)).monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Button { seek(to: outPoint) } label: { Text("Out " + Self.clock(outPoint)).monospacedDigit() }
                .buttonStyle(.link).help("Go to the Out point")
            Button("Set Out (⌥O)") { setOut() }
            Button("Clear") { edits.trimStart = nil; edits.trimEnd = nil }
                .disabled(edits.trimStart == nil && edits.trimEnd == nil)
        }
        .disabled(player == nil)
    }

    private func setIn() {
        edits.trimStart = now < 0.05 ? nil : now
        if let end = edits.trimEnd, end <= now { edits.trimEnd = nil }
    }

    private func setOut() {
        edits.trimEnd = now > duration - 0.05 ? nil : now
        if let start = edits.trimStart, start >= now { edits.trimStart = nil }
    }

    // MARK: Test clip

    private var choice: PresetChoice { choices.indices.contains(choiceIndex) ? choices[choiceIndex] : job.choice }

    private var testRow: some View {
        HStack(spacing: 8) {
            switch tester.state {
            case .running:
                ProgressView(value: tester.progress)
                Button("Stop") { tester.clear() }
            case .idle, .done, .failed:
                Button("Convert 30 Seconds") { startTest() }
                    .disabled(player == nil || choice.preset == .audio)
                    .help("Converts 30 seconds from the current position, or from the middle if you haven't moved")
                testStatus
            }
            Spacer(minLength: 0)
            if tester.result != nil {
                Picker("Show", selection: Binding(get: { showsConverted }, set: { show(converted: $0) })) {
                    Text("Original").tag(false)
                    Text("Converted").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help("Compare the same moment before and after")
            }
        }
    }

    @ViewBuilder private var testStatus: some View {
        if case .failed(let message) = tester.state {
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
        } else if let result = tester.result {
            VStack(alignment: .leading, spacing: 1) {
                Text("About \(ClipTester.size(result.estimatedBytes(keeping: outPoint - inPoint)))").fontWeight(.medium)
                Text("\(result.title)\(originalSize.map { " · original \($0)" } ?? "")")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                if let warning = result.report.dolbyVisionWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                }
            }
            .help("Estimated size of the whole result. The real size can differ, because some scenes need more data than others.")
        } else {
            Text("Check the picture and estimate the size first").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var originalSize: String? {
        guard edits.trimStart == nil, edits.trimEnd == nil,
              let bytes = try? job.input.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return nil }
        return ClipTester.size(Int64(bytes))
    }

    private func startTest() {
        guard let movie else { return }
        if showsConverted { show(converted: false) }
        var options = choice.preset.options(settings: job.settings, custom: choice.custom)
        options.trimStart = edits.trimStart
        options.trimEnd = edits.trimEnd
        tester.start(movie: job.input, unpacked: movie == job.input ? nil : movie, choice: choice, options: options,
                     position: now, keptSeconds: outPoint - inPoint) {
            show(converted: true)
        }
    }

    /// Where the player's zero is in the original.
    private var playerOffset: Double { showsConverted ? tester.result?.report.clip.start ?? 0 : 0 }

    /// Switches the player between the original and the test clip, staying at the same moment.
    private func show(converted: Bool) {
        guard let player, let movie, let result = tester.result, converted != showsConverted else { return }
        let clip = result.report.clip
        let isPlaying = player.rate != 0
        let isInClip = now >= clip.start && now < clip.start + clip.seconds
        let position = converted && !isInClip ? clip.start : now
        player.pause()
        showsConverted = converted
        player.replaceCurrentItem(with: AVPlayerItem(url: converted ? result.url : movie))
        seek(to: position)
        if isPlaying { player.play() }
    }

    // MARK: Output

    private var outputForm: some View {
        Form {
            Picker("Preset", selection: $choiceIndex) {
                ForEach(choices.indices, id: \.self) { index in Text(choiceTitle(index)).tag(index) }
            }
            LabeledContent("Test") { testRow }
            LabeledContent("File name") {
                HStack(spacing: 4) {
                    TextField("", text: $nameText, prompt: Text(choice.defaultOutputName(for: job.input)))
                    Text("." + choice.outputExtension).foregroundStyle(.secondary)
                }
            }
            TextField("Title", text: $edits.metadata.title, prompt: kept(\.title))
            TextField("Artist / Director", text: $edits.metadata.artist, prompt: kept(\.artist))
            HStack {
                TextField("Year", text: $edits.metadata.year, prompt: kept(\.year)).frame(width: 140)
                TextField("Genre", text: $edits.metadata.genre, prompt: kept(\.genre))
            }
            TextField("Description", text: $edits.metadata.description, prompt: kept(\.description), axis: .vertical).lineLimit(2...4)
            TextField("Comment", text: $edits.metadata.comment, prompt: kept(\.comment))
        }
        .formStyle(.columns)
    }

    /// Two entries can both be Custom: the file's own settings, and the ones in the main window now.
    private func choiceTitle(_ index: Int) -> String {
        let title = choices[index].title
        guard index > 0, title == choices[0].title else { return title }
        return choices[index].name == nil ? "\(title) (current settings)" : "\(title) (as saved now)"
    }

    /// Shows the original's tag in grey in an empty field.
    private func kept(_ field: KeyPath<OutputMetadata, String>) -> Text? {
        let value = originalTags[keyPath: field]
        return value.isEmpty ? nil : Text(value)
    }

    private var applyTitle: String {
        switch job.state {
        case .waiting: "Apply"
        case .running: "Apply and Restart"
        default: "Convert Again"
        }
    }

    private var note: String? {
        switch job.state {
        case .waiting: "This file waits while this window is open."
        case .running: "This file is converting now. Applying starts it over with your changes."
        case .done: "The converted file is never overwritten: give it a new file name to convert it again."
        default: nil
        }
    }

    // MARK: Player

    private func open() {
        edits = job.edits
        nameText = job.edits.name ?? ""
        choices = PresetChoice.all(startingWith: job.choice)
        if job.state == .waiting { queue.hold(job, true) }
        installKeys()
        loadTask = Task { await load() }
        Task {
            if let info = try? await SourceInfo.read(job.input) { originalTags = info.tags }
        }
    }

    private func load() async {
        var url = job.input
        if FFmpeg.needsPreviewCopy(url) {
            guard FFmpeg.isAvailable else {
                status = "A preview of .\(url.pathExtension) files needs FFmpeg.\nYou can still set the name and tags."
                return
            }
            status = "Preparing the preview…"
            let folder = ClipTester.folder
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent(UUID().uuidString + ".mov")
            previewCopy = copy
            do {
                try await FFmpeg.makePreview(of: url, at: copy)
            } catch {
                if !Task.isCancelled { status = "Couldn't open a preview: \(error.localizedDescription)" }
                return
            }
            url = copy
        }
        guard !Task.isCancelled else { return }
        let asset = AVURLAsset(url: url)
        guard let seconds = try? await asset.load(.duration).seconds, seconds > 0 else {
            status = "macOS can't play this file."
            return
        }
        duration = seconds
        movie = url
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main) { time in
            MainActor.assumeIsolated { now = (time.seconds.isFinite ? time.seconds : 0) + playerOffset }
        }
        self.player = player
        if let start = edits.trimStart { seek(to: start) }
    }

    private func close() {
        loadTask?.cancel()
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        player = nil
        tester.clear()
        if let previewCopy { try? FileManager.default.removeItem(at: previewCopy) }
        if job.isHeld { queue.hold(job, false) }
    }

    private func seek(to seconds: Double) {
        // Moving out of the test clip goes back to the original.
        if showsConverted, let clip = tester.result?.report.clip,
           seconds < clip.start || seconds > clip.start + clip.seconds {
            now = seconds
            return show(converted: false)
        }
        now = seconds
        player?.seek(to: CMTime(seconds: seconds - playerOffset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// ⌥I and ⌥O set the points, unless you're typing in a text field.
    private func installKeys() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .option,
                  !(NSApp.keyWindow?.firstResponder is NSText) else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "i": MainActor.assumeIsolated { setIn() }; return nil
            case "o": MainActor.assumeIsolated { setOut() }; return nil
            default: return event
            }
        }
    }

    /// 1:02:03.04 (hours only when needed, hundredths of a second).
    static func clock(_ seconds: Double) -> String {
        let total = max(seconds, 0)
        let hours = Int(total) / 3600, minutes = Int(total) / 60 % 60, secs = Int(total) % 60
        let hundredths = Int((total - total.rounded(.down)) * 100)
        return hours > 0
            ? String(format: "%d:%02d:%02d.%02d", hours, minutes, secs, hundredths)
            : String(format: "%d:%02d.%02d", minutes, secs, hundredths)
    }
}

/// AVKit's player with QuickTime-style controls (play, scrub, frame step).
private struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.showsFrameSteppingButtons = true
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

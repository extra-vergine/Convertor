import AppKit
import AVKit
import ConverterCore
import SwiftUI

/// Drops down over the main window for one file: play and scrub through it, set In (I) and Out (O)
/// to trim, and choose the output's file name and tags. Nothing changes until Apply.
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
                    queue.apply(final, to: job)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600)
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

    // MARK: Output

    private var outputForm: some View {
        Form {
            LabeledContent("File name") {
                HStack(spacing: 4) {
                    TextField("", text: $nameText, prompt: Text(job.defaultOutputName))
                    Text("." + job.outputExtension).foregroundStyle(.secondary)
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
            let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Convertor/Preview", isDirectory: true)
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
        let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main) { time in
            MainActor.assumeIsolated { now = time.seconds.isFinite ? time.seconds : 0 }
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
        if let previewCopy { try? FileManager.default.removeItem(at: previewCopy) }
        if job.isHeld { queue.hold(job, false) }
    }

    private func seek(to seconds: Double) {
        now = seconds
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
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

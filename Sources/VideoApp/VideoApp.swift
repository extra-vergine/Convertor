import AppKit
import ConverterCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct ConvertorApp: App {
    @State private var queue: ConversionQueue
    @State private var monitor = SystemMonitor()

    init() {
        Self.moveSettingsFromOldID()
        _queue = State(initialValue: ConversionQueue())
    }

    /// The app ID changed from com.extravergine.convertor to com.capricornlabs.convertor (2026-12-17):
    /// bring the settings across once, so nothing is lost.
    private static func moveSettingsFromOldID() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "movedFromExtravergine"),
              let old = defaults.persistentDomain(forName: "com.extravergine.convertor") else { return }
        for (key, value) in old where defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        defaults.set(true, forKey: "movedFromExtravergine")
    }

    var body: some Scene {
        Window("Convertor", id: "main") {
            ContentView()
                .environment(queue)
                .environment(monitor)
        }
        .windowResizability(.contentSize)
        .commands {
            // Convertor's own About window, the same as in Vector and Inspector.
            CommandGroup(replacing: .appInfo) {
                Button("About Convertor") { AboutWindow.show() }
            }
            CommandGroup(after: .newItem) {
                // Also here, so Put Back is reachable when the queue is empty.
                Button("Review Originals…") { queue.wantsOriginalsReview = true }
            }
            HelpCommands()
        }

        Window("Convertor Help", id: "help") {
            HelpView()
        }
        .windowResizability(.contentSize)

        Settings {
            SettingsView()
        }
    }
}

struct ContentView: View {
    @Environment(ConversionQueue.self) private var queue
    @Environment(SystemMonitor.self) private var monitor
    @State private var isTargeted = false
    @State private var isImporting = false
    @State private var isEditingCustom = false
    @State private var customSummary = CustomSettings.current.summary
    @State private var presets = CustomPresets.shared
    @State private var previewJob: Job?
    @AppStorage(OriginalsSettings.key) private var offersOriginalsReview = false

    var body: some View {
        @Bindable var queue = queue
        VStack(spacing: 14) {
            Picker("Preset", selection: $queue.preset) {
                ForEach(Preset.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)

            HStack(alignment: .firstTextBaseline) {
                if queue.preset == .custom && !presets.saved.all.isEmpty { savedPresetPicker }
                Text(queue.preset == .custom ? customSummary : queue.preset.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if queue.preset == .custom {
                    Button("Edit…") { isEditingCustom = true }
                }
            }

            dropZone

            if let reason = queue.pauseReason {
                Label(reason, systemImage: "pause.circle.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.orange.opacity(0.15)))
            }

            if let skipped = queue.unsupportedSummary {
                Label(skipped, systemImage: "exclamationmark.triangle.fill")
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.yellow.opacity(0.2)))
                    .help("The originals are untouched. The list shows which files.")
            }

            // Always visible, so the window keeps its size and you can watch the hardware idle too.
            MonitorView(job: queue.runningJob, monitor: monitor)

            if queue.isScanning {
                ProgressView("Looking for movies…").controlSize(.small)
            }

            if !queue.jobs.isEmpty {
                if let overview = queue.overview {
                    Text(overview).font(.callout.weight(.medium)).monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                List(queue.jobs) { job in JobRow(job: job) { previewJob = job } }
                    .listStyle(.inset)
                    .frame(minHeight: 140, maxHeight: 360)
                HStack(spacing: 10) {
                    Text(counts).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if queue.failedCount > 0 {
                        Button("Retry Failed") { queue.retryFailed() }
                    }
                    if offersOriginalsReview || !queue.originals.records.isEmpty {
                        Button("Review Originals…") { queue.wantsOriginalsReview = true }
                            .help("Move the originals of checked new files aside, or put them back")
                    }
                    Button("Clear Finished") { queue.clearFinished() }
                        .disabled(!queue.jobs.contains { $0.isFinished })
                    if queue.pauseReason == nil {
                        Button("Pause") { queue.pause() }
                            .disabled(queue.waitingCount == 0 && queue.runningJob == nil)
                            .help("Finishes the current file, then waits")
                    } else {
                        Button("Resume") { queue.resume() }.keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 580)
        .onChange(of: queue.preset) { _, preset in
            // With presets of your own, pick one from the menu instead.
            if preset == .custom && presets.saved.all.isEmpty { isEditingCustom = true }
        }
        .sheet(isPresented: $isEditingCustom, onDismiss: { customSummary = CustomSettings.current.summary }) {
            CustomSettingsView()
        }
        .sheet(item: $previewJob) { job in
            PreviewView(job: job).environment(queue)
        }
        .sheet(isPresented: $queue.wantsOriginalsReview) {
            OriginalsReviewView().environment(queue)
        }
        .onAppear {
            Appearance.apply()
            monitor.start()
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.movie, .folder], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { queue.add(urls) }
        }
    }

    private var savedPresetPicker: some View {
        let active = presets.activeName
        return Picker("Your presets", selection: Binding(get: { active }, set: { name in
            guard let name else { return }
            presets.use(name)
            customSummary = CustomSettings.current.summary
        })) {
            if active == nil { Text("Not saved").tag(String?.none) }
            ForEach(presets.saved.names, id: \.self) { Text($0).tag(String?.some($0)) }
        }
        .labelsHidden()
        .fixedSize()
        .help("Your presets. Save and delete them with Edit…")
    }

    private var counts: String {
        var parts = ["\(queue.waitingCount) waiting", "\(queue.doneCount) done"]
        if queue.skippedCount > 0 { parts.append("\(queue.skippedCount) skipped") }
        if queue.failedCount > 0 { parts.append("\(queue.failedCount) failed") }
        return parts.joined(separator: " · ")
    }

    private var dropZone: some View {
        RoundedRectangle(cornerRadius: 14)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7]))
            .foregroundStyle(isTargeted ? Color.accentColor : .secondary.opacity(0.5))
            .background(RoundedRectangle(cornerRadius: 14).fill(isTargeted ? Color.accentColor.opacity(0.08) : .clear))
            .frame(height: 150)
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "video.badge.waveform").font(.system(size: 34)).foregroundStyle(.secondary)
                    Text("Drop videos or folders here").font(.headline)
                    Button("Choose…") { isImporting = true }.buttonStyle(.link)
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                queue.add(urls)
                return !urls.isEmpty
            } isTargeted: { isTargeted = $0 }
    }
}

struct JobRow: View {
    let job: Job
    @Environment(ConversionQueue.self) private var queue
    var openPreview: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(job.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
                if let changes {
                    Label(changes, systemImage: "scissors").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                switch job.state {
                case .waiting:
                    Text("Waiting · \(job.choice.title)").font(.caption).foregroundStyle(.secondary)
                case .running:
                    if job.live?.isChecking == true {
                        ProgressView("Checking: playing the new file through…", value: job.progress)
                            .font(.caption)
                    } else if job.live?.isReadingSubtitles == true {
                        ProgressView("Reading the picture subtitles…", value: job.progress)
                            .font(.caption)
                    } else {
                        ProgressView(value: job.progress)
                    }
                case .done:
                    Text(job.summary + (job.newFileWhenChecked != nil ? " · checked" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                    if let warning = job.warning {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if let note = job.subtitleNote {
                        Label(note, systemImage: "captions.bubble").font(.caption).foregroundStyle(.secondary)
                    }
                    if job.originalMovedTo != nil {
                        Label("Original moved to \(Originals.folderName)", systemImage: "archivebox")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .cancelled:
                    Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                case .skipped(let why):
                    if job.unsupportedFormat != nil {
                        Label(why, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange).lineLimit(2)
                    } else {
                        Text(why).font(.caption).foregroundStyle(.secondary)
                    }
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer()
            Button(action: openPreview) { Image(systemName: "play.rectangle") }
                .buttonStyle(.borderless)
                .help("Preview, test clip, trim, preset, file name and tags")
            switch job.state {
            case .waiting, .running:
                Button { queue.cancel(job) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .help("Cancel")
            case .done:
                Button { NSWorkspace.shared.activateFileViewerSelecting([job.output]) } label: {
                    Image(systemName: "magnifyingglass.circle.fill")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
            default:
                EmptyView()
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: openPreview)
    }

    /// "0:12.00–1:20:00.00 · Holiday 2025" when the Preview window changed something.
    private var changes: String? {
        var parts: [String] = []
        if job.edits.trimStart != nil || job.edits.trimEnd != nil {
            let start = PreviewView.clock(job.edits.trimStart ?? 0)
            parts.append("\(start)–\(job.edits.trimEnd.map(PreviewView.clock) ?? "end")")
        }
        if job.edits.cleanName != nil || job.number != nil { parts.append("→ " + job.output.lastPathComponent) }
        if !job.edits.metadata.isEmpty { parts.append("tags") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

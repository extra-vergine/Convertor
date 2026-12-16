import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct ConvertorApp: App {
    @State private var queue = ConversionQueue()
    @State private var monitor = SystemMonitor()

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
        }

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

    var body: some View {
        @Bindable var queue = queue
        VStack(spacing: 14) {
            Picker("Preset", selection: $queue.preset) {
                ForEach(Preset.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(queue.preset.detail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            dropZone

            if let job = queue.runningJob {
                MonitorView(job: job, monitor: monitor)
            }

            if !queue.jobs.isEmpty {
                List(queue.jobs) { JobRow(job: $0) }
                    .listStyle(.inset)
                    .frame(minHeight: 140, maxHeight: 320)
                HStack {
                    Spacer()
                    Button("Clear Finished") { queue.clearFinished() }
                        .disabled(!queue.jobs.contains { $0.state != .waiting && $0.state != .running })
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onChange(of: queue.runningJob?.id, initial: true) { _, running in
            if running != nil { monitor.start() } else { monitor.stop() }
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.movie], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { queue.add(urls) }
        }
    }

    private var dropZone: some View {
        RoundedRectangle(cornerRadius: 14)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [7]))
            .foregroundStyle(isTargeted ? Color.accentColor : .secondary.opacity(0.5))
            .background(RoundedRectangle(cornerRadius: 14).fill(isTargeted ? Color.accentColor.opacity(0.08) : .clear))
            .frame(height: 150)
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "film.stack").font(.system(size: 34)).foregroundStyle(.secondary)
                    Text("Drop videos here").font(.headline)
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

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(job.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
                switch job.state {
                case .waiting:
                    Text("Waiting · \(job.preset.title)").font(.caption).foregroundStyle(.secondary)
                case .running:
                    ProgressView(value: job.progress)
                case .done:
                    Text(job.summary).font(.caption).foregroundStyle(.secondary)
                case .cancelled:
                    Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer()
            switch job.state {
            case .waiting, .running:
                Button { job.cancel() } label: { Image(systemName: "xmark.circle.fill") }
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
    }
}

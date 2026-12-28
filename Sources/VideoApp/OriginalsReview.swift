import AppKit
import AVFoundation
import ConverterCore
import SwiftUI
import UserNotifications

/// Settings › Originals: whether Convertor checks every new file thoroughly and offers Review Originals.
enum OriginalsSettings {
    static let key = "offersOriginalsReview"
    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}

/// Every original moved to Convertor Originals, kept in ~/Library/Application Support/Convertor/originals.json
/// so Put Back works after a restart and after Clear Finished. Each folder also has a plain-text Record.txt.
@MainActor @Observable
final class OriginalsLedger {
    private(set) var records: [Originals.Record] = []

    init() { load() }

    /// Originals that are still in a Convertor Originals folder (not put back, folder not deleted).
    var inFolder: [Originals.Record] {
        records.filter { $0.putBack == nil && FileManager.default.fileExists(atPath: $0.movedTo) }
            .sorted { $0.moved > $1.moved }
    }

    func add(_ new: [Originals.Record]) {
        guard !new.isEmpty else { return }
        records += new
        save()
    }

    func markPutBack(_ id: UUID) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        records[index].putBack = Date()
        save()
    }

    private static var url: URL {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Convertor", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent("originals.json")
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try encoder.encode(records).write(to: Self.url, options: .atomic)
        } catch {
            Log.write("Could not save the record of moved originals: \(error.localizedDescription)")
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        records = (try? decoder.decode([Originals.Record].self, from: data)) ?? []
    }
}

// MARK: - Checking, moving, putting back

extension ConversionQueue {
    var isCheckingOriginals: Bool { originalsCheck != nil }

    /// Plays the new files through, one after another (they share the Media Engine with conversions).
    func checkNewFiles(_ picked: [Job]) {
        guard originalsCheck == nil else { return }
        originalsCheck = Task {
            for job in picked {
                guard !Task.isCancelled else { break }
                guard let expected = job.expected, job.state == .done else { continue }
                let url = job.output
                job.checkProgress = 0
                do {
                    try await OutputCheck.streams(url, expected: expected)
                    let seconds = try await OutputCheck.playThrough(url, expected: expected) { fraction, _, _ in
                        Task { @MainActor in job.checkProgress = fraction }
                    }
                    job.newFileWhenChecked = Originals.Stamp.of(url)
                    job.checkFailure = nil
                    Log.write(String(format: "Checked: %@ plays through (%.0f s)", url.path, seconds))
                } catch is CancellationError {
                    job.checkProgress = nil
                    break
                } catch {
                    if case ConverterError.verificationFailed(let why) = error {
                        job.checkFailure = why
                    } else {
                        job.checkFailure = error.localizedDescription
                    }
                    Log.write("Check failed: \(url.path) — \(job.checkFailure ?? "")")
                }
                job.checkProgress = nil
                checksFinished += 1
                save()
            }
            originalsCheck = nil
            checksFinished += 1
        }
    }

    func stopChecking() {
        originalsCheck?.cancel()
    }

    /// Moves the originals of `picked` into Convertor Originals. Every rule is checked again just before
    /// each move, so nothing that changed in the meantime goes. Returns a sentence for the person.
    func moveOriginals(of picked: [Job]) async -> String {
        let work = picked.map { (id: $0.id, candidate: $0.removalCandidate) }
        let results = await Task.detached(priority: .userInitiated) {
            work.map { item -> (id: UUID, result: Result<Originals.Record, Error>) in
                guard Originals.verdict(for: item.candidate) == .ready else {
                    let name = item.candidate.original.lastPathComponent
                    return (item.id, .failure(OriginalsProblem("\(name) was not moved: it no longer passes every check.")))
                }
                return (item.id, Result { try Originals.move(item.candidate.original, newFile: item.candidate.newFile) })
            }
        }.value

        var moved: [Originals.Record] = []
        var problems: [String] = []
        for (id, result) in results {
            switch result {
            case .success(let record):
                moved.append(record)
                jobs.first(where: { $0.id == id })?.originalMovedTo = record.movedTo
                Log.write("Moved original: \(record.original) → \(record.movedTo)")
            case .failure(let error):
                problems.append(error.localizedDescription)
                Log.write("Original not moved: \(error.localizedDescription)")
            }
        }
        originals.add(moved)
        save()

        let bytes = moved.reduce(Int64(0)) { $0 + $1.bytes }
        var text = "Moved \(moved.count) original\(moved.count == 1 ? "" : "s") (\(Self.size(bytes))) to \(Originals.folderName)."
        if !moved.isEmpty { text += " Delete that folder in Finder when you're happy with the new files." }
        if !problems.isEmpty { text += "\n\n" + problems.prefix(8).joined(separator: "\n") }
        if problems.count > 8 { text += "\n…and \(problems.count - 8) more (see the log)." }
        return text
    }

    /// Returns originals to where they were. Returns a sentence for the person.
    func putBack(_ records: [Originals.Record]) async -> String {
        let results = await Task.detached(priority: .userInitiated) {
            records.map { record in (record, Result { try Originals.putBack(record) }) }
        }.value
        var count = 0
        var problems: [String] = []
        for (record, result) in results {
            switch result {
            case .success:
                count += 1
                originals.markPutBack(record.id)
                for job in jobs where job.originalMovedTo == record.movedTo { job.originalMovedTo = nil }
                Log.write("Put back original: \(record.original)")
            case .failure(let error):
                problems.append(error.localizedDescription)
                Log.write("Could not put back: \(error.localizedDescription)")
            }
        }
        save()
        var text = "Put back \(count) original\(count == 1 ? "" : "s")."
        if !problems.isEmpty { text += "\n\n" + problems.prefix(8).joined(separator: "\n") }
        return text
    }

    nonisolated static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

struct OriginalsProblem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Opens Review Originals when the "Review Originals" button on the "finished" banner is clicked.
final class NotificationHandler: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationHandler()
    weak var queue: ConversionQueue?

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let isReview = response.notification.request.content.categoryIdentifier == Notifier.reviewCategory
            && (response.actionIdentifier == Notifier.reviewAction
                || response.actionIdentifier == UNNotificationDefaultActionIdentifier)
        if isReview {
            Task { @MainActor in
                NSApp.activate()
                self.queue?.wantsOriginalsReview = true
            }
        }
        completionHandler()
    }
}

// MARK: - The window

struct OriginalsReviewView: View {
    @Environment(ConversionQueue.self) private var queue
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow

    enum Tab { case review, moved }

    struct Row: Identifiable {
        let job: Job
        let verdict: Originals.Verdict
        let originalBytes: Int64?
        let newBytes: Int64?
        var id: UUID { job.id }
    }

    @State private var tab: Tab = .review
    @State private var rows: [Row] = []
    @State private var picked: Set<UUID> = []
    @State private var confirmingMove = false
    @State private var confirmingPutBackAll = false
    @State private var isBusy = false
    @State private var result: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Review Originals").font(.title2.weight(.semibold))
                Spacer()
                Button { HelpBook.open(.originals) { openWindow(id: "help") } } label: { Image(systemName: "questionmark.circle") }
                    .buttonStyle(.borderless)
                    .help("Help on removing originals")
            }
            Picker("Show", selection: $tab) {
                Text("To Review").tag(Tab.review)
                Text("Moved (\(queue.originals.inFolder.count))").tag(Tab.moved)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch tab {
            case .review: review
            case .moved: moved
            }
        }
        .padding(20)
        .frame(width: 760, height: 600)
        .onAppear(perform: refresh)
        .onChange(of: queue.checksFinished) { refresh() }
        .alert("Done", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
            Button("OK") { result = nil }
        } message: {
            Text(result ?? "")
        }
    }

    // MARK: To Review

    private var ready: [Row] { rows.filter { $0.verdict == .ready } }
    private var unchecked: [Row] { rows.filter { $0.verdict == .needsCheck } }
    private var kept: [Row] { rows.filter { if case .keep = $0.verdict { true } else { false } } }
    private var pickedRows: [Row] { ready.filter { picked.contains($0.id) } }
    private var pickedBytes: Int64 { pickedRows.reduce(0) { $0 + ($1.originalBytes ?? 0) } }

    private var summary: String {
        if rows.isEmpty { return "No converted files to review. Converted files appear here until you clear them from the queue." }
        let readyBytes = ready.reduce(Int64(0)) { $0 + ($1.originalBytes ?? 0) }
        var parts = ["\(ready.count) original\(ready.count == 1 ? "" : "s") can be moved (\(ConversionQueue.size(readyBytes)))"]
        if !unchecked.isEmpty { parts.append("\(unchecked.count) need\(unchecked.count == 1 ? "s" : "") checking") }
        if !kept.isEmpty { parts.append("\(kept.count) stay\(kept.count == 1 ? "s" : "")") }
        return parts.joined(separator: " · ") + "."
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(summary).font(.callout).foregroundStyle(.secondary)
            List(rows) { row in
                ReviewRow(row: row, isPicked: Binding(
                    get: { picked.contains(row.id) },
                    set: { if $0 { picked.insert(row.id) } else { picked.remove(row.id) } }))
            }
            .listStyle(.inset)
            Text("Originals go into a “\(Originals.folderName)” folder on the same drive. Nothing is deleted: you delete that folder in Finder when you're happy with the new files, and until then Put Back returns them.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if queue.isCheckingOriginals {
                    ProgressView().controlSize(.small)
                    Button("Stop Checking") { queue.stopChecking() }
                } else if !unchecked.isEmpty {
                    Button("Check \(unchecked.count) File\(unchecked.count == 1 ? "" : "s")") {
                        queue.checkNewFiles(unchecked.map(\.job))
                    }
                    .help("Plays each new file through once to make sure it is complete")
                }
                Button(picked.count == ready.count && !ready.isEmpty ? "Select None" : "Select All") {
                    picked = picked.count == ready.count ? [] : Set(ready.map(\.id))
                }
                .disabled(ready.isEmpty)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move \(pickedRows.count) Original\(pickedRows.count == 1 ? "" : "s")…") { confirmingMove = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(pickedRows.isEmpty || isBusy)
            }
        }
        .alert("Move \(pickedRows.count) original\(pickedRows.count == 1 ? "" : "s") (\(ConversionQueue.size(pickedBytes)))?",
               isPresented: $confirmingMove) {
            Button("Move") { move() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("They go into “\(Originals.folderName)” on the same drive. Nothing is deleted, and Put Back returns them until you delete that folder.")
        }
    }

    private func refresh() {
        rows = queue.jobs.filter { $0.state == .done && $0.originalMovedTo == nil }.map { job in
            Row(job: job, verdict: Originals.verdict(for: job.removalCandidate),
                originalBytes: Originals.Stamp.of(job.input)?.bytes, newBytes: Originals.Stamp.of(job.output)?.bytes)
        }
        picked = picked.intersection(ready.map(\.id))
    }

    private func move() {
        let jobs = pickedRows.map(\.job)
        isBusy = true
        Task {
            result = await queue.moveOriginals(of: jobs)
            isBusy = false
            picked = []
            refresh()
        }
    }

    // MARK: Moved

    private var moved: some View {
        let records = queue.originals.inFolder
        return VStack(alignment: .leading, spacing: 10) {
            Text(records.isEmpty
                 ? "No originals are waiting in \(Originals.folderName)."
                 : "\(records.count) original\(records.count == 1 ? "" : "s") (\(ConversionQueue.size(records.reduce(0) { $0 + $1.bytes }))) in \(Originals.folderName). Delete the folder in Finder to free the space.")
                .font(.callout).foregroundStyle(.secondary)
            List(records) { record in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(URL(fileURLWithPath: record.original).lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text("From \(URL(fileURLWithPath: record.original).deletingLastPathComponent().path) · \(ConversionQueue.size(record.bytes)) · moved \(record.moved.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Button { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: record.movedTo)]) } label: {
                        Image(systemName: "magnifyingglass.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .help("Show in Finder")
                    Button("Put Back") { putBack([record]) }.disabled(isBusy)
                }
                .padding(.vertical, 2)
            }
            .listStyle(.inset)
            HStack(spacing: 10) {
                ForEach(Array(Set(records.map(\.folder))).sorted(), id: \.self) { folder in
                    Button("Show “\(Originals.folderName)” on \(Self.driveName(folder))") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder)])
                    }
                }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Put Back All…") { confirmingPutBackAll = true }.disabled(records.isEmpty || isBusy)
            }
        }
        .alert("Put back all \(records.count) originals?", isPresented: $confirmingPutBackAll) {
            Button("Put Back") { putBack(records) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each original goes back to the folder it came from. The new files stay where they are.")
        }
    }

    private func putBack(_ records: [Originals.Record]) {
        isBusy = true
        Task {
            result = await queue.putBack(records)
            isBusy = false
            refresh()
        }
    }

    /// "Movies" for /Volumes/Movies/Convertor Originals, "your Mac" for the home folder.
    static func driveName(_ folder: String) -> String {
        let parts = URL(fileURLWithPath: folder).pathComponents
        return parts.count > 2 && parts[1] == "Volumes" ? parts[2] : "this Mac"
    }
}

private struct ReviewRow: View {
    let row: OriginalsReviewView.Row
    @Binding var isPicked: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Toggle("Move this original", isOn: $isPicked)
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(row.verdict != .ready)
            FrameStrip(url: row.job.output, seconds: row.job.expected?.seconds)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.job.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Text("→ \(row.job.output.lastPathComponent)\(sizes)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                status
            }
            Spacer(minLength: 4)
            Button { NSWorkspace.shared.open(row.job.output) } label: { Image(systemName: "play.circle.fill") }
                .buttonStyle(.borderless)
                .help("Play the new file")
            Button { NSWorkspace.shared.activateFileViewerSelecting([row.job.input]) } label: {
                Image(systemName: "magnifyingglass.circle.fill")
            }
            .buttonStyle(.borderless)
            .help("Show the original in Finder")
        }
        .padding(.vertical, 3)
        .opacity(isKept ? 0.6 : 1)
    }

    private var isKept: Bool { if case .keep = row.verdict { true } else { false } }

    private var sizes: String {
        guard let old = row.originalBytes, let new = row.newBytes else { return "" }
        return " · \(ConversionQueue.size(old)) → \(ConversionQueue.size(new))"
    }

    @ViewBuilder private var status: some View {
        if let progress = row.job.checkProgress {
            ProgressView("Playing it through…", value: progress).controlSize(.small).font(.caption)
        } else {
            switch row.verdict {
            case .ready:
                Label("Checked: plays through completely", systemImage: "checkmark.seal.fill")
                    .font(.caption).foregroundStyle(.green)
                if let warning = row.job.warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                if let note = row.job.subtitleNote {
                    Label(note, systemImage: "captions.bubble").font(.caption).foregroundStyle(.secondary)
                }
            case .needsCheck:
                Label("Not checked yet", systemImage: "questionmark.circle").font(.caption).foregroundStyle(.orange)
            case .keep(let why):
                Label(why, systemImage: "lock.fill").font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }
}

/// Start, middle and end of a new file, small, for a quick look.
private struct FrameStrip: View {
    let url: URL
    let seconds: Double?
    @State private var images: [NSImage] = []

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<3, id: \.self) { index in
                Group {
                    if index < images.count {
                        Image(nsImage: images[index]).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Color.secondary.opacity(0.15)
                    }
                }
                .frame(width: 48, height: 27)
                .clipped()
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .task(id: url) { await load() }
    }

    private func load() async {
        guard let seconds, seconds > 0, FileManager.default.fileExists(atPath: url.path) else { return }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 192, height: 108)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        var loaded: [NSImage] = []
        for fraction in [0.1, 0.5, 0.9] {
            guard !Task.isCancelled else { return }
            let time = CMTime(seconds: seconds * fraction, preferredTimescale: 600)
            guard let frame = try? await generator.image(at: time) else { continue }
            loaded.append(NSImage(cgImage: frame.image, size: NSSize(width: frame.image.width, height: frame.image.height)))
        }
        images = loaded
    }
}

import AppKit
import ConverterCore
import SwiftUI

/// The detailed settings behind the "Custom" choice. Remembered between launches, and copied into
/// each file added with it, so changing them later doesn't affect files already in the queue.
struct CustomSettings: Codable, Equatable {
    enum Size: String, Codable, CaseIterable, Identifiable {
        case original, hd720, hd1080, qhd1440, uhd4k, uhd8k
        var id: Self { self }

        var title: String {
            switch self {
            case .original: "Original size"
            case .hd720: "720p (1280×720)"
            case .hd1080: "1080p (1920×1080)"
            case .qhd1440: "1440p (2560×1440)"
            case .uhd4k: "4K (3840×2160)"
            case .uhd8k: "8K (7680×4320)"
            }
        }

        var shortName: String {
            switch self {
            case .original: ""
            case .hd720: "720p"
            case .hd1080: "1080p"
            case .qhd1440: "1440p"
            case .uhd4k: "4K"
            case .uhd8k: "8K"
            }
        }

        /// Output is fit inside this box (up or down), keeping the aspect ratio.
        var box: CGSize? {
            switch self {
            case .original: nil
            case .hd720: CGSize(width: 1280, height: 720)
            case .hd1080: CGSize(width: 1920, height: 1080)
            case .qhd1440: CGSize(width: 2560, height: 1440)
            case .uhd4k: CGSize(width: 3840, height: 2160)
            case .uhd8k: CGSize(width: 7680, height: 4320)
            }
        }
    }

    enum Container: String, Codable, CaseIterable, Identifiable {
        case mov, mp4
        var id: Self { self }
    }

    var size: Size = .uhd4k
    var quality: Double = 0.65
    var container: Container = .mov
    var audio: AudioMode = .keep
    var subtitles = true
    /// Optional so settings saved before these options existed still load.
    var cropBars: Bool?
    var decomb: DeinterlaceMode?
    /// 0 = off, else Apple's noise filter strength.
    var denoiseStrength: Double?
    /// AAC kbit/s when audio is encoded.
    var audioKbps: Int?
    var rate: RateControl?
    var videoKbps: Int?

    var rateControl: RateControl {
        get { rate ?? .quality }
        set { rate = newValue }
    }
    var videoBitrate: Int {
        get { videoKbps ?? 20_000 }
        set { videoKbps = newValue }
    }
    var deinterlace: DeinterlaceMode {
        get { decomb ?? .auto }
        set { decomb = newValue }
    }
    var denoise: Double {
        get { denoiseStrength ?? 0 }
        set { denoiseStrength = newValue }
    }
    var audioBitrate: Int {
        get { audioKbps ?? 256 }
        set { audioKbps = newValue }
    }
    var removesBlackBars: Bool {
        get { cropBars ?? true }
        set { cropBars = newValue }
    }
    /// nil writes the result next to the original.
    var outputFolder: String?

    /// With the defaults written out, to compare settings: an option never touched equals its default.
    var filledIn: CustomSettings {
        var copy = self
        copy.rateControl = rateControl
        copy.videoBitrate = videoBitrate
        copy.deinterlace = deinterlace
        copy.denoise = denoise
        copy.audioBitrate = audioBitrate
        copy.removesBlackBars = removesBlackBars
        return copy
    }

    /// Goes into the file name, e.g. "Film (1080p HEVC).mp4".
    var fileSuffix: String { size == .original ? "HEVC" : "\(size.shortName) HEVC" }

    var summary: String {
        let rateText = switch rateControl {
        case .quality: "quality \(Int((quality * 100).rounded()))"
        case .variable: "VBR \(videoBitrate) kbit/s"
        case .constant: "CBR \(videoBitrate) kbit/s"
        }
        var parts = [size.title, rateText, ".\(container.rawValue)"]
        switch audio {
        case .keep: parts.append("audio kept")
        case .aacStereo: parts.append("stereo AAC \(audioBitrate)k")
        case .none: parts.append("no audio")
        }
        parts.append(subtitles ? "subtitles" : "no subtitles")
        if !removesBlackBars { parts.append("black bars kept") }
        if denoise > 0 { parts.append("de-noise") }
        if deinterlace == .always { parts.append("de-comb") }
        if let outputFolder { parts.append("→ \(URL(fileURLWithPath: outputFolder).lastPathComponent)") }
        return parts.joined(separator: " · ")
    }

    private static let key = "customSettings"

    static var current: CustomSettings {
        get {
            guard let data = UserDefaults.standard.data(forKey: key),
                  let settings = try? JSONDecoder().decode(CustomSettings.self, from: data) else { return CustomSettings() }
            return settings
        }
        set {
            UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key)
        }
    }
}

struct CustomSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var settings = CustomSettings.current
    @State private var showsAudioInfo = false
    @State private var presets = CustomPresets.shared
    /// The saved preset the settings on screen came from.
    @State private var presetName: String? = CustomPresets.shared.saved[CustomPresets.shared.name] == nil
        ? nil : CustomPresets.shared.name
    @State private var isNaming = false
    @State private var isDeleting = false
    @State private var newName = ""

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section { presetRow }
                Picker("Size", selection: $settings.size) {
                    ForEach(CustomSettings.Size.allCases) { Text($0.title).tag($0) }
                }
                Picker("Rate control", selection: $settings.rateControl) {
                    Text("Constant quality").tag(RateControl.quality)
                    Text("Variable bit rate (VBR)").tag(RateControl.variable)
                    Text("Constant bit rate (CBR)").tag(RateControl.constant)
                }
                if settings.rateControl != .quality {
                    LabeledContent("Video bit rate") {
                        HStack {
                            TextField("kbit/s", value: $settings.videoBitrate, format: .number)
                                .multilineTextAlignment(.trailing)
                                .frame(width: 90)
                            Text("kbit/s").foregroundStyle(.secondary)
                            Spacer()
                            Text(Self.bitrateHint(settings.size)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } else {
                LabeledContent("Quality") {
                    HStack {
                        Slider(value: $settings.quality, in: 0.3...1.0, step: 0.05) {
                            EmptyView()
                        } minimumValueLabel: {
                            Text("Smaller").font(.caption)
                        } maximumValueLabel: {
                            Text("Better").font(.caption)
                        }
                        Text("\(Int((settings.quality * 100).rounded()))").monospacedDigit().frame(width: 28)
                    }
                }
                if settings.quality > 0.9 {
                    Text("Above 90 files get much bigger for a difference that's hard to see.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                }
                Picker("File type", selection: $settings.container) {
                    Text(".mov (QuickTime)").tag(CustomSettings.Container.mov)
                    Text(".mp4").tag(CustomSettings.Container.mp4)
                }
                HStack {
                    Picker("Audio", selection: $settings.audio) {
                        Text("Keep all tracks as they are").tag(AudioMode.keep)
                        Text("Stereo AAC").tag(AudioMode.aacStereo)
                        Text("No audio").tag(AudioMode.none)
                    }
                    Button {
                        showsAudioInfo.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("How Convertor handles incoming audio")
                    .popover(isPresented: $showsAudioInfo, arrowEdge: .trailing) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Audio").font(.headline)
                            Text(AudioInfo.text).fixedSize(horizontal: false, vertical: true)
                            Button("More in Help") { HelpBook.open(.audio) { openWindow(id: "help") } }
                                .buttonStyle(.link)
                        }
                        .padding()
                        .frame(width: 360)
                    }
                }
                if settings.audio != .none {
                    Picker("Audio bit rate", selection: $settings.audioBitrate) {
                        ForEach([96, 128, 160, 192, 256, 320, 384, 512, 640], id: \.self) { Text("\($0) kbit/s").tag($0) }
                    }
                    .help("Used for stereo AAC: the Stereo AAC setting, and stereo tracks that can't be copied. Surround tracks that are encoded keep their channels and get 96 kbit/s per channel, up to 640 (5.1: 576).")
                }
                Picker("De-comb (interlaced video)", selection: $settings.deinterlace) {
                    Text("Off").tag(DeinterlaceMode.off)
                    Text("Auto (interlaced files only)").tag(DeinterlaceMode.auto)
                    Text("Always").tag(DeinterlaceMode.always)
                }
                Picker("De-noise", selection: $settings.denoise) {
                    Text("Off").tag(0.0)
                    Text("Light").tag(0.25)
                    Text("Medium").tag(0.5)
                    Text("Strong").tag(0.8)
                }
                Toggle("Keep subtitles", isOn: $settings.subtitles)
                Toggle("Remove black bars", isOn: $settings.removesBlackBars)
                LabeledContent("Save to") {
                    HStack {
                        Text(settings.outputFolder.map { URL(fileURLWithPath: $0).lastPathComponent }
                             ?? "Next to the original")
                            .foregroundStyle(.secondary)
                        Spacer()
                        if settings.outputFolder != nil {
                            Button("Reset") { settings.outputFolder = nil }
                        }
                        Button("Choose…") { chooseFolder() }
                    }
                }
                .help("Folders you drop are recreated inside this folder. Files you drop by themselves go straight into it.")
            }
            .formStyle(.grouped)

            HStack {
                HelpLink { HelpBook.open(.custom) { openWindow(id: "help") } }
                    .help("Every Custom option explained")
                Text("Upscaler and encoder come from Settings (⌘,).").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use These Settings") {
                    presets.use(settings, name: presetName)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 540, height: 700)
        .alert("Save as Preset", isPresented: $isNaming) {
            TextField("Name", text: $newName)
            Button("Save") {
                if let name = presets.save(settings, as: newName) { presetName = name }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("A preset that already has this name is replaced.")
        }
        .confirmationDialog("Delete the preset “\(presetName ?? "")”?", isPresented: $isDeleting) {
            Button("Delete", role: .destructive) {
                if let presetName { presets.remove(presetName) }
                presetName = nil
            }
        } message: {
            Text("Files already in the queue keep its settings.")
        }
    }

    /// The user's own presets: pick one to load it, save what's on screen, or delete.
    private var presetRow: some View {
        LabeledContent("Your presets") {
            HStack {
                Picker("Your presets", selection: Binding(get: { presetName }, set: { load($0) })) {
                    Text(presets.saved.all.isEmpty ? "None yet" : "None").tag(String?.none)
                    ForEach(presets.saved.names, id: \.self) { name in
                        Text(name == presetName && !presets.matches(name, settings) ? "\(name) (changed)" : name)
                            .tag(String?.some(name))
                    }
                }
                .labelsHidden()
                .disabled(presets.saved.all.isEmpty)
                Button("Save As…") {
                    newName = presetName ?? ""
                    isNaming = true
                }
                .help("Save the settings below under a name")
                Button("Delete…") { isDeleting = true }.disabled(presetName == nil)
            }
        }
    }

    private func load(_ name: String?) {
        if let saved = presets.saved[name] { settings = saved }
        presetName = name
    }

    /// Typical HEVC rates for good-looking film at each size.
    private static func bitrateHint(_ size: CustomSettings.Size) -> String {
        switch size {
        case .hd720: "typical 2,000–4,000"
        case .hd1080, .original: "typical 4,000–8,000 (1080p)"
        case .qhd1440: "typical 8,000–12,000"
        case .uhd4k: "typical 15,000–25,000"
        case .uhd8k: "typical 50,000–80,000"
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        if panel.runModal() == .OK, let url = panel.url { settings.outputFolder = url.path }
    }
}

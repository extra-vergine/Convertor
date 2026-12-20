import AppKit
import ConverterCore
import SwiftUI

/// The hardware choices from the Settings window, captured when a file is added.
struct EngineSettings {
    var encoder: EncoderKind
    var scaler: ScalerKind

    static let encoderKey = "encoder"
    static let scalerKey = "scaler"

    static var current: EngineSettings {
        let defaults = UserDefaults.standard
        return EngineSettings(
            encoder: EncoderKind(rawValue: defaults.string(forKey: encoderKey) ?? "") ?? .mediaEngine,
            scaler: ScalerKind(rawValue: defaults.string(forKey: scalerKey) ?? "") ?? .hardware)
    }

    func shortDescription(upscaled: Bool) -> String {
        let encoderName = encoder == .mediaEngine ? "Media Engine" : "CPU encoder"
        guard upscaled else { return encoderName }
        return "\(scaler.displayName) + \(encoderName)"
    }
}

extension ScalerKind {
    var displayName: String {
        switch self {
        case .lanczos: "GPU"
        case .hardware: "Scaler hardware"
        case .ml: "ML (Neural Engine)"
        case .none: "None"
        }
    }
}

/// Light, Dark, or follow System Settings.
enum Appearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: Self { self }
    static let key = "appearance"

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    @MainActor static func apply(_ appearance: Appearance? = nil) {
        let choice = appearance ?? Appearance(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .system
        NSApp.appearance = switch choice {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

struct SettingsView: View {
    @AppStorage(EngineSettings.encoderKey) private var encoder: EncoderKind = .mediaEngine
    @AppStorage(EngineSettings.scalerKey) private var scaler: ScalerKind = .hardware
    @AppStorage(Appearance.key) private var appearance: Appearance = .system
    @AppStorage(OriginalsSettings.key) private var offersOriginalsReview = false

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .onChange(of: appearance) { _, new in Appearance.apply(new) }
            }

            Section {
                Picker("Encode with", selection: $encoder) {
                    Text("Media Engine").tag(EncoderKind.mediaEngine)
                    Text("CPU (software)").tag(EncoderKind.cpu)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text("The Media Engine is many times faster and barely uses power. The CPU encoder is here for comparison.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Picker("Upscale with", selection: $scaler) {
                    Text("Scaler hardware – Fastest (recommended)").tag(ScalerKind.hardware)
                    Text("GPU (Lanczos) – Fast, can look slightly crisper").tag(ScalerKind.lanczos)
                    Text("ML super resolution – Slowest, for low-resolution sources").tag(ScalerKind.ml)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text("Scaler hardware leaves the GPU idle and is the best choice for big batches. ML invents detail but runs at about 1–2 fps and accepts at most 1080p input. Used by the 4K, 8K and Custom sizes; changes apply to files you add next.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                Toggle("Offer to move originals aside after converting", isOn: $offersOriginalsReview)
            } footer: {
                Text("Each new file is also played through once to check it, which adds a little time. When a batch is done, Review Originals moves the originals of checked files into a “Convertor Originals” folder on the same drive. Nothing is deleted until you delete that folder yourself.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize()
    }
}

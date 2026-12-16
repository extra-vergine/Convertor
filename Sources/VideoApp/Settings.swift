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
            scaler: ScalerKind(rawValue: defaults.string(forKey: scalerKey) ?? "") ?? .lanczos)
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

struct SettingsView: View {
    @AppStorage(EngineSettings.encoderKey) private var encoder: EncoderKind = .mediaEngine
    @AppStorage(EngineSettings.scalerKey) private var scaler: ScalerKind = .lanczos

    var body: some View {
        Form {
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
                    Text("GPU (Lanczos)").tag(ScalerKind.lanczos)
                    Text("Scaler hardware (GPU stays idle)").tag(ScalerKind.hardware)
                    Text("ML super resolution (very slow)").tag(ScalerKind.ml)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text("Used by the 4K preset. Decoding always runs on the Media Engine. Changes apply to files you add next.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize()
    }
}

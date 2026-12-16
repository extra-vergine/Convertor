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
        case .hardware: "Scaler"
        case .ml: "ML (Neural Engine)"
        case .none: "None"
        }
    }
}

struct SettingsView: View {
    @AppStorage(EngineSettings.encoderKey) private var encoder: EncoderKind = .mediaEngine
    @AppStorage(EngineSettings.scalerKey) private var scaler: ScalerKind = .hardware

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
                    Text("Scaler – Fastest").tag(ScalerKind.hardware)
                    Text("GPU – Fast").tag(ScalerKind.lanczos)
                    Text("ML – Slowest").tag(ScalerKind.ml)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text("Scaler (recommended) uses the dedicated scaler hardware and leaves the GPU idle. GPU uses Lanczos and can look a touch sharper. ML invents detail but runs at about 1–2 fps. Used by the 4K, 8K and Custom sizes; changes apply to files you add next.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize()
    }
}

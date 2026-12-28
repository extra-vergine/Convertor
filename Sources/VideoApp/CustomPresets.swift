import ConverterCore
import Foundation
import Observation

/// Custom settings the user saved under a name. Remembered between launches.
@MainActor @Observable
final class CustomPresets {
    static let shared = CustomPresets()

    private static let presetsKey = "customPresets"
    private static let nameKey = "customPresetName"

    private(set) var saved: NamedPresets<CustomSettings>
    /// The preset the current Custom settings came from; they may have been changed since.
    private(set) var name: String?

    private init() {
        let defaults = UserDefaults.standard
        saved = defaults.data(forKey: Self.presetsKey)
            .flatMap { try? JSONDecoder().decode(NamedPresets<CustomSettings>.self, from: $0) } ?? NamedPresets()
        name = defaults.string(forKey: Self.nameKey)
    }

    /// The name of the preset in use, or nil if the current Custom settings aren't (or no longer) a saved preset.
    var activeName: String? { matches(name, CustomSettings.current) ? name : nil }

    func matches(_ name: String?, _ settings: CustomSettings) -> Bool {
        saved[name]?.filledIn == settings.filledIn
    }

    /// Makes `settings` the current Custom settings.
    func use(_ settings: CustomSettings, name: String?) {
        CustomSettings.current = settings
        self.name = name
        UserDefaults.standard.set(name, forKey: Self.nameKey)
    }

    func use(_ name: String) {
        if let settings = saved[name] { use(settings, name: name) }
    }

    /// Returns the name as saved, or nil if it's blank.
    func save(_ settings: CustomSettings, as name: String) -> String? {
        let name = saved.save(settings, as: name)
        store()
        return name
    }

    func remove(_ name: String) {
        saved.remove(name)
        store()
    }

    private func store() {
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(saved), forKey: Self.presetsKey)
        } catch {
            Log.write("Could not save the presets: \(error.localizedDescription)")
        }
    }
}

/// How one file is converted: a fixed preset, or Custom with its settings and the name they were saved under.
struct PresetChoice: Equatable {
    let preset: Preset
    /// The Custom settings, copied, so changing or deleting a preset doesn't affect files in the queue.
    /// nil for the fixed presets.
    let custom: CustomSettings?
    /// nil unless the settings are one of the user's presets.
    let name: String?

    init(_ preset: Preset, custom: CustomSettings? = nil, name: String? = nil) {
        self.preset = preset
        self.custom = preset == .custom ? (custom ?? CustomSettings.current) : nil
        self.name = preset == .custom ? name : nil
    }

    var title: String { name ?? preset.title }

    var outputExtension: String { preset == .audio ? "m4a" : custom?.container.rawValue ?? "mov" }

    /// "Film (4K HEVC)": always the same, so a re-run finds an earlier result and skips the file.
    func defaultOutputName(for input: URL) -> String {
        "\(input.deletingPathExtension().lastPathComponent) (\(custom?.fileSuffix ?? preset.fileSuffix))"
    }

    /// Everything a file can be changed to: its own choice first, then the fixed presets, the current
    /// Custom settings and the saved ones.
    @MainActor static func all(startingWith own: PresetChoice) -> [PresetChoice] {
        let presets = CustomPresets.shared
        let others = Preset.allCases.map { PresetChoice($0, name: $0 == .custom ? presets.activeName : nil) }
            + presets.saved.all.map { PresetChoice(.custom, custom: $0.settings, name: $0.name) }
        var choices = [own]
        for other in others where !choices.contains(other) { choices.append(other) }
        return choices
    }
}

import Foundation

/// The user's own presets: settings saved under a name, sorted by name. Names are unique, ignoring case.
public struct NamedPresets<Settings: Codable & Equatable>: Codable, Equatable {
    public struct Preset: Codable, Equatable, Identifiable {
        public var name: String
        public var settings: Settings
        public var id: String { name }
    }

    public private(set) var all: [Preset] = []

    public init() {}

    public var names: [String] { all.map(\.name) }

    public subscript(name: String?) -> Settings? {
        guard let index = index(of: name) else { return nil }
        return all[index].settings
    }

    /// Saves under `name`, replacing a preset that already has it. Returns the name as saved, or nil if blank.
    @discardableResult
    public mutating func save(_ settings: Settings, as name: String) -> String? {
        let name = Self.clean(name)
        guard !name.isEmpty else { return nil }
        if let index = index(of: name) { all.remove(at: index) }
        all.append(Preset(name: name, settings: settings))
        all.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return name
    }

    public mutating func remove(_ name: String) {
        if let index = index(of: name) { all.remove(at: index) }
    }

    private func index(of name: String?) -> Int? {
        guard let name = name.map(Self.clean) else { return nil }
        return all.firstIndex { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    private static func clean(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
}

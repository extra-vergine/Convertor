import Foundation
import Testing
@testable import ConverterCore

@Suite struct NamedPresetsTests {
    @Test func savesSortedByName() {
        var presets = NamedPresets<Int>()
        presets.save(1, as: "TV")
        presets.save(2, as: "  iPad ")
        #expect(presets.names == ["iPad", "TV"])
        #expect(presets["iPad"] == 2)
        #expect(presets[nil] == nil)
    }

    @Test func theSameNameReplaces() {
        var presets = NamedPresets<Int>()
        presets.save(1, as: "Small")
        #expect(presets.save(2, as: "small") == "small")
        #expect(presets.names == ["small"])
        #expect(presets["SMALL"] == 2)
    }

    @Test func blankNamesAreRefused() {
        var presets = NamedPresets<Int>()
        #expect(presets.save(1, as: " \n") == nil)
        #expect(presets.all.isEmpty)
    }

    @Test func removes() {
        var presets = NamedPresets<Int>()
        presets.save(1, as: "Old films")
        presets.remove("Old films")
        #expect(presets.all.isEmpty)
    }

    @Test func survivesSaving() throws {
        var presets = NamedPresets<Int>()
        presets.save(1, as: "Grün")
        let data = try JSONEncoder().encode(presets)
        #expect(try JSONDecoder().decode(NamedPresets<Int>.self, from: data) == presets)
    }
}

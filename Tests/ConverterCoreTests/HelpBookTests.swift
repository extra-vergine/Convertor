import Foundation
import Testing

/// Checks the Help Book in Support/Convertor.help: the app finds it, its links work, and the topics the app
/// opens (HelpBook.Topic in HelpView.swift) exist. Help Viewer fails silently, so these catch mistakes early.
@Suite struct HelpBookTests {
    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    static let book = repo.appendingPathComponent("Support/Convertor.help")
    static let pages = book.appendingPathComponent("Contents/Resources/en.lproj")

    static func plist(_ url: URL) throws -> [String: Any] {
        try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any] ?? [:]
    }

    static func htmlFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: pages, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "html" }
    }

    static func matches(_ pattern: String, in text: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: pattern)
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    @Test func appAndBookAgreeOnTheName() throws {
        let app = try Self.plist(Self.repo.appendingPathComponent("Support/Info.plist"))
        let help = try Self.plist(Self.book.appendingPathComponent("Contents/Info.plist"))
        #expect(app["CFBundleHelpBookFolder"] as? String == "Convertor.help")
        let title = try #require(help["HPDBookTitle"] as? String)
        #expect(app["CFBundleHelpBookName"] as? String == title)
        let access = try #require(help["HPDBookAccessPath"] as? String)
        let accessPage = try String(contentsOf: Self.pages.appendingPathComponent(access), encoding: .utf8)
        #expect(accessPage.contains("<meta name=\"AppleTitle\" content=\"\(title)\""))
        let icon = try #require(help["HPDBookIconPath"] as? String)
        #expect(FileManager.default.fileExists(atPath: Self.book.appendingPathComponent("Contents/Resources/\(icon)").path))
    }

    @Test func everyLinkAndAnchorExists() throws {
        let files = try Self.htmlFiles()
        var anchors: [String: Set<String>] = [:]
        var all: [String] = []
        for file in files {
            let names = Self.matches(#"<a name="([^"]+)""#, in: try String(contentsOf: file, encoding: .utf8))
            anchors[file.lastPathComponent] = Set(names)
            all += names
        }
        // help:anchor looks anchors up across the whole book, so each must be unique.
        #expect(Set(all).count == all.count, "duplicate anchors")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for link in Self.matches(#"(?:href|src)="([^"]+)""#, in: text) where !link.contains(":") {
                let parts = link.split(separator: "#", omittingEmptySubsequences: false).map(String.init)
                let page = parts[0].isEmpty ? file.lastPathComponent : parts[0]
                let target = Self.pages.appendingPathComponent(page).standardizedFileURL
                #expect(FileManager.default.fileExists(atPath: target.path), "\(file.lastPathComponent): \(link)")
                if parts.count > 1 {
                    #expect(anchors[page]?.contains(parts[1]) == true, "\(file.lastPathComponent): \(link)")
                }
            }
        }
    }

    /// The anchors HelpBook.Topic opens from the app.
    @Test func topicsTheAppOpensExist() throws {
        var all = Set<String>()
        for file in try Self.htmlFiles() {
            all.formUnion(Self.matches(#"<a name="([^"]+)""#, in: try String(contentsOf: file, encoding: .utf8)))
        }
        for topic in ["home", "custom", "audio", "filetypes", "originals", "troubleshooting"] {
            #expect(all.contains(topic), "missing anchor \(topic)")
        }
    }
}

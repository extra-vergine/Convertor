import Foundation
import Testing
@testable import ConverterCore

/// A film on a drive that isn't connected is waited for; one that was moved or renamed is not.
@Suite struct DriveTests {
    let film = URL(fileURLWithPath: "/Volumes/Movies/Films/Alien.mkv")

    @Test func namesTheDrive() {
        #expect(Drive.name(of: film) == "Movies")
        #expect(Drive.name(of: URL(fileURLWithPath: "/Volumes/Movies")) == "Movies")
        #expect(Drive.name(of: URL(fileURLWithPath: "/Users/rene/Movies/Alien.mkv")) == nil)
    }

    @Test func onlyAMissingDriveIsWaitedFor() {
        #expect(Drive.disconnected(for: film, isMounted: { _ in false }) == "Movies")
        #expect(Drive.disconnected(for: film, isMounted: { $0 == "/Volumes/Movies" }) == nil)
        // The Mac's own disk is always there.
        #expect(Drive.disconnected(for: URL(fileURLWithPath: "/Users/rene/Alien.mkv"), isMounted: { _ in false }) == nil)
    }

    @Test func aLeftoverFolderIsNotADrive() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DriveTests-\(UUID().uuidString)")
        let leftover = folder.appendingPathComponent("Movies"), link = folder.appendingPathComponent("Macintosh HD")
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/"))
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!Drive.isMounted(leftover.path))
        #expect(!Drive.isMounted(folder.appendingPathComponent("Gone").path))
        #expect(Drive.isMounted(link.path))
        #expect(Drive.isMounted("/dev")) // a separate file system on every Mac
    }
}

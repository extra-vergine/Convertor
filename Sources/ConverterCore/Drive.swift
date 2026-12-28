import Foundation

/// Tells "the drive isn't connected" (wait for it) from "the file was moved, renamed or deleted" (it won't come back).
public enum Drive {
    /// "Movies" for /Volumes/Movies/Films/Alien.mkv; nil for the Mac's own disk.
    public static func name(of url: URL) -> String? {
        let components = url.pathComponents
        return components.count > 2 && components[1] == "Volumes" ? components[2] : nil
    }

    /// The name of the external drive or network share `url` is on, if it isn't connected now. nil if it is
    /// connected, or if `url` is on the Mac's own disk.
    public static func disconnected(for url: URL, isMounted: (String) -> Bool = Self.isMounted) -> String? {
        guard let name = name(of: url), !isMounted("/Volumes/\(name)") else { return nil }
        return name
    }

    /// True if a drive is mounted at `path`. An empty folder left behind in /Volumes after a drive was pulled
    /// out doesn't count: it is on the same disk as /Volumes itself.
    public static func isMounted(_ path: String) -> Bool {
        var link = stat(), target = stat(), parent = stat()
        guard lstat(path, &link) == 0, stat(path, &target) == 0 else { return false }
        // The Mac's own disk is in /Volumes as a link to "/".
        if link.st_mode & S_IFMT == S_IFLNK { return true }
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
        guard stat(folder, &parent) == 0 else { return false }
        return target.st_dev != parent.st_dev
    }
}

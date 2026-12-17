import SwiftUI
import AppKit
import CoreText

/// Convertor's own About window (Convertor › About Convertor), the same as in René's Vector and Inspector apps,
/// replacing the standard About panel: René's artwork, "Convertor" set in the Space Age display font, the version, and the copyright.
@MainActor
enum AboutWindow {
    private static var window: NSWindow?

    static func show() {
        if let window {
            present(window)
            return
        }
        let host = NSHostingController(rootView: AboutView())
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        window.title = "About Convertor"
        self.window = window
        // SwiftUI gives the window its final height only once it is on screen (about 10 ms later),
        // so it is centred again whenever its size changes. The user can't resize it.
        NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { centerOnScreen(window) }
        }
        present(window)
    }

    /// Shows the window centred, transparent until its size has settled, so it never appears off-centre first.
    private static func present(_ window: NSWindow) {
        centerOnScreen(window)
        window.alphaValue = 0
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            centerOnScreen(window)
            window.alphaValue = 1
        }
    }
}

extension AboutWindow {
    /// Exactly in the middle of the screen the user is working on (NSWindow.center() puts a window
    /// a bit above the middle, and only before its SwiftUI content has its final size).
    @MainActor static func centerOnScreen(_ window: NSWindow) {
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main ?? window.screen else { return }
        let area = screen.visibleFrame
        let frame = window.frame
        window.setFrameOrigin(NSPoint(x: (area.midX - frame.width / 2).rounded(),
                                      y: (area.midY - frame.height / 2).rounded()))
    }
}

/// The app's version, as in the About box: "1.0 (12)", or "1.0" without a build number.
enum AppVersion {
    static var text: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }
}

private struct AboutView: View {
    private let artwork = AboutArtwork.image
    private let width: CGFloat = 320

    private var version: String { "Version " + AppVersion.text }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let artwork {
                    Image(nsImage: artwork)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fill)
                } else {
                    // Slot for the artwork if the image is missing from the bundle.
                    Rectangle()
                        .fill(.quaternary)
                        .overlay(Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary))
                }
            }
            .frame(width: width, height: width * AboutArtwork.aspect)
            .clipped()
            // Convertor's emblem, sitting on the lower edge of the artwork.
            .overlay(alignment: .bottom) {
                Image(systemName: "video.badge.waveform")
                    .font(.system(size: 30, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(.black.opacity(0.55)))
                    .overlay(Circle().strokeBorder(.white.opacity(0.85), lineWidth: 2))
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                    .offset(y: 32)
            }
            .zIndex(1)

            VStack(spacing: 6) {
                Text("Convertor")
                    .font(SpaceAgeFont.font(size: 34))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .tracking(SpaceAgeFont.isAvailable ? 0 : 6)
                    .padding(.top, 44)
                Text(version)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                CompanyMark()
                    .padding(.top, 14)
                    .padding(.bottom, 20)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(width: width)
        .ignoresSafeArea()
    }
}

/// René's company: the Capricorn goat, the name in Space Age, "Designed in Switzerland".
/// Used in the About box and in Help.
struct CompanyMark: View {
    var body: some View {
        VStack(spacing: 5) {
            if let logo = Company.logo {
                Image(nsImage: logo)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 40)
                    .foregroundStyle(.primary)
            }
            Text(Company.name.uppercased())
                .font(SpaceAgeFont.font(size: 15))
                .tracking(SpaceAgeFont.isAvailable ? 1.5 : 3)
            // As on René's Capricorn labs artwork: every line in Space Age.
            Text("DESIGNED IN SWITZERLAND")
                .font(SpaceAgeFont.font(size: 8.5))
                .tracking(SpaceAgeFont.isAvailable ? 0.5 : 1.5)
            Text("BY RENÉ NESSLER")
                .font(SpaceAgeFont.font(size: 7.5))
                .tracking(SpaceAgeFont.isAvailable ? 0.5 : 1.5)
                .foregroundStyle(.primary.opacity(0.75))
            Text(Company.copyright)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

enum Company {
    static let name = "Capricorn labs"
    /// The short form; Info.plist's NSHumanReadableCopyright (Get Info) adds "Designed in Switzerland …".
    static let copyright = "© 2026 Capricorn labs"
    /// Resources/Brand/CapricornLogo.png (from René's Capricorn.svg), drawn in the text colour.
    static let logo: NSImage? = {
        guard let url = AppResources.url(forResource: "CapricornLogo", withExtension: "png", subdirectory: "Brand"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }()
}

/// The About artwork (the same picture as Vector's and Inspector's), at Resources/About/AboutArtwork.jpg
/// (640×800 px: sharp at 2x for the 320 pt window).
private enum AboutArtwork {
    static let image: NSImage? = {
        guard let url = AppResources.url(forResource: "AboutArtwork", withExtension: "jpg", subdirectory: "About") else { return nil }
        return NSImage(contentsOf: url)
    }()

    /// Height / width of the artwork (the slot keeps the same shape when the image is missing).
    static var aspect: CGFloat {
        guard let size = image?.size, size.width > 0 else { return 800.0 / 640.0 }
        return size.height / size.width
    }
}

/// Finds the Space Age font: the copy that ships with the app (Resources/Fonts, registered for
/// this process only), else a copy installed on the Mac. Falls back to a wide system font.
@MainActor
enum SpaceAgeFont {
    private static let names = ["SpaceAge", "Space Age", "SpaceAge-Regular", "Space Age Regular"]

    private static let postScriptName: String? = {
        registerBundledFonts()
        for name in names where NSFont(name: name, size: 12) != nil { return name }
        if let member = NSFontManager.shared.availableMembers(ofFontFamily: "Space Age")?.first,
           let name = member.first as? String {
            return name
        }
        return nil
    }()

    static var isAvailable: Bool { postScriptName != nil }

    static func font(size: CGFloat) -> Font {
        if let postScriptName { return .custom(postScriptName, fixedSize: size) }
        return .system(size: size * 0.8, weight: .heavy, design: .rounded).width(.expanded)
    }

    private static func registerBundledFonts() {
        if let url = AppResources.url(forResource: "SpaceAge", withExtension: "ttf", subdirectory: "Fonts") {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }
}

/// Finds a bundled resource. Built with Convertor.xcodeproj, the files sit directly in Contents/Resources;
/// an older SwiftPM-assembled app had them in Contents/Resources/VideoApp/<subdirectory>; with `swift run` they
/// come from the SwiftPM resource bundle.
enum AppResources {
    static func url(forResource name: String, withExtension ext: String, subdirectory: String? = nil) -> URL? {
        if let resources = Bundle.main.resourceURL {
            var folders = [resources]
            let packaged = resources.appendingPathComponent("VideoApp", isDirectory: true)
            if let subdirectory {
                folders.insert(resources.appendingPathComponent(subdirectory, isDirectory: true), at: 0)
                folders.append(packaged.appendingPathComponent(subdirectory, isDirectory: true))
            }
            folders.append(packaged)
            for folder in folders {
                let url = folder.appendingPathComponent(name).appendingPathExtension(ext)
                if FileManager.default.fileExists(atPath: url.path) { return url }
            }
        }
        #if SWIFT_PACKAGE
        return Bundle.module.url(forResource: name, withExtension: ext, subdirectory: subdirectory)
            ?? Bundle.module.url(forResource: name, withExtension: ext)
        #else
        return nil
        #endif
    }
}

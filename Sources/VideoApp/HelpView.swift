import AppKit
import SwiftUI

/// Help › Convertor Help, plus Show Log. The Help menu's search field (added by macOS) searches the Help Book.
struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Convertor Help") { HelpBook.open { openWindow(id: "help") } }
                .keyboardShortcut("?", modifiers: .command)
            Divider()
            Button("Show Log") { NSWorkspace.shared.open(Log.url) }
        }
    }
}

/// The Help Book (Support/Convertor.help, copied into the app and indexed by the Xcode project), shown in
/// macOS Help. A build without it (swift run) shows the short Help window instead.
enum HelpBook {
    /// The pages' anchors (`<a name="…">`), so a button can open Help at its topic.
    enum Topic: String {
        case home, custom, audio, fileTypes = "filetypes", originals, troubleshooting
    }

    private static var name: String? {
        guard Bundle.main.url(forResource: "Convertor", withExtension: "help") != nil else { return nil }
        return Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") as? String
    }

    /// Opens the Help Book, at `topic` if given; calls `fallback` when this build has no Help Book.
    @MainActor static func open(_ topic: Topic? = nil, fallback: () -> Void) {
        guard let name else { return fallback() }
        NSHelpManager.shared.registerBooks(in: .main)
        if let topic, topic != .home {
            NSHelpManager.shared.openHelpAnchor(topic.rawValue, inBook: name)
        } else {
            NSApp.showHelp(nil)
        }
    }
}

/// How Convertor treats each kind of incoming sound. Shown in Help and behind the ⓘ next to
/// the Audio setting in Custom, so both always say the same.
enum AudioInfo {
    static let text = """
    Every audio track is kept and copied untouched whenever the file allows it: AAC, AC3 (Dolby Digital), \
    E-AC3 (Dolby Digital Plus, also with Atmos), ALAC and MP3. FLAC becomes ALAC, which is lossless too. \
    DTS, DTS-HD, TrueHD, Opus, Vorbis and uncompressed PCM are encoded to AAC with every channel kept, so \
    5.1 stays 5.1 and 7.1 stays 7.1 (Atmos height sound becomes the 7.1 or 5.1 mix). The same happens to a \
    track that a .mp4 can't hold as it is. Stereo uses the chosen audio bit rate (256 kbit/s unless changed in \
    Custom); surround gets 96 kbit/s per channel, up to 640 (5.1: 576 kbit/s). \
    In Custom, "Stereo AAC" mixes every track down to stereo and "No audio" leaves the sound out. \
    Audio only saves the first track as .m4a: AAC and ALAC are copied, anything else becomes stereo AAC.
    """
}

/// A short guide to Convertor, with Capricorn Labs at the bottom. Only used when the app has no Help Book.
struct HelpView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Convertor Help").font(.title.bold())

                topic("Converting", """
                Pick a preset at the top, then drop movies or whole folders onto the window (or click Choose…). \
                Files convert one after another on the Media Engine. Originals are never changed: the result is \
                saved next to the original, for example "Film (4K HEVC).mov".
                """)
                topic("Presets", """
                HEVC, 4K upscales to fit 3840×2160. HEVC, same size keeps the size and usually makes a much smaller file. \
                Audio only saves the sound as .m4a. Custom has every detail: size up to 8K, quality or bit rate (VBR/CBR), \
                file type, audio, de-noise, de-comb, subtitles, black-bar removal and the output folder. \
                Save As… in Custom keeps settings under a name of your own.
                """)
                topic("Preview, test clip, trim, name and tags", """
                Click the play button on a row (or double-click it). Scrub through the movie, press ⌥I to set the In point \
                and ⌥O to set the Out point, and give the result its own file name, title, artist, year, genre and description. \
                Convert 30 Seconds makes a temporary test clip to compare with the original, and estimates the size of the whole result. \
                A waiting file waits while the window is open; a file that is converting starts over when you apply.
                """)
                topic("The queue", """
                The line above the list shows "File 12 of 240 · about 9 h left"; the Dock icon shows the files and time left. \
                The queue is saved, so it continues after quitting or a crash. If a drive is disconnected or full, Convertor \
                pauses and continues when the drive comes back. A film that was moved or renamed fails by itself; the rest carries on. Files that already have a result are skipped.
                """)
                topic("Removing originals", """
                Turn on "Offer to move originals aside" in Settings. Each new file is then also played through once to check it. \
                Review Originals moves the originals of checked files into a "Convertor Originals" folder on the same drive; \
                Put Back returns them. Nothing is deleted until you delete that folder in Finder.
                """)
                topic("MKV, subtitles and HDR", """
                MKV, AVI and TS files are unpacked with the built-in FFmpeg; the video is still decoded and encoded on the \
                Media Engine. Text subtitles inside the file, and .srt/.vtt files with the same name next to it, become \
                switchable subtitle tracks. Picture subtitles from DVD and Blu-ray are read and stored as text, with a note \
                on the row; a letter can be wrong now and then. HDR10 and HLG movies keep their HDR. Dolby Vision is left out \
                (iPhone movies may keep it), with a warning on the row.
                """)
                topic("Audio", AudioInfo.text)
                topic("Settings (⌘,)", """
                Appearance (System, Light, Dark), the encoder (Media Engine or CPU) and the upscaler: Scaler hardware \
                (fastest, recommended), GPU (fast) or ML super resolution (slowest).
                """)
                topic("If something goes wrong", """
                Help › Show Log opens the log with every step and error. Retry Failed in the main window tries failed files again.
                """)

                Divider().padding(.top, 4)
                VStack(spacing: 10) {
                    CompanyLockup(markHeight: 64)
                    Text("Convertor " + AppVersion.text)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                    Text(Company.copyright)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
            }
            .padding(24)
        }
        .frame(width: 520, height: 620)
    }

    private func topic(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

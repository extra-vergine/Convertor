import SwiftUI
import AppKit

/// The company that makes Convertor: Capricorn Labs. Its name, the copyright line and the
/// logo (the Capricorn mark), used in the About window and Help. The same as in Inspector.
/// The copyright in Finder's Get Info comes from Support/Info.plist (`NSHumanReadableCopyright`), with the same wording.
enum Company {
    static let name = "Capricorn Labs"
    static let tagline = "Designed in Switzerland by René Nessler"

    /// "© 2026 Capricorn Labs. All rights reserved.": Info.plist's copyright (the year of the
    /// build), or this year's when the Info.plist has none.
    static var copyright: String {
        if let text = Bundle.main.infoDictionary?["NSHumanReadableCopyright"] as? String, text.contains(name) {
            return text
        }
        let year = Calendar.current.component(.year, from: Date())
        return "© \(year) \(name). All rights reserved."
    }

    /// The Capricorn mark (Resources/Brand/CapricornLabs.pdf, vector), as a template image so
    /// it takes the text color in light and dark mode.
    static let mark: NSImage? = {
        guard let url = AppResources.url(forResource: "CapricornLabs", withExtension: "pdf", subdirectory: "Brand"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }()
}

/// The Capricorn Labs logo: the mark above "CAPRICORN", with "L A B S" spread to the same
/// width, and "DESIGNED IN SWITZERLAND / BY RENÉ NESSLER" below, all in Space Age.
struct CompanyLockup: View {
    /// Height of the mark; the lettering scales with it.
    var markHeight: CGFloat = 40

    private var nameSize: CGFloat { markHeight * 0.4 }

    var body: some View {
        VStack(spacing: markHeight * 0.18) {
            if let mark = Company.mark {
                Image(nsImage: mark)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(height: markHeight)
                    .accessibilityHidden(true)
            }
            VStack(spacing: nameSize * 0.35) {
                Text("CAPRICORN")
                    .font(SpaceAgeFont.font(size: nameSize))
                    .lineLimit(1)
                    .fixedSize()
                // L A B S as wide as CAPRICORN, like the printed logo.
                HStack(spacing: 0) {
                    ForEach(Array("LABS".enumerated()), id: \.offset) { i, letter in
                        if i > 0 { Spacer(minLength: 0) }
                        Text(String(letter)).font(SpaceAgeFont.font(size: nameSize))
                    }
                }
                .frame(maxWidth: .infinity)
                VStack(spacing: 2) {
                    Text("DESIGNED IN SWITZERLAND")
                        .font(SpaceAgeFont.font(size: nameSize * 0.42))
                    Text("BY RENÉ NESSLER")
                        .font(SpaceAgeFont.font(size: nameSize * 0.3))
                }
                .lineLimit(1)
                .padding(.top, nameSize * 0.2)
            }
            .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Company.name). \(Company.tagline).")
    }
}

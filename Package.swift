// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Convertor",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Convertor", targets: ["VideoApp"]),
        .executable(name: "hevcconvert", targets: ["hevcconvert"]),
        .library(name: "ConverterCore", targets: ["ConverterCore"]),
    ],
    targets: [
        // The conversion engine. The SwiftUI app (step 2) will reuse this.
        .target(name: "ConverterCore"),
        // The SwiftUI app. The real app is built from Convertor.xcodeproj (scripts/mac.sh, see CLAUDE.md).
        .executableTarget(name: "VideoApp", dependencies: ["ConverterCore"],
                          resources: [.copy("Resources/About"), .copy("Resources/Fonts"), .copy("Resources/Brand")],
                          // Private macOS library for the hardware activity counters (no admin rights needed).
                          linkerSettings: [.linkedLibrary("IOReport")]),
        // Step 1 prototype: a command-line front end for the engine.
        .executableTarget(name: "hevcconvert", dependencies: ["ConverterCore"]),
        .testTarget(name: "ConverterCoreTests", dependencies: ["ConverterCore"]),
    ],
    // AVFoundation and VideoToolbox types are not Sendable yet; Swift 5 mode keeps
    // the prototype free of strict-concurrency noise.
    swiftLanguageModes: [.v5]
)

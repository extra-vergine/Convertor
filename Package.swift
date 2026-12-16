// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Video",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "hevcconvert", targets: ["hevcconvert"]),
        .library(name: "ConverterCore", targets: ["ConverterCore"]),
    ],
    targets: [
        // The conversion engine. The SwiftUI app (step 2) will reuse this.
        .target(name: "ConverterCore"),
        // Step 1 prototype: a command-line front end for the engine.
        .executableTarget(name: "hevcconvert", dependencies: ["ConverterCore"]),
    ],
    // AVFoundation and VideoToolbox types are not Sendable yet; Swift 5 mode keeps
    // the prototype free of strict-concurrency noise.
    swiftLanguageModes: [.v5]
)

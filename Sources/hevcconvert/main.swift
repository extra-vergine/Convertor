import ConverterCore
import Foundation

let usage = """
Usage: hevcconvert <input> [options]

  -o, --output <file>     Output file (.mov or .mp4). Default: <input>-<scaler>.mov next to the input
  --scaler ml|lanczos|none  How to upscale (default: lanczos; ml = Apple's ML super resolution, slow)
  --keep-size             Don't upscale; just convert to HEVC
  --quality <0.0-1.0>     HEVC quality (default: 0.65)
  --seconds <n>           Only convert the first n seconds (for quick tests)
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

var arguments = Array(CommandLine.arguments.dropFirst())
var options = ConversionOptions()
var inputPath: String?
var outputPath: String?

while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    func value() -> String {
        guard !arguments.isEmpty else { fail("Missing value for \(argument)\n\n\(usage)") }
        return arguments.removeFirst()
    }
    switch argument {
    case "-h", "--help": print(usage); exit(0)
    case "-o", "--output": outputPath = value()
    case "--scaler":
        guard let kind = ScalerKind(rawValue: value()) else { fail("Unknown scaler.\n\n\(usage)") }
        options.scaler = kind
    case "--keep-size": options.targetBox = nil; options.scaler = .none
    case "--quality":
        guard let q = Double(value()), (0...1).contains(q) else { fail("Quality must be 0.0-1.0") }
        options.quality = q
    case "--seconds":
        guard let s = Double(value()), s > 0 else { fail("Seconds must be a positive number") }
        options.maxSeconds = s
    default:
        guard inputPath == nil, !argument.hasPrefix("-") else { fail("Unexpected argument \(argument)\n\n\(usage)") }
        inputPath = argument
    }
}

guard let inputPath else { fail(usage) }
let input = URL(fileURLWithPath: inputPath)
let output = outputPath.map { URL(fileURLWithPath: $0) } ?? input.deletingLastPathComponent()
    .appendingPathComponent("\(input.deletingPathExtension().lastPathComponent)-\(options.scaler.rawValue).mov")

let stderr = FileHandle.standardError
do {
    let report = try await Converter().convert(
        input: input, output: output, options: options,
        log: { stderr.write(Data(($0 + "\n").utf8)) },
        progress: { fraction in
            stderr.write(Data(String(format: "\r%5.1f%%", fraction * 100).utf8))
        })
    stderr.write(Data("\n".utf8))
    let megabytes = Double(report.outputBytes) / 1_000_000
    print(String(format: "%@  %dx%d → %dx%d  %d frames in %.1fs (%.1f fps)  %.1f MB  → %@",
                 report.scalerUsed.rawValue,
                 Int(report.sourceSize.width), Int(report.sourceSize.height),
                 Int(report.outputSize.width), Int(report.outputSize.height),
                 report.frames, report.seconds, report.framesPerSecond, megabytes, output.path))
} catch {
    fail("\nError: \(error.localizedDescription)")
}

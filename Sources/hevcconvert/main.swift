import ConverterCore
import Foundation

let usage = """
Usage: hevcconvert <input> [options]

  -o, --output <file>     Output file (.mov or .mp4). Default: <input>-<scaler>.mov next to the input
  --scaler lanczos|hardware|ml|none  How to upscale (default: lanczos on the GPU;
                          hardware = scaler block next to the Media Engine; ml = Apple's ML super resolution, slow)
  --cpu-encoder           Encode on the CPU instead of the Media Engine
  --keep-bars             Don't crop black bars that are part of the picture
  --audio-only            Save just the main audio track as .m4a
  --audio-kbps <n>        AAC bit rate when audio is encoded (default 256)
  --decomb off|auto|always  Repair interlacing combs (default auto)
  --denoise <0.0-1.0>     Apple's temporal noise filter strength (default off)
  --keep-size             Don't upscale; just convert to HEVC
  --quality <0.0-1.0>     HEVC quality (default: 0.65)
  --vbr <kbit/s>          Variable bit rate with this average instead of constant quality
  --cbr <kbit/s>          Constant bit rate instead of constant quality
  --seconds <n>           Only convert the first n seconds (for quick tests)
  --from <s> / --to <s>   Trim: keep only this part (seconds)
  --title <text>          Title tag (also --artist, --year, --genre, --comment, --description)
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
    case "--cpu-encoder": options.encoder = .cpu
    case "--keep-bars": options.cropBlackBars = false
    case "--vbr", "--cbr":
        guard let k = Int(value()), k >= 100 else { fail("\(argument) takes kbit/s (100 or more)") }
        options.rateControl = argument == "--vbr" ? .variable : .constant
        options.videoBitrate = k * 1000
    case "--audio-only": options.audioOnly = true
    case "--audio-kbps":
        guard let k = Int(value()), (32...1024).contains(k) else { fail("Audio kbit/s must be 32-1024") }
        options.audioBitrate = k * 1000
    case "--decomb":
        guard let mode = DeinterlaceMode(rawValue: value()) else { fail("--decomb takes off, auto or always") }
        options.deinterlace = mode
    case "--denoise":
        guard let d = Double(value()), (0...1).contains(d) else { fail("--denoise takes 0.0-1.0") }
        options.denoise = d > 0 ? d : nil
    case "--keep-size": options.targetBox = nil; options.scaler = .none
    case "--quality":
        guard let q = Double(value()), (0...1).contains(q) else { fail("Quality must be 0.0-1.0") }
        options.quality = q
    case "--from", "--to":
        guard let t = Double(value()), t >= 0 else { fail("\(argument) takes seconds") }
        if argument == "--from" { options.trimStart = t } else { options.trimEnd = t }
    case "--title": options.metadata.title = value()
    case "--artist": options.metadata.artist = value()
    case "--year": options.metadata.year = value()
    case "--genre": options.metadata.genre = value()
    case "--comment": options.metadata.comment = value()
    case "--description": options.metadata.description = value()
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
    .appendingPathComponent("\(input.deletingPathExtension().lastPathComponent)-\(options.audioOnly ? "audio" : options.scaler.rawValue).\(options.audioOnly ? "m4a" : "mov")")

let stderr = FileHandle.standardError
do {
    let conversion = Task {
        try await Converter().convert(
            input: input, output: output, options: options,
            log: { stderr.write(Data(($0 + "\n").utf8)) },
            progress: { p in
                let eta = p.secondsLeft.map { String(format: "  ETA %.0fs", $0) } ?? ""
                stderr.write(Data(String(format: "\r%5.1f%%  %.1f fps%@   ", p.fraction * 100, p.fps, eta).utf8))
            })
    }
    // Ctrl-C cancels cleanly: the temporary file is removed and nothing half-written is left.
    signal(SIGINT, SIG_IGN)
    let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    interrupt.setEventHandler {
        stderr.write(Data("\nCancelling…\n".utf8))
        conversion.cancel()
    }
    interrupt.resume()
    let report = try await conversion.value
    stderr.write(Data("\n".utf8))
    let megabytes = Double(report.outputBytes) / 1_000_000
    if options.audioOnly {
        print(String(format: "audio  %.1f MB in %.1fs  → %@", megabytes, report.seconds, output.path))
        exit(0)
    }
    print(String(format: "%@  %dx%d → %dx%d  %d frames in %.1fs (%.1f fps)  %.1f MB  → %@",
                 report.scalerUsed.rawValue,
                 Int(report.sourceSize.width), Int(report.sourceSize.height),
                 Int(report.outputSize.width), Int(report.outputSize.height),
                 report.frames, report.seconds, report.framesPerSecond, megabytes, output.path))
} catch is CancellationError {
    fail("\nCancelled. No output was written.")
} catch {
    fail("\nError: \(error.localizedDescription)")
}

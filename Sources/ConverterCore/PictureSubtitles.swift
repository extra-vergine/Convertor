import Foundation

/// The letters of one picture subtitle: 255 = letter, 0 = everything else (outline, box, background).
struct InkPicture: Equatable, Sendable {
    var width: Int
    var height: Int
    var pixels: [UInt8]

    /// Finds the letters in a drawn subtitle and crops to them. nil if nothing is visible.
    ///
    /// The outside edge of what is drawn is the outline (or the box); the letters are the brightness
    /// inside that differs most from it. That works for white letters with a black outline, black
    /// letters with a white one, and letters in a box.
    init?(luma: [UInt8], alpha: [UInt8], width: Int, height: Int) {
        guard width > 0, height > 0, luma.count == width * height, alpha.count == width * height else { return nil }
        var inside = [Int](repeating: 0, count: 256)
        var insideCount = 0, edgeSum = 0, edgeCount = 0
        Self.forEachVisible(alpha, width, height) { i, isEdge in
            if isEdge { edgeSum += Int(luma[i]); edgeCount += 1 } else { inside[Int(luma[i])] += 1; insideCount += 1 }
        }
        guard edgeCount > 0 else { return nil }
        let edge = edgeSum / edgeCount
        func percentile(_ part: Double) -> Int {
            var left = Int(Double(insideCount) * part)
            for (value, count) in inside.enumerated() { left -= count; if left < 0 { return value } }
            return 255
        }
        var letters = edge
        if insideCount > 0 {
            let dark = percentile(0.003), bright = percentile(0.997)
            letters = edge - dark > bright - edge ? dark : bright
        }
        var ink = alpha
        if abs(letters - edge) >= Self.contrast {
            for i in ink.indices {
                let part = (Int(luma[i]) - edge) * 255 / (letters - edge)
                ink[i] = UInt8(min(max(part, 0), 255) * Int(alpha[i]) / 255)
            }
        } // else one colour without an outline: whatever is drawn is a letter

        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in 0..<height {
            for x in 0..<width where ink[y * width + x] > 64 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX else { return nil }
        self.width = maxX - minX + 1
        self.height = maxY - minY + 1
        pixels = []
        pixels.reserveCapacity(self.width * self.height)
        for y in minY...maxY { pixels += ink[(y * width + minX)...(y * width + maxX)] }
    }

    /// Smallest brightness difference that counts as letters against an outline.
    static let contrast = 40

    /// Calls `body` for every pixel that is drawn; `isEdge` if it touches one that isn't.
    static func forEachVisible(_ alpha: [UInt8], _ width: Int, _ height: Int, _ body: (_ index: Int, _ isEdge: Bool) -> Void) {
        let visible: UInt8 = 32
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                guard alpha[i] >= visible else { continue }
                let isEdge = x == 0 || y == 0 || x == width - 1 || y == height - 1
                    || alpha[i - 1] < visible || alpha[i + 1] < visible
                    || alpha[i - width] < visible || alpha[i + width] < visible
                body(i, isEdge)
            }
        }
    }
}

/// One subtitle as a picture, with its time in seconds.
struct PictureCue: Equatable, Sendable {
    var start: Double
    /// nil: until the next one.
    var end: Double?
    var picture: InkPicture
    /// Height of the video the picture was made for, to judge the size of the letters.
    var videoHeight: Int
}

/// A subtitle packet as it is stored in the film.
struct SubtitlePacket: Equatable, Sendable {
    var start: Double
    var duration: Double?
    var data: [UInt8]
}

/// Reads bytes without ever running past the end: the data comes from files that may be damaged.
private struct ByteReader {
    let data: ArraySlice<UInt8>
    private(set) var position: Int
    init(_ data: ArraySlice<UInt8>) { self.data = data; position = data.startIndex }
    var isAtEnd: Bool { position >= data.endIndex }
    mutating func byte() -> Int? {
        guard position < data.endIndex else { return nil }
        defer { position += 1 }
        return Int(data[position])
    }
    mutating func word() -> Int? {
        guard let high = byte(), let low = byte() else { return nil }
        return high << 8 | low
    }
    mutating func slice(_ count: Int) -> ArraySlice<UInt8>? {
        guard count >= 0, count <= data.endIndex - position else { return nil }
        defer { position += count }
        return data[position..<position + count]
    }
}

/// Pictures larger than this are damaged data, not subtitles.
private func isPlausible(_ width: Int, _ height: Int) -> Bool {
    (1...8192).contains(width) && (1...8192).contains(height)
}

/// DVD subtitles (VobSub, "dvd_subtitle"): four colours, one packet per subtitle.
struct VobSubDecoder {
    /// Brightness of the film's 16 subtitle colours, if the file has them.
    private(set) var palette: [UInt8]?
    private(set) var videoHeight = 576

    /// `header`: the .idx text ("size: 720x576", "palette: 000000, ffffff, …") stored with the track.
    init(header: String) {
        for line in header.split(whereSeparator: \.isNewline) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...]
            switch line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() {
            case "palette":
                let colours = value.split(separator: ",").compactMap {
                    Int($0.trimmingCharacters(in: .whitespaces), radix: 16)
                }
                guard colours.count == 16 else { continue }
                palette = colours.map(Self.brightness(ofRGB:))
            case "size":
                if let height = value.split(separator: "x").last.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
                   (100...8192).contains(height) { videoHeight = height }
            default: break
            }
        }
    }

    private static func brightness(ofRGB rgb: Int) -> UInt8 {
        let red: Int = (rgb >> 16) & 255
        let green: Int = (rgb >> 8) & 255
        let blue: Int = rgb & 255
        let sum: Int = red * 299 + green * 587 + blue * 114
        return UInt8(sum / 1000)
    }

    func cue(from packet: SubtitlePacket) -> PictureCue? {
        let data = packet.data
        func word(_ at: Int) -> Int? { at >= 0 && at + 1 < data.count ? Int(data[at]) << 8 | Int(data[at + 1]) : nil }
        guard let control = word(2) else { return nil }

        var colours = [0, 0, 0, 0], alphas = [0, 0, 0, 0]
        var shown = (colours: colours, alphas: alphas)
        var area: (x: Int, y: Int, width: Int, height: Int)?
        var fields: (Int, Int)?
        var start: Double?, stop: Double?
        var sequence = control
        var visited = Set<Int>()
        // Every control sequence has a time, a link to the next one (the last links to itself) and commands.
        while visited.insert(sequence).inserted, let date = word(sequence), let next = word(sequence + 2) {
            let time = Double(date) * 1024 / 90_000
            var reader = ByteReader(data[min(sequence + 4, data.count)...])
            commands: while let command = reader.byte() {
                switch command {
                case 0x00: break // "forced"
                case 0x01: if start == nil { start = time }
                case 0x02: stop = time
                case 0x03, 0x04:
                    guard let value = reader.word() else { break commands }
                    let four = [value & 15, value >> 4 & 15, value >> 8 & 15, value >> 12]
                    if command == 0x03 { colours = four } else { alphas = four }
                case 0x05:
                    guard let bytes = reader.slice(6).map({ $0.map(Int.init) }) else { break commands }
                    let x1 = bytes[0] << 4 | bytes[1] >> 4, x2 = (bytes[1] & 15) << 8 | bytes[2]
                    let y1 = bytes[3] << 4 | bytes[4] >> 4, y2 = (bytes[4] & 15) << 8 | bytes[5]
                    area = (x1, y1, x2 - x1 + 1, y2 - y1 + 1)
                case 0x06:
                    guard let top = reader.word(), let bottom = reader.word() else { break commands }
                    fields = (top, bottom)
                case 0x07: // colour changes inside the picture (karaoke): not needed to read it
                    guard let size = reader.word(), reader.slice(size - 2) != nil else { break commands }
                default: break commands // 0xFF: end
                }
            }
            // Subtitles that fade in start invisible; take the colours at their most solid.
            if alphas.reduce(0, +) > shown.alphas.reduce(0, +) { shown = (colours, alphas) }
            sequence = next
        }
        guard let area, let fields, isPlausible(area.width, area.height) else { return nil }

        var pixels = [UInt8](repeating: 0, count: area.width * area.height)
        for (firstRow, offset) in [(0, fields.0), (1, fields.1)] {
            Self.drawField(data, from: offset, into: &pixels, width: area.width, height: area.height, firstRow: firstRow)
        }
        let alpha = pixels.map { UInt8(shown.alphas[Int($0)] * 17) }
        let luma = brightness(colours: shown.colours, alphas: shown.alphas, pixels: pixels, alpha: alpha, area.width, area.height)
        guard let picture = InkPicture(luma: pixels.map { luma[Int($0)] }, alpha: alpha,
                                       width: area.width, height: area.height) else { return nil }
        let from = start ?? 0
        var end: Double?
        if let stop, stop > from, stop - from < 60 { // longer is a "no end" marker
            end = packet.start + stop
        } else if let length = packet.duration, length > 0, length < 60 {
            end = packet.start + length
        }
        return PictureCue(start: packet.start + from, end: end, picture: picture, videoHeight: videoHeight)
    }

    /// Run lengths of 4 to 16 bits; each line starts on a whole byte. Even and odd lines are stored apart.
    private static func drawField(_ data: [UInt8], from offset: Int, into pixels: inout [UInt8],
                                  width: Int, height: Int, firstRow: Int) {
        var position = offset * 2 // in half bytes
        func nibble() -> Int? {
            guard position / 2 < data.count else { return nil }
            defer { position += 1 }
            return position % 2 == 0 ? Int(data[position / 2] >> 4) : Int(data[position / 2] & 15)
        }
        for row in stride(from: firstRow, to: height, by: 2) {
            var x = 0
            while x < width {
                guard var code = nibble() else { return }
                for limit in [0x4, 0x10, 0x40] {
                    guard code < limit else { break }
                    guard let more = nibble() else { return }
                    code = code << 4 | more
                }
                let length = code >> 2 == 0 ? width - x : min(code >> 2, width - x)
                if code & 3 != 0 {
                    for i in 0..<length { pixels[row * width + x + i] = UInt8(code & 3) }
                }
                x += length
            }
            position += position % 2
        }
    }

    /// Brightness of the four colours. Without a usable palette (.vob files keep it elsewhere), the colour
    /// with the most pixels that never touches the background is taken as the letters.
    private func brightness(colours: [Int], alphas: [Int], pixels: [UInt8], alpha: [UInt8],
                            _ width: Int, _ height: Int) -> [UInt8] {
        var count = [0, 0, 0, 0], edges = [0, 0, 0, 0]
        InkPicture.forEachVisible(alpha, width, height) { i, isEdge in
            count[Int(pixels[i])] += 1
            if isEdge { edges[Int(pixels[i])] += 1 }
        }
        let used = (0..<4).filter { count[$0] > 0 }
        if let palette {
            let luma = colours.map { palette[$0] }
            let values = used.map { Int(luma[$0]) }
            if used.count < 2 || (values.max() ?? 0) - (values.min() ?? 0) >= InkPicture.contrast { return luma }
        }
        func edgeShare(_ colour: Int) -> Double { Double(edges[colour]) / Double(count[colour]) }
        let inner = used.filter { edgeShare($0) < 0.1 }
        let letters = inner.max { count[$0] < count[$1] } ?? used.min { edgeShare($0) < edgeShare($1) }
        return (0..<4).map { $0 == letters ? 235 : 16 }
    }
}

/// Blu-ray subtitles (PGS, "hdmv_pgs_subtitle"): a stream of segments that build up a screen.
struct PGSDecoder {
    private struct Object { var width = 0, height = 0, size = 0; var data: [UInt8] = [] }
    private struct Placement { var object: Int, x: Int, y: Int }
    private struct Composition { var start: Double, height: Int, palette: Int, placements: [Placement] }

    private var palettes: [Int: (luma: [UInt8], alpha: [UInt8])] = [:]
    private var objects: [Int: Object] = [:]
    private var composition: Composition?
    private var open: PictureCue?

    /// Takes the next packet (a whole screen in MKV, one segment in M2TS) and returns the subtitles that ended.
    mutating func add(_ packet: SubtitlePacket) -> [PictureCue] {
        var cues: [PictureCue] = []
        var reader = ByteReader(packet.data[...])
        while let type = reader.byte(), let size = reader.word(), let body = reader.slice(size) {
            var segment = ByteReader(body)
            switch type {
            case 0x14: readPalette(&segment)
            case 0x15: readObject(&segment)
            case 0x16: readComposition(&segment, start: packet.start)
            case 0x80: if let cue = show() { cues.append(cue) }
            default: break
            }
        }
        return cues
    }

    /// The last subtitle, if the stream ended while it was showing.
    mutating func finish() -> PictureCue? {
        defer { open = nil }
        return open
    }

    private mutating func readPalette(_ segment: inout ByteReader) {
        guard let id = segment.byte(), segment.byte() != nil else { return }
        var palette = palettes[id] ?? ([UInt8](repeating: 16, count: 256), [UInt8](repeating: 0, count: 256))
        while let index = segment.byte(), let y = segment.byte(), segment.word() != nil, let alpha = segment.byte() {
            palette.luma[index] = UInt8(y)
            palette.alpha[index] = UInt8(alpha)
        }
        palettes[id] = palette
    }

    private mutating func readObject(_ segment: inout ByteReader) {
        guard let id = segment.word(), segment.byte() != nil, let flags = segment.byte() else { return }
        if flags & 0x80 != 0 { // first part; large objects come in several
            guard let high = segment.byte(), let low = segment.word(),
                  let width = segment.word(), let height = segment.word() else { return }
            objects[id] = Object(width: width, height: height, size: (high << 16 | low) - 4)
        }
        objects[id]?.data += segment.data[segment.position...]
    }

    private mutating func readComposition(_ segment: inout ByteReader, start: Double) {
        guard segment.word() != nil, let height = segment.word(), segment.byte() != nil, segment.word() != nil,
              let state = segment.byte(), segment.byte() != nil, let palette = segment.byte(),
              let count = segment.byte() else { return }
        if state & 0x80 != 0 { objects = [:]; palettes = [:] } // a new start: nothing earlier is used
        var placements: [Placement] = []
        for _ in 0..<count {
            guard let object = segment.word(), segment.byte() != nil, let flags = segment.byte(),
                  let x = segment.word(), let y = segment.word() else { break }
            if flags & 0x80 != 0 { _ = segment.slice(8) } // cropping, used for wipes
            placements.append(Placement(object: object, x: x, y: y))
        }
        composition = Composition(start: start, height: height, palette: palette, placements: placements)
    }

    /// End of a screen: ends the subtitle that was showing and starts the new one.
    private mutating func show() -> PictureCue? {
        guard let current = composition else { return nil }
        composition = nil
        let previous = open.map { cue in
            var cue = cue
            cue.end = current.start
            return cue
        }
        open = draw(current).map {
            PictureCue(start: current.start, end: nil, picture: $0, videoHeight: max(current.height, 100))
        }
        return previous
    }

    private func draw(_ composition: Composition) -> InkPicture? {
        guard let palette = palettes[composition.palette] else { return nil }
        let parts = composition.placements.compactMap { placement in
            objects[placement.object].flatMap { isPlausible($0.width, $0.height) ? (placement, $0) : nil }
        }
        guard let left = parts.map(\.0.x).min(), let top = parts.map(\.0.y).min(),
              let right = parts.map({ $0.0.x + $0.1.width }).max(),
              let bottom = parts.map({ $0.0.y + $0.1.height }).max() else { return nil }
        let width = right - left, height = bottom - top
        guard isPlausible(width, height) else { return nil }
        var luma = [UInt8](repeating: 16, count: width * height)
        var alpha = [UInt8](repeating: 0, count: width * height)
        for (placement, object) in parts {
            Self.forEachRun(in: object) { x, y, length, colour in
                guard palette.alpha[colour] > 0 else { return }
                let from = (placement.y - top + y) * width + placement.x - left + x
                for i in from..<from + length {
                    luma[i] = palette.luma[colour]
                    alpha[i] = palette.alpha[colour]
                }
            }
        }
        return InkPicture(luma: luma, alpha: alpha, width: width, height: height)
    }

    private static func forEachRun(in object: Object, _ body: (_ x: Int, _ y: Int, _ length: Int, _ colour: Int) -> Void) {
        var reader = ByteReader(object.data[...])
        var x = 0, y = 0
        while y < object.height, let first = reader.byte() {
            var length = 1, colour = first
            if first == 0 {
                guard let flags = reader.byte() else { return }
                if flags == 0 { x = 0; y += 1; continue } // end of the line
                length = flags & 0x3F
                if flags & 0x40 != 0 {
                    guard let low = reader.byte() else { return }
                    length = length << 8 | low
                }
                colour = 0
                if flags & 0x80 != 0 {
                    guard let value = reader.byte() else { return }
                    colour = value
                }
            }
            length = min(length, object.width - x)
            if length > 0 { body(x, y, length, colour) }
            x += max(length, 0)
        }
    }
}

/// One line of recognised text and where it is in the picture (0...1, y upwards, as Vision reports it).
struct RecognisedText: Equatable, Sendable {
    var text: String
    var box: CGRect
}

/// Turns recognised text into subtitles.
enum SubtitleText {
    /// Puts the pieces in reading order: pieces at the same height form one line.
    static func layOut(_ pieces: [RecognisedText]) -> String {
        var rows: [[RecognisedText]] = []
        for piece in pieces.sorted(by: { $0.box.midY > $1.box.midY }) {
            if let first = rows.last?.first, piece.box.midY > first.box.minY, first.box.midY < piece.box.maxY {
                rows[rows.count - 1].append(piece)
            } else {
                rows.append([piece])
            }
        }
        return rows.map { row in
            row.sorted { $0.box.minX < $1.box.minX }.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// Repairs misreadings that can't be anything else: "|" for "I", and in English a lone "l" for "I" ("l'm").
    static func repair(_ text: String, language: String?) -> String {
        var text = text.replacingOccurrences(of: "|", with: "I")
        if language == "eng" {
            text = text.replacingOccurrences(of: #"(?<![\p{L}\p{N}'’])l(?=$|[\s,.!?…]|['’](?:m|ll|ve|d)\b)"#, with: "I",
                                             options: .regularExpression)
        }
        return text
    }

    /// Puts the subtitles in order and gives each an end: one without stays for up to 6 seconds, and none
    /// runs into the next or past `filmEnd`.
    static func timed(_ cues: [PictureCue], filmEnd: Double) -> [PictureCue] {
        var cues = cues.sorted { $0.start < $1.start }
        for i in cues.indices {
            let next = i + 1 < cues.count ? cues[i + 1].start : filmEnd
            cues[i].end = min(cues[i].end ?? cues[i].start + 6, next, filmEnd)
        }
        return cues
    }

    /// Subtitles from `timed` as an .srt. `texts` belong to `cues` one to one; those without text are left out.
    static func srt(_ cues: [PictureCue], texts: [String]) -> String {
        var lines: [(start: Double, end: Double, text: String)] = []
        for (cue, text) in zip(cues, texts) where !text.isEmpty {
            guard let end = cue.end, cue.start >= 0, end > cue.start + 0.01 else { continue }
            // Fades and moves are stored as several pictures of the same words.
            if let last = lines.last, last.text == text, cue.start - last.end < 0.1 {
                lines[lines.count - 1].end = end
            } else {
                lines.append((cue.start, end, text))
            }
        }
        return lines.enumerated().map { n, line in
            "\(n + 1)\n\(SRT.stamp(line.start)) --> \(SRT.stamp(line.end))\n\(line.text)\n"
        }.joined(separator: "\n")
    }
}

/// Reads what `ffprobe -show_packets -show_data -of default` prints, piece by piece as it arrives.
struct PacketDumpParser {
    private(set) var packets: [Int: [SubtitlePacket]] = [:]
    /// Stream headers (the VobSub palette).
    private(set) var headers: [Int: [UInt8]] = [:]
    /// Time of the film's beginning in the file; .ts and .vob files rarely start at 0.
    private(set) var startTime = 0.0

    private var line: [UInt8] = []
    private var fields: [String: String] = [:]
    private var data: [UInt8] = []
    private var isInData = false
    private var isInSideData = false

    mutating func add(_ chunk: Data) {
        for byte in chunk {
            if byte == 10 { endLine() } else { line.append(byte) }
        }
    }

    private mutating func endLine() {
        defer { line.removeAll(keepingCapacity: true) }
        if isInData, line.count > 10, line[8] == 58 { // "00000010: 0a1b 2c3d …  text"
            readHex()
            return
        }
        guard let first = line.first else { return }
        let text = String(decoding: line, as: UTF8.self)
        if first == 91 { // "["
            // Notes inside a packet's section (.ts files have them).
            if text.hasSuffix("SIDE_DATA]") {
                isInSideData = !text.hasPrefix("[/")
                isInData = false
                return
            }
            if text.hasPrefix("[/") { endSection(String(text.dropFirst(2).dropLast())) }
            fields = [:]
            data = []
            isInData = false
        } else if !isInSideData, let equals = text.firstIndex(of: "=") {
            let key = String(text[..<equals])
            fields[key] = String(text[text.index(after: equals)...])
            isInData = key == "data" || key == "extradata"
        }
    }

    /// 16 bytes per line, in groups of two, from column 10.
    private mutating func readHex() {
        func digit(_ character: UInt8) -> UInt8? {
            switch character {
            case 48...57: character - 48
            case 97...102: character - 87
            default: nil
            }
        }
        for n in 0..<16 {
            let column = 10 + n * 2 + n / 2
            guard column + 1 < line.count, let high = digit(line[column]), let low = digit(line[column + 1]) else { return }
            data.append(high << 4 | low)
        }
    }

    private mutating func endSection(_ name: String) {
        switch name {
        case "PACKET":
            guard let stream = fields["stream_index"].flatMap({ Int($0) }),
                  let start = fields["pts_time"].flatMap({ Double($0) }), !data.isEmpty else { return }
            packets[stream, default: []].append(
                SubtitlePacket(start: start, duration: fields["duration_time"].flatMap { Double($0) }, data: data))
        case "STREAM":
            if let stream = fields["index"].flatMap({ Int($0) }), !data.isEmpty { headers[stream] = data }
        case "FORMAT":
            startTime = fields["start_time"].flatMap { Double($0) } ?? 0
        default: break
        }
    }

    /// The pictures of one track, timed from the beginning of the film.
    func cues(stream: Int, codec: String) -> [PictureCue] {
        let packets = (packets[stream] ?? []).map { packet in
            var packet = packet
            packet.start -= startTime
            return packet
        }
        if codec == "dvd_subtitle" {
            let decoder = VobSubDecoder(header: String(decoding: headers[stream] ?? [], as: UTF8.self))
            return packets.compactMap { decoder.cue(from: $0) }
        }
        var decoder = PGSDecoder()
        var cues = packets.flatMap { decoder.add($0) }
        if let last = decoder.finish() { cues.append(last) }
        return cues
    }
}

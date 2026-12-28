import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox

public enum DeinterlaceMode: String, CaseIterable, Codable, Sendable {
    case off
    /// Only for files marked as interlaced.
    case auto
    case always
}

/// A step between decoding and scaling. Filters that look ahead (denoise) hand frames back later,
/// so `push` may return none, one or several frames; `flush` returns what's left at the end.
protocol FrameFilter: AnyObject {
    func push(_ buffer: CVPixelBuffer, time: CMTime) async throws -> [(CVPixelBuffer, CMTime)]
    func flush() async throws -> [(CVPixelBuffer, CMTime)]
}

// MARK: - De-comb

/// Repairs combing from interlaced video on the GPU: where a line of the second field clearly doesn't
/// belong with the lines around it (motion between the fields), it is rebuilt from its neighbours.
/// Still areas keep both fields, so they stay fully sharp.
final class DecombFilter: FrameFilter {
    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void decomb(texture2d<float, access::read> src [[texture(0)]],
                       texture2d<float, access::write> dst [[texture(1)]],
                       constant float &threshold [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
        uint w = dst.get_width(), h = dst.get_height();
        if (gid.x >= w || gid.y >= h) return;
        float4 p = src.read(gid);
        // Only lines of the second field are candidates, and never the edges.
        if ((gid.y & 1) == 0 || gid.y + 1 >= h) { dst.write(p, gid); return; }
        float4 a = src.read(uint2(gid.x, gid.y - 1));
        float4 b = src.read(uint2(gid.x, gid.y + 1));
        float4 mid = (a + b) * 0.5;
        // Combed: the line sticks out from both neighbours in the same direction,
        // by more than the neighbours differ from each other (which would be real detail).
        float4 comb = (p - a) * (p - b);
        float4 spread = abs(a - b);
        float4 stick = abs(p - mid);
        bool combed = (comb.x > threshold && stick.x > spread.x) || (comb.y > threshold && stick.y > spread.y);
        dst.write(combed ? mid : p, gid);
    }
    """

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private var pool: BufferPool?

    init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw ConverterError.filter("no Metal device")
        }
        let library = try device.makeLibrary(source: Self.source, options: nil)
        guard let function = library.makeFunction(name: "decomb") else { throw ConverterError.filter("decomb kernel missing") }
        pipeline = try device.makeComputePipelineState(function: function)
        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw ConverterError.filter("no Metal texture cache") }
        self.device = device
        self.queue = queue
        self.cache = cache
    }

    func push(_ buffer: CVPixelBuffer, time: CMTime) async throws -> [(CVPixelBuffer, CMTime)] {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        if pool == nil {
            pool = try BufferPool(width: width, height: height, pixelFormat: CVPixelBufferGetPixelFormatType(buffer))
        }
        guard let pool, CVPixelBufferGetPlaneCount(buffer) == 2 else { return [(buffer, time)] }
        let output = try pool.makeBuffer()
        guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
            throw ConverterError.filter("couldn't encode GPU work")
        }
        encoder.setComputePipelineState(pipeline)
        // Luma and interleaved chroma planes, 8 or 10 bits (10 are stored in the top of 16); chroma lines
        // alternate fields too.
        let is8Bit = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let planes: [(Int, MTLPixelFormat, Float)] = is8Bit
            ? [(0, .r8Unorm, 0.0025), (1, .rg8Unorm, 0.0015)] : [(0, .r16Unorm, 0.0025), (1, .rg16Unorm, 0.0015)]
        var textures: [CVMetalTexture] = [] // keep alive until the GPU is done
        for (plane, format, threshold) in planes {
            guard let input = texture(buffer, plane: plane, format: format),
                  let result = texture(output, plane: plane, format: format),
                  let inputTexture = CVMetalTextureGetTexture(input),
                  let resultTexture = CVMetalTextureGetTexture(result) else {
                throw ConverterError.filter("couldn't map video planes")
            }
            textures += [input, result]
            var t = threshold
            encoder.setTexture(inputTexture, index: 0)
            encoder.setTexture(resultTexture, index: 1)
            encoder.setBytes(&t, length: MemoryLayout<Float>.size, index: 0)
            let size = MTLSize(width: resultTexture.width, height: resultTexture.height, depth: 1)
            let group = MTLSize(width: 16, height: 16, depth: 1)
            encoder.dispatchThreads(size, threadsPerThreadgroup: group)
        }
        encoder.endEncoding()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            command.addCompletedHandler { _ in continuation.resume() }
            command.commit()
        }
        _ = textures
        if let error = command.error { throw ConverterError.filter(error.localizedDescription) }
        CVBufferPropagateAttachments(buffer, output)
        return [(output, time)]
    }

    func flush() async throws -> [(CVPixelBuffer, CMTime)] { [] }

    private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, buffer, nil, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &texture)
        return texture
    }
}

// MARK: - De-noise

/// Apple's temporal noise filter (VideoToolbox, macOS 26): uses frames before and after each frame,
/// so frames come out a few frames late; `flush` returns the last ones.
final class TemporalDenoiseFilter: FrameFilter {
    private let processor = VTFrameProcessor()
    private let strength: Float
    private let previousCount: Int
    private let nextCount: Int
    private let sourcePool: BufferPool
    private let resultPool: BufferPool
    private let transfer: PixelTransfer
    /// Frames kept for reference; `cursor` is the next one to filter.
    private var frames: [VTFrameProcessorFrame] = []
    private var cursor = 0
    private var first = true

    init(width: Int, height: Int, strength: Float, source: SourceVideo) throws {
        guard VTTemporalNoiseFilterConfiguration.isSupported else {
            throw ConverterError.filter("this Mac doesn't support Apple's noise filter")
        }
        let minimum = VTTemporalNoiseFilterConfiguration.minimumDimensions ?? CMVideoDimensions(width: 1, height: 1)
        let maximum = VTTemporalNoiseFilterConfiguration.maximumDimensions
            ?? CMVideoDimensions(width: .max, height: .max)
        guard width >= Int(minimum.width), height >= Int(minimum.height),
              width <= Int(maximum.width), height <= Int(maximum.height) else {
            throw ConverterError.filter("\(width)x\(height) is outside the noise filter's range "
                                        + "(\(minimum.width)x\(minimum.height) to \(maximum.width)x\(maximum.height))")
        }
        var pixelFormat = kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange
        if source.bitDepth > 8 {
            let tenBit = [kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
                          kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange]
                .first { VTTemporalNoiseFilterConfiguration.supportedSourcePixelFormats.contains($0) }
            if let tenBit {
                pixelFormat = tenBit
            } else if source.range.isHDR {
                throw ConverterError.filter("this Mac's noise filter can't keep HDR")
            }
        }
        guard let configuration = VTTemporalNoiseFilterConfiguration(
            frameWidth: width, frameHeight: height, sourcePixelFormat: pixelFormat) else {
            throw ConverterError.filter("noise filter configuration was refused")
        }
        self.strength = strength
        previousCount = configuration.previousFrameCount ?? 0
        nextCount = configuration.nextFrameCount ?? 0
        var sourceAttributes = configuration.sourcePixelBufferAttributes as [String: Any]
        sourceAttributes[kCVPixelBufferWidthKey as String] = width
        sourceAttributes[kCVPixelBufferHeightKey as String] = height
        sourcePool = try BufferPool(attributes: sourceAttributes)
        var resultAttributes = configuration.destinationPixelBufferAttributes as [String: Any]
        resultAttributes[kCVPixelBufferWidthKey as String] = width
        resultAttributes[kCVPixelBufferHeightKey as String] = height
        resultPool = try BufferPool(attributes: resultAttributes)
        transfer = try PixelTransfer(range: source.range)
        try processor.startSession(configuration: configuration)
    }

    deinit { processor.endSession() }

    func push(_ buffer: CVPixelBuffer, time: CMTime) async throws -> [(CVPixelBuffer, CMTime)] {
        // Copy out of the decoder's buffer, which it reuses, into one we can keep as a reference.
        let copy = try sourcePool.makeBuffer()
        try transfer.transfer(buffer, to: copy)
        guard let frame = VTFrameProcessorFrame(buffer: copy, presentationTimeStamp: time) else {
            throw ConverterError.filter("couldn't wrap a frame")
        }
        frames.append(frame)
        var out: [(CVPixelBuffer, CMTime)] = []
        while frames.count - 1 - cursor >= nextCount {
            out.append(try await filterNext())
        }
        return out
    }

    func flush() async throws -> [(CVPixelBuffer, CMTime)] {
        var out: [(CVPixelBuffer, CMTime)] = []
        while cursor < frames.count { out.append(try await filterNext()) }
        return out
    }

    private func filterNext() async throws -> (CVPixelBuffer, CMTime) {
        let source = frames[cursor]
        let previous = Array(frames[max(0, cursor - previousCount)..<cursor])
        let next = Array(frames[(cursor + 1)..<min(frames.count, cursor + 1 + nextCount)])
        let result = try resultPool.makeBuffer()
        guard let destination = VTFrameProcessorFrame(buffer: result, presentationTimeStamp: source.presentationTimeStamp),
              let parameters = VTTemporalNoiseFilterParameters(
                  sourceFrame: source, nextFrames: next, previousFrames: previous,
                  destinationFrame: destination, filterStrength: strength, hasDiscontinuity: first)
        else { throw ConverterError.filter("couldn't create noise filter parameters") }
        first = false
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            processor.process(parameters: parameters) { _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        CVBufferPropagateAttachments(source.buffer, result)
        cursor += 1
        // Drop frames no longer needed as references.
        let drop = cursor - previousCount
        if drop > 0 {
            frames.removeFirst(drop)
            cursor -= drop
        }
        return (result, source.presentationTimeStamp)
    }
}

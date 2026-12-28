import CoreImage
import CoreImage.CIFilterBuiltins
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// How frames get from the source size to the output size.
public enum ScalerKind: String, CaseIterable, Sendable {
    /// Apple's ML super resolution (VideoToolbox VTFrameProcessor, macOS 26+). Sources up to 1920x1080.
    case ml
    /// Classic Lanczos resampling on the GPU via Core Image.
    case lanczos
    /// The fixed-function scaler block next to the Media Engine (VTPixelTransferSession). Leaves the GPU idle.
    case hardware
    /// Keep the original size.
    case none
}

protocol FrameScaler: AnyObject {
    var outputSize: CGSize { get }
    func scale(_ buffer: CVPixelBuffer, time: CMTime) async throws -> CVPixelBuffer
    func finish()
}

// MARK: - No scaling

final class PassthroughScaler: FrameScaler {
    let outputSize: CGSize
    init(size: CGSize) { outputSize = size }
    func scale(_ buffer: CVPixelBuffer, time: CMTime) async throws -> CVPixelBuffer { buffer }
    func finish() {}
}

// MARK: - Lanczos on the GPU

final class LanczosScaler: FrameScaler {
    let outputSize: CGSize
    private let pool: BufferPool
    // A null working color space means Core Image does no color matching, so the
    // pixel values (and the source's color tags) pass through unchanged.
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    /// Part of the source to use, from the top left (nil = all).
    private let crop: CGRect?

    init(outputSize: CGSize, crop: CGRect? = nil) throws {
        self.outputSize = outputSize
        self.crop = crop
        pool = try BufferPool(width: Int(outputSize.width), height: Int(outputSize.height),
                              pixelFormat: kCVPixelFormatType_64RGBAHalf) // 8 bits would show bands
    }

    func scale(_ buffer: CVPixelBuffer, time: CMTime) async throws -> CVPixelBuffer {
        var image = CIImage(cvPixelBuffer: buffer)
        let fullHeight = CGFloat(CVPixelBufferGetHeight(buffer))
        if let crop {
            // Core Image counts from the bottom left.
            let rect = CGRect(x: crop.minX, y: fullHeight - crop.maxY, width: crop.width, height: crop.height)
            image = image.cropped(to: rect).transformed(by: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
        }
        let sourceWidth = crop?.width ?? CGFloat(CVPixelBufferGetWidth(buffer))
        let sourceHeight = crop?.height ?? fullHeight
        let scaleX = outputSize.width / sourceWidth
        let scaleY = outputSize.height / sourceHeight

        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = image
        filter.scale = Float(scaleY)
        filter.aspectRatio = Float(scaleX / scaleY)
        guard let image = filter.outputImage else { throw ConverterError.pixelBuffer(kCVReturnError) }

        let destination = try pool.makeBuffer()
        context.render(image, to: destination, bounds: CGRect(origin: .zero, size: outputSize), colorSpace: nil)
        CVBufferPropagateAttachments(buffer, destination)
        return destination
    }

    func finish() {}
}

// MARK: - Fixed-function scaler hardware

final class HardwareScaler: FrameScaler {
    let outputSize: CGSize
    private let pool: BufferPool
    private let transfer: PixelTransfer

    init(outputSize: CGSize, crop: CGRect? = nil, range: DynamicRange = .sdr) throws {
        self.outputSize = outputSize
        pool = try BufferPool(width: Int(outputSize.width), height: Int(outputSize.height),
                              pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        transfer = try PixelTransfer(crop: crop, range: range)
    }

    func scale(_ buffer: CVPixelBuffer, time: CMTime) async throws -> CVPixelBuffer {
        let destination = try pool.makeBuffer()
        try transfer.transfer(buffer, to: destination)
        return destination
    }

    func finish() {}
}

// MARK: - Apple ML super resolution

final class MLSuperResolutionScaler: FrameScaler {
    let outputSize: CGSize
    let scaleFactor: Int
    private let processor = VTFrameProcessor()
    private let sourcePool: BufferPool
    private let resultPool: BufferPool
    /// Only used when the ML result is not exactly the requested output size.
    private let finalPool: BufferPool?
    private let transfer: PixelTransfer
    /// Copies (and crops) decoded frames into the processor's input buffers.
    private let cropTransfer: PixelTransfer
    private var previousSource: VTFrameProcessorFrame?
    private var previousResult: VTFrameProcessorFrame?

    /// Builds the scaler, downloading Apple's model first if this Mac doesn't have it yet.
    static func make(sourceSize fullSize: CGSize, crop: CGRect?, outputSize: CGSize,
                     log: @escaping (String) -> Void) async throws -> MLSuperResolutionScaler {
        let sourceSize = crop?.size ?? fullSize
        guard VTSuperResolutionScalerConfiguration.isSupported else {
            throw ConverterError.superResolutionUnavailable("not supported on this Mac")
        }
        let factors = VTSuperResolutionScalerConfiguration.supportedScaleFactors.sorted()
        let needed = max(outputSize.width / sourceSize.width, outputSize.height / sourceSize.height)
        guard let factor = factors.first(where: { CGFloat($0) >= needed - 0.01 }) ?? factors.last else {
            throw ConverterError.superResolutionUnavailable("no supported scale factors")
        }
        guard let configuration = VTSuperResolutionScalerConfiguration(
            frameWidth: Int(sourceSize.width),
            frameHeight: Int(sourceSize.height),
            scaleFactor: factor,
            inputType: .video,
            usePrecomputedFlow: false,
            qualityPrioritization: .normal,
            revision: VTSuperResolutionScalerConfiguration.defaultRevision
        ) else {
            throw ConverterError.superResolutionUnavailable(
                "source \(Int(sourceSize.width))x\(Int(sourceSize.height)) is out of range (max 1920x1080)")
        }

        if configuration.configurationModelStatus != .ready {
            log("Downloading Apple's super-resolution model (one time only)…")
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                configuration.downloadConfigurationModel { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
        }

        log("ML super resolution: \(factor)x (supported factors: \(factors.map(String.init).joined(separator: ", ")))")
        return try MLSuperResolutionScaler(configuration: configuration, sourceSize: sourceSize, crop: crop,
                                           factor: factor, outputSize: outputSize)
    }

    private init(configuration: VTSuperResolutionScalerConfiguration, sourceSize: CGSize, crop: CGRect?,
                 factor: Int, outputSize: CGSize) throws {
        self.outputSize = outputSize
        self.scaleFactor = factor
        cropTransfer = try PixelTransfer(crop: crop)
        transfer = try PixelTransfer()

        var sourceAttributes = configuration.sourcePixelBufferAttributes as [String: Any]
        sourceAttributes[kCVPixelBufferWidthKey as String] = Int(sourceSize.width)
        sourceAttributes[kCVPixelBufferHeightKey as String] = Int(sourceSize.height)
        sourcePool = try BufferPool(attributes: sourceAttributes)

        let resultWidth = Int(sourceSize.width) * factor
        let resultHeight = Int(sourceSize.height) * factor
        var resultAttributes = configuration.destinationPixelBufferAttributes as [String: Any]
        resultAttributes[kCVPixelBufferWidthKey as String] = resultWidth
        resultAttributes[kCVPixelBufferHeightKey as String] = resultHeight
        resultPool = try BufferPool(attributes: resultAttributes)

        if resultWidth != Int(outputSize.width) || resultHeight != Int(outputSize.height) {
            finalPool = try BufferPool(width: Int(outputSize.width), height: Int(outputSize.height),
                                       pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        } else {
            finalPool = nil
        }

        try processor.startSession(configuration: configuration)
    }

    func scale(_ buffer: CVPixelBuffer, time: CMTime) async throws -> CVPixelBuffer {
        // Copy the decoded frame into a buffer in the format the processor wants.
        let source = try sourcePool.makeBuffer()
        try cropTransfer.transfer(buffer, to: source)
        let result = try resultPool.makeBuffer()

        guard let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: time),
              let resultFrame = VTFrameProcessorFrame(buffer: result, presentationTimeStamp: time),
              let parameters = VTSuperResolutionScalerParameters(
                  sourceFrame: sourceFrame,
                  previousFrame: previousSource,
                  previousOutputFrame: previousResult,
                  opticalFlow: nil,
                  submissionMode: .sequential,
                  destinationFrame: resultFrame)
        else { throw ConverterError.superResolutionUnavailable("could not create frame parameters") }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            processor.process(parameters: parameters) { _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        // The model is temporal: it uses the previous frame pair to keep detail stable.
        previousSource = sourceFrame
        previousResult = resultFrame
        CVBufferPropagateAttachments(buffer, result)

        guard let finalPool else { return result }
        let final = try finalPool.makeBuffer()
        try transfer.transfer(result, to: final)
        return final
    }

    func finish() { processor.endSession() }
}

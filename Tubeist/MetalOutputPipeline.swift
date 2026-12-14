import CoreVideo
import Foundation
import Metal

enum OutputPreviewError: LocalizedError {
    case unavailable
    case unsupportedFrame
    case texture(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unavailable: "Output preview is unavailable."
        case .unsupportedFrame: "Output preview requires a 10-bit HLG/BT.2020 frame."
        case .texture(let status): "Could not read the output frame (\(status))."
        }
    }
}

// Keep the layout in sync with OutputPreviewArguments in Kernels.metal.
struct OutputPreviewArguments {
    var lumaOffset: Float
    var lumaRange: Float
    var chromaRange: Float
    var headroom: Float = 1
    var chromaOffset: SIMD2<Float> = .zero
    var lumaCoefficients: SIMD2<Float>

    init(pixelBuffer: CVPixelBuffer) throws {
        guard !CVBufferHasAttachment(pixelBuffer, kCVImageBufferLogTransferFunctionKey),
              CVBufferCopyAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil) as? String == kCVImageBufferColorPrimaries_ITU_R_2020 as String,
              CVBufferCopyAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil) as? String == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String else {
            throw OutputPreviewError.unsupportedFrame
        }
        try self.init(yCbCrBuffer: pixelBuffer)
    }

    // Both the Log input transform and HLG display must respect the camera's
    // range, packing matrix and chroma siting. Each validates its own transfer.
    init(yCbCrBuffer pixelBuffer: CVPixelBuffer) throws {
        switch CVPixelBufferGetPixelFormatType(pixelBuffer) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            lumaOffset = 64; lumaRange = 876; chromaRange = 896
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            lumaOffset = 0; lumaRange = 1023; chromaRange = 1022
        default:
            throw OutputPreviewError.unsupportedFrame
        }
        guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else {
            throw OutputPreviewError.unsupportedFrame
        }
        // Matrix coefficients describe YCbCr packing, separately from RGB
        // primaries and transfer function. iPhone 12/iOS 18 supplies HLG/2020
        // camera frames with a 709 matrix; decode what the frame declares.
        let matrix = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        if matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String {
            lumaCoefficients = SIMD2(0.2627, 0.0593)
        } else if matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String {
            lumaCoefficients = SIMD2(0.2126, 0.0722)
        } else {
            throw OutputPreviewError.unsupportedFrame
        }

        // Normalized texture sampling assumes centered chroma. Compensate for
        // the camera's declared siting before interpolating its chroma plane.
        let width = Float(CVPixelBufferGetWidthOfPlane(pixelBuffer, 0))
        let height = Float(CVPixelBufferGetHeightOfPlane(pixelBuffer, 0))
        let chromaWidth = Float(CVPixelBufferGetWidthOfPlane(pixelBuffer, 1))
        let chromaHeight = Float(CVPixelBufferGetHeightOfPlane(pixelBuffer, 1))
        guard min(width, height, chromaWidth, chromaHeight) > 0 else {
            throw OutputPreviewError.unsupportedFrame
        }
        let dx = (width / chromaWidth - 1) / (2 * width)
        let dy = (height / chromaHeight - 1) / (2 * height)
        let location = CVBufferCopyAttachment(pixelBuffer, kCVImageBufferChromaLocationTopFieldKey, nil) as? String
        if location == kCVImageBufferChromaLocation_Left as String {
            chromaOffset = SIMD2(dx, 0)
        } else if location == kCVImageBufferChromaLocation_TopLeft as String {
            chromaOffset = SIMD2(dx, dy)
        } else if location == kCVImageBufferChromaLocation_Top as String {
            chromaOffset = SIMD2(0, dy)
        } else if location == kCVImageBufferChromaLocation_BottomLeft as String {
            chromaOffset = SIMD2(dx, -dy)
        } else if location == kCVImageBufferChromaLocation_Bottom as String {
            chromaOffset = SIMD2(0, -dy)
        }
    }
}

// Retain both texture views and the underlying image through GPU completion.
// Writes are confined to the frame processor before preview and encoding.
final class MetalVideoPlanes: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let luma: CVMetalTexture
    let chroma: CVMetalTexture

    init(_ pixelBuffer: CVPixelBuffer, cache: CVMetalTextureCache, usage: MTLTextureUsage = .shaderRead) throws {
        let attributes = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
        func texture(plane: Int, format: MTLPixelFormat) throws -> CVMetalTexture {
            var texture: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixelBuffer, attributes, format,
                CVPixelBufferGetWidthOfPlane(pixelBuffer, plane),
                CVPixelBufferGetHeightOfPlane(pixelBuffer, plane), plane, &texture
            )
            guard status == kCVReturnSuccess, let texture, CVMetalTextureGetTexture(texture) != nil else {
                throw OutputPreviewError.texture(status)
            }
            return texture
        }
        self.pixelBuffer = pixelBuffer
        luma = try texture(plane: 0, format: .r16Unorm)
        chroma = try texture(plane: 1, format: .rg16Unorm)
    }
}

struct MetalOutputFrame: Sendable {
    let planes: MetalVideoPlanes
    let arguments: OutputPreviewArguments
}

// Initialization hands the pipeline to a single preview render queue. Only that
// queue uses the texture cache; GPU completion handlers retain immutable frames.
final class MetalOutputPipeline: @unchecked Sendable {
    static let pixelFormat: MTLPixelFormat = .rgba16Float
    static let referenceHeadroom: CGFloat = 1000 / 203
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache

    convenience init(device: MTLDevice, library: MTLLibrary? = nil) throws {
        guard let queue = device.makeCommandQueue(),
              let library = library ?? device.makeDefaultLibrary() else {
            throw OutputPreviewError.unavailable
        }
        let pipeline = try device.makeRenderPipelineState(descriptor: Self.descriptor(library: library))
        try self.init(device: device, queue: queue, pipeline: pipeline)
    }

    private static let preparationQueue = DispatchQueue(
        label: "com.subside.Tubeist.preview-prepare", qos: .userInitiated
    )

    /// Device/library loading and texture-cache creation may also block, not
    /// just shader compilation. Keep the entire preparation off the UI thread.
    static func makeForPreview(reportSlowPreparation: @escaping @Sendable (TimeInterval) -> Void = { _ in }) async throws -> MetalOutputPipeline {
        try Task.checkCancellation()
        let result: MetalOutputPipeline = try await withCheckedThrowingContinuation { continuation in
            preparationQueue.async {
                let started = ProcessInfo.processInfo.systemUptime
                let result = Result {
                    guard let device = MTLCreateSystemDefaultDevice() else { throw OutputPreviewError.unavailable }
                    return try MetalOutputPipeline(device: device)
                }
                let elapsed = ProcessInfo.processInfo.systemUptime - started
                if elapsed > 1 {
                    reportSlowPreparation(elapsed)
                }
                continuation.resume(with: result)
            }
        }
        try Task.checkCancellation()
        return result
    }

    private static func descriptor(library: MTLLibrary) -> MTLRenderPipelineDescriptor {
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "outputPreviewVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "outputPreviewFragment")
        descriptor.colorAttachments[0].pixelFormat = Self.pixelFormat
        return descriptor
    }

    private init(device: MTLDevice, queue: MTLCommandQueue, pipeline: MTLRenderPipelineState) throws {
        self.device = device
        commandQueue = queue
        self.pipeline = pipeline
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else { throw OutputPreviewError.texture(status) }
        textureCache = cache
    }

    func prepare(_ pixelBuffer: CVPixelBuffer) throws -> MetalOutputFrame {
        let arguments = try OutputPreviewArguments(pixelBuffer: pixelBuffer)
        return try MetalOutputFrame(planes: MetalVideoPlanes(pixelBuffer, cache: textureCache), arguments: arguments)
    }

    func encode(_ frame: MetalOutputFrame, into encoder: MTLRenderCommandEncoder, headroom: CGFloat) {
        var arguments = frame.arguments
        arguments.headroom = Float(headroom.isFinite ? max(1, headroom) : 1)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(frame.planes.luma), index: 0)
        encoder.setFragmentTexture(CVMetalTextureGetTexture(frame.planes.chroma), index: 1)
        encoder.setFragmentBytes(&arguments, length: MemoryLayout<OutputPreviewArguments>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    }
}

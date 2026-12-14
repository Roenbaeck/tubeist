import AVFoundation
import Metal

enum HDRCaptureMode: String, CaseIterable, Sendable {
    case native, appleLog

    var title: String { self == .native ? "Native HDR" : "Apple Log" }
    var colorSpace: AVCaptureColorSpace { self == .native ? .HLG_BT2020 : .appleLog }
}

enum AppleLogLUT: String, CaseIterable, Sendable {
    case natural, cinematic, golden, nordic, vintage, silver

    var title: String {
        switch self {
        case .natural: "Natural"
        case .cinematic: "Cinematic"
        case .golden: "Golden"
        case .nordic: "Nordic"
        case .vintage: "Vintage"
        case .silver: "Silver"
        }
    }

    // All six grades operate on scene-linear BT.2020 before the HLG shoulder.
    // These are Tubeist's own controls, independent of any SDR display LUT.
    fileprivate var grade: AppleLogGrade {
        switch self {
        case .natural:
            AppleLogGrade()
        case .cinematic:
            // Deep petrol shadows, warm faces and denser reds.
            AppleLogGrade(contrast: 0.32, knee: 0.175, rolloff: 1.00,
                          saturation: [0.88, 1.24, 0.94],
                          shadows: [-0.32, 0.07, 0.27], midtones: [0.10, 0, -0.07],
                          highlights: [0.06, 0, -0.09],
                          reds: [0.22, 0, 0.025], greens: [0, 0, 0.12], blues: [0, 0.09, 0.08])
        case .golden:
            // Honey light through the midtones and highlights, leafy greens.
            AppleLogGrade(contrast: 0.10, knee: 0.215, rolloff: 1.02,
                          saturation: [0.92, 1.16, 0.91],
                          shadows: [0.09, 0.01, -0.14], midtones: [0.24, 0.035, -0.29],
                          highlights: [0.19, 0.045, -0.32],
                          reds: [0, 0.055, 0], greens: [0.09, 0.18, 0], blues: [0, 0.075, 0])
        case .nordic:
            // Cool steel shadows and crisp blues with quieter warm colors.
            AppleLogGrade(contrast: 0.19, knee: 0.24, rolloff: 1.06,
                          saturation: [0.60, 0.78, 0.82],
                          shadows: [-0.28, 0.015, 0.49], midtones: [-0.10, 0.025, 0.19],
                          highlights: [-0.05, 0, 0.095],
                          greens: [0, 0, 0.16], blues: [0, 0.025, 0.34])
        case .vintage:
            // Raised print black, soft contrast and muted, warm daylight.
            AppleLogGrade(contrast: -0.17, lift: 0.0045, knee: 0.145, rolloff: 0.98,
                          saturation: [0.59, 0.88, 0.66],
                          shadows: [0.045, 0.02, 0.16], midtones: [0.15, 0, -0.15],
                          highlights: [0.12, 0.015, -0.18],
                          reds: [0, 0.075, 0.065], greens: [0.21, 0, 0], blues: [0.055, 0.15, 0])
        case .silver:
            // Retain a trace of color under a steep, near-monochrome curve.
            AppleLogGrade(contrast: 0.45, knee: 0.18, rolloff: 1.035,
                          saturation: [0.075, 0.16, 0.065],
                          shadows: [-0.05, 0, 0.08], highlights: [-0.02, 0, 0.045])
        }
    }
}

// Matches AppleLogGrade in Kernels.metal. Each SIMD3 has a 16-byte stride.
private struct AppleLogGrade {
    var contrast: Float = 0
    var lift: Float = 0
    var knee: Float = 0.26496
    var rolloff: Float = 1.04
    var saturation = SIMD3<Float>(repeating: 1) // Shadows, midtones, highlights
    var shadows = SIMD3<Float>.zero            // Relative RGB gains by exposure
    var midtones = SIMD3<Float>.zero
    var highlights = SIMD3<Float>.zero
    var reds = SIMD3<Float>.zero               // RGB mix per dominant primary
    var greens = SIMD3<Float>.zero
    var blues = SIMD3<Float>.zero
}

/// Encodes the camera transform into the same command buffer as the effects.
/// Only the frame processor owns this object. The display and encoder retain
/// their own HLG buffer, leaving the input preview and Log metadata untouched.
final class AppleLogGrader {
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private let builder: MTLComputePipelineState
    private let table: MTLTexture
    private var activeLUT: AppleLogLUT?
    private var pool: CVPixelBufferPool?
    private var format: CMVideoFormatDescription?

    init(library: MTLLibrary, cache: CVMetalTextureCache) throws {
        guard let function = library.makeFunction(name: "appleLogToHLG"),
              let bake = library.makeFunction(name: "makeAppleLogLUT") else {
            throw CaptureSetupError.configuration("Apple Log grading is unavailable")
        }
        let device = library.device
        pipeline = try device.makeComputePipelineState(function: function)
        self.cache = cache

        builder = try device.makeComputePipelineState(function: bake)
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        // Reuse a single cube (6.75 MiB before GPU padding) across live changes.
        descriptor.width = 96
        descriptor.height = descriptor.width
        descriptor.depth = descriptor.width
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw CaptureSetupError.configuration("Cannot create the Apple Log LUT")
        }
        table = texture
    }

    // Writes and reads of this tracked texture are ordered on the camera
    // command queue. The changed look first appears on a complete frame.
    private func bake(_ lut: AppleLogLUT, into commands: MTLCommandBuffer) throws {
        guard let encoder = commands.makeComputeCommandEncoder() else {
            throw CaptureSetupError.configuration("Cannot prepare the Apple Log LUT")
        }
        encoder.label = "Build " + lut.title
        encoder.setComputePipelineState(builder)
        encoder.setTexture(table, index: 0)
        var grade = lut.grade
        encoder.setBytes(&grade, length: MemoryLayout<AppleLogGrade>.stride, index: 0)
        encoder.dispatchThreads(MTLSize(width: table.width, height: table.height, depth: table.depth),
                                threadsPerThreadgroup: MTLSize(width: 8, height: 4, depth: 4))
        encoder.endEncoding()
    }

    func invalidateLUT() { activeLUT = nil }

    private func destination(for input: CVPixelBuffer) throws -> (CVPixelBuffer, CMVideoFormatDescription) {
        let type: OSType
        switch CVPixelBufferGetPixelFormatType(input) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            type = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            type = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        default:
            throw CaptureSetupError.configuration("Expected 10-bit Apple Log input")
        }
        let width = CVPixelBufferGetWidth(input)
        let height = CVPixelBufferGetHeight(input)
        if format?.mediaSubType.rawValue != type || format?.dimensions.width != Int32(width) ||
            format?.dimensions.height != Int32(height) {
            var newPool: CVPixelBufferPool?
            try checkMediaStatus(CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: type, kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ] as CFDictionary, &newPool), "Creating the HLG frame pool")
            pool = newPool
            format = nil
        }
        guard let pool else { throw CaptureSetupError.configuration("Missing HLG frame pool") }
        // Leave room for preview, the bounded encoder queue and VideoToolbox.
        // On backpressure discard a frame instead of growing the pool indefinitely.
        var pixels: CVPixelBuffer?
        try checkMediaStatus(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, [
            kCVPixelBufferPoolAllocationThresholdKey: 12
        ] as CFDictionary, &pixels), "Obtaining an HLG frame")
        guard let pixels else { throw CaptureSetupError.configuration("Missing HLG pixels") }
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Center, .shouldPropagate)
        if format == nil {
            try checkMediaStatus(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels,
                formatDescriptionOut: &format), "Describing graded HDR video")
        }
        guard let format else { throw CaptureSetupError.configuration("Missing HLG format") }
        return (pixels, format)
    }

    func encode(_ sample: CMSampleBuffer, lut: AppleLogLUT, into commands: MTLCommandBuffer) throws
        -> (sample: CMSampleBuffer, planes: MetalVideoPlanes) {
        guard let input = sample.imageBuffer,
              CVBufferCopyAttachment(input, kCVImageBufferLogTransferFunctionKey, nil) as? String ==
                kCVImageBufferLogTransferFunction_AppleLog as String else {
            throw CaptureSetupError.configuration("The camera did not supply the original Apple Log profile")
        }
        var arguments = try OutputPreviewArguments(yCbCrBuffer: input)
        let (output, description) = try destination(for: input)
        var timing = CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: sample.presentationTimeStamp,
                                       decodeTimeStamp: sample.decodeTimeStamp)
        var graded: CMSampleBuffer?
        try checkMediaStatus(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: output,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &graded), "Wrapping the graded frame")
        let source = try MetalVideoPlanes(input, cache: cache)
        let target = try MetalVideoPlanes(output, cache: cache, usage: [.shaderRead, .shaderWrite])
        if activeLUT != lut { try bake(lut, into: commands) }
        guard let graded, let encoder = commands.makeComputeCommandEncoder() else {
            throw CaptureSetupError.configuration("Cannot encode the Apple Log transform")
        }
        encoder.label = lut.title
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(CVMetalTextureGetTexture(source.luma), index: 0)
        encoder.setTexture(CVMetalTextureGetTexture(source.chroma), index: 1)
        encoder.setTexture(CVMetalTextureGetTexture(target.luma), index: 2)
        encoder.setTexture(CVMetalTextureGetTexture(target.chroma), index: 3)
        encoder.setTexture(table, index: 4)
        encoder.setBytes(&arguments, length: MemoryLayout<OutputPreviewArguments>.stride, index: 0)
        let width = pipeline.threadExecutionWidth
        let height = min(8, pipeline.maxTotalThreadsPerThreadgroup / width)
        encoder.dispatchThreads(MTLSize(width: CVPixelBufferGetWidthOfPlane(output, 1),
                                       height: CVPixelBufferGetHeightOfPlane(output, 1), depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        encoder.endEncoding()
        activeLUT = lut
        commands.addCompletedHandler { _ in withExtendedLifetime((source, target)) {} }
        return (graded, target)
    }
}

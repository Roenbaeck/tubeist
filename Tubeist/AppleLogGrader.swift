import AVFoundation
import Metal

enum HDRCaptureMode: String, CaseIterable, Sendable {
    case native, natural, cinematic

    var title: String {
        switch self {
        case .native: "Native HDR"
        case .natural: "Natural HDR"
        case .cinematic: "Cinematic HDR"
        }
    }

    var colorSpace: AVCaptureColorSpace {
        self == .native ? .HLG_BT2020 : .appleLog
    }
}

/// Encodes the camera transform into the same command buffer as the effects.
/// Only the frame processor owns this object. The display and encoder retain
/// their own HLG buffer, leaving the input preview and Log metadata untouched.
final class AppleLogGrader {
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    let mode: HDRCaptureMode
    private var pool: CVPixelBufferPool?
    private var format: CMVideoFormatDescription?

    init(mode: HDRCaptureMode, library: MTLLibrary, cache: CVMetalTextureCache) throws {
        guard mode != .native, let function = library.makeFunction(name: "appleLogToHLG") else {
            throw CaptureSetupError.configuration("Apple Log grading is unavailable")
        }
        pipeline = try library.device.makeComputePipelineState(function: function)
        self.mode = mode
        self.cache = cache
    }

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

    func encode(_ sample: CMSampleBuffer, into commands: MTLCommandBuffer) throws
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
        guard let graded, let encoder = commands.makeComputeCommandEncoder() else {
            throw CaptureSetupError.configuration("Cannot encode the Apple Log transform")
        }
        encoder.label = mode.title
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(CVMetalTextureGetTexture(source.luma), index: 0)
        encoder.setTexture(CVMetalTextureGetTexture(source.chroma), index: 1)
        encoder.setTexture(CVMetalTextureGetTexture(target.luma), index: 2)
        encoder.setTexture(CVMetalTextureGetTexture(target.chroma), index: 3)
        encoder.setBytes(&arguments, length: MemoryLayout<OutputPreviewArguments>.stride, index: 0)
        var cinematic: UInt32 = mode == .cinematic ? 1 : 0
        encoder.setBytes(&cinematic, length: MemoryLayout<UInt32>.size, index: 1)
        let width = pipeline.threadExecutionWidth
        let height = min(8, pipeline.maxTotalThreadsPerThreadgroup / width)
        encoder.dispatchThreads(MTLSize(width: CVPixelBufferGetWidthOfPlane(output, 1),
                                       height: CVPixelBufferGetHeightOfPlane(output, 1), depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        encoder.endEncoding()
        commands.addCompletedHandler { _ in withExtendedLifetime((source, target)) {} }
        return (graded, target)
    }
}

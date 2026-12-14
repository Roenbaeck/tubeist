import AVFoundation
import Testing
@testable import Tubeist

struct AppleLogGradingTests {
    private static let types: [OSType] = [
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
    ]

    // Patches are sixteen pixels wide. Sample the center so bilinear chroma
    // reconstruction at a boundary doesn't alter the expected reference values.
    private func chart(type: OSType, matrix709: Bool = false) throws -> SendableSampleBuffer {
        let full = type == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange ||
                   type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        // Apple Log scene reflectance 0%, 1%, 3%, 18%, 50%, 100%, 300%, 600%, 1200%.
        var y = full ? [154, 213, 302, 500, 624, 711, 848, 936, 1023] :
                       [196, 247, 323, 492, 599, 672, 790, 865, 940]
        // A warm BT.2020 patch, RGB reflectances (0.50, 0.18, 0.03), packed
        // using each of the two matrices seen on the camera input.
        let color = matrix709 ? (full ? [512, 399, 583] : [502, 413, 575]) :
                                (full ? [521, 396, 582] : [510, 410, 574])
        y.append(color[0])
        var image: CVPixelBuffer?
        try checkMediaStatus(CVPixelBufferCreate(nil, y.count * 16, 18, type, [
            kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true
        ] as CFDictionary, &image), "Creating test chart")
        let pixels = try #require(image)
        try checkMediaStatus(CVPixelBufferLockBaseAddress(pixels, []), "Locking test chart")
        for plane in 0...1 {
            let address = CVPixelBufferGetBaseAddressOfPlane(pixels, plane)!
            for row in 0..<CVPixelBufferGetHeightOfPlane(pixels, plane) {
                let base = address.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(pixels, plane))
                                  .assumingMemoryBound(to: UInt16.self)
                for x in 0..<y.count * 16 {
                    let patch = x / 16
                    let code = plane == 0 ? y[patch] : (patch == y.count - 1 ? color[1 + x % 2] : 512)
                    base[x] = UInt16(code << 6)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        CVBufferSetAttachment(pixels, kCVImageBufferLogTransferFunctionKey, kCVImageBufferLogTransferFunction_AppleLog, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferYCbCrMatrixKey,
                              matrix709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(pixels, kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocation_Left, .shouldPropagate)
        var format: CMVideoFormatDescription?
        try checkMediaStatus(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels,
                              formatDescriptionOut: &format), "Describing test chart")
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60),
            presentationTimeStamp: CMTime(value: 57, timescale: 60), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        try checkMediaStatus(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels,
            formatDescription: try #require(format), sampleTiming: &timing, sampleBufferOut: &sample), "Wrapping test chart")
        return SendableSampleBuffer(value: try #require(sample), receivedAt: 123.5, sessionID: UUID())
    }

    private func patches(_ pixels: CVPixelBuffer) throws -> [[Int]] {
        try checkMediaStatus(CVPixelBufferLockBaseAddress(pixels, .readOnly), "Reading test chart")
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pixels, 0)!.assumingMemoryBound(to: UInt16.self)
        let cbcr = CVPixelBufferGetBaseAddressOfPlane(pixels, 1)!.assumingMemoryBound(to: UInt16.self)
        return (0..<10).map { patch in
            let x = patch * 16 + 8
            return [y[x], cbcr[x], cbcr[x + 1]].map { Int($0) >> 6 }
        }
    }

    @Test(arguments: types, [false, true])
    func appleLogChartReachesHLGWithCorrectRangeAndTiming(type: OSType, matrix709: Bool) async throws {
        let processor = FrameTinkerer()
        let input = try chart(type: type, matrix709: matrix709)
        let original = try #require(input.value.imageBuffer)
        let before = try patches(original)
        for mode: HDRCaptureMode in [.natural, .cinematic] {
            try await processor.prepareHDR(mode)
            let result = await processor.renderFrame(input)
            let frame = try #require(result)
            let pixels = try #require(frame.value.imageBuffer)
            #expect(frame.value.presentationTimeStamp == input.value.presentationTimeStamp)
            #expect(frame.value.duration == input.value.duration)
            #expect(frame.receivedAt == input.receivedAt && frame.sessionID == input.sessionID)
            #expect(CVPixelBufferGetHeightOfPlane(pixels, 1) == CVPixelBufferGetHeightOfPlane(original, 1))
            #expect(!CVBufferHasAttachment(pixels, kCVImageBufferLogTransferFunctionKey))
            let format = try #require(frame.value.formatDescription)
            #expect(CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_LogTransferFunction) == nil)
            let args = try OutputPreviewArguments(pixelBuffer: pixels)
            #expect(args.lumaOffset == 64 && args.lumaRange == 876 && args.chromaRange == 896)
            #expect(args.lumaCoefficients == SIMD2<Float>(0.2627, 0.0593))
            let codes = try patches(pixels)
            // Double-precision reference evaluated at the quantized input
            // codes. Zero reflectance falls between video codes 195 and 196.
            let full = type == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange ||
                       type == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            let reference: [Int] = switch (mode == .natural, full) {
            case (true, true):   [67, 142, 199, 396, 596, 722, 859, 909, 938]
            case (true, false):  [69, 142, 200, 396, 597, 720, 859, 908, 938]
            case (false, true):  [66, 132, 187, 396, 610, 731, 856, 904, 933]
            case (false, false): [68, 132, 187, 396, 611, 730, 856, 904, 933]
            }
            for (index, expected) in reference.enumerated() {
                #expect(abs(codes[index][0] - expected) <= 1, "Patch \(index) in \(mode.title)")
                #expect(codes[index][1] == 512 && codes[index][2] == 512)
            }
            if mode == .natural {
                for (actual, expected) in zip(codes[9], [436, 383, 623]) {
                    #expect(abs(actual - expected) <= 4)
                }
            } else {
                #expect(codes[9][1] < 383 && codes[9][2] > 623)
            }
        }
        #expect(try patches(original) == before)
        #expect(CVBufferHasAttachment(original, kCVImageBufferLogTransferFunctionKey))
    }

    @Test func nativeBypassesHLGAndRefusesLogWhileGradingRejectsOtherTransfers() async throws {
        let processor = FrameTinkerer()
        let log = try chart(type: Self.types[0])
        let unconverted = await processor.renderFrame(log)
        #expect(unconverted == nil)
        try await processor.prepareHDR(.natural)
        let graded = await processor.renderFrame(log)
        let hlg = try #require(graded)
        let duplicate = await processor.renderFrame(hlg)
        #expect(duplicate == nil)
        let source = try #require(log.value.imageBuffer)
        CVBufferSetAttachment(source, kCVImageBufferLogTransferFunctionKey, "unknown" as CFString, .shouldPropagate)
        let unknown = await processor.renderFrame(log)
        #expect(unknown == nil)
        #expect(processor.gradingDropCount() == 3)
        try await processor.prepareHDR(.native)
        let bypass = await processor.renderFrame(hlg)
        #expect(bypass?.value === hlg.value)
    }

    @Test func stalledEncoderCannotGrowThePoolOrLeakUngradedFrames() async throws {
        let processor = FrameTinkerer()
        try await processor.prepareHDR(.natural)
        let log = try chart(type: Self.types[0])
        var held: [SendableSampleBuffer] = []
        for _ in 0..<12 {
            let frame = await processor.renderFrame(log)
            held.append(try #require(frame))
        }
        let blocked = await processor.renderFrame(log)
        #expect(blocked == nil)
        #expect(processor.gradingDropCount() == 1)
        held.removeAll()
        let resumed = await processor.renderFrame(log)
        _ = try OutputPreviewArguments(pixelBuffer: #require(resumed?.value.imageBuffer))
        // A subsequent change of subsampling must replace the old pool.
        let input422 = try chart(type: Self.types[2])
        let next = await processor.renderFrame(input422)
        let pixels = try #require(next?.value.imageBuffer)
        #expect(CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange)
    }

    @Test func afterglowReadsGradedHighlights() async throws {
        let processor = FrameTinkerer()
        try await processor.prepareHDR(.natural)
        let log = try chart(type: Self.types[2])
        let graded = await processor.renderFrame(log)
        let hlg = try #require(graded)
        await processor.refreshStyle(AFTERGLOW_STYLE)
        await processor.setStyleStrength(-1)
        let combined = await processor.renderFrame(log)
        try await processor.prepareHDR(.native)
        let expected = await processor.renderFrame(hlg)
        let actualCodes = try patches(#require(combined?.value.imageBuffer))
        #expect(try patches(#require(expected?.value.imageBuffer)) == actualCodes)
        #expect(actualCodes[7][2] > 512)
    }
}

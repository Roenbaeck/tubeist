import AVFoundation
import Testing
@testable import Tubeist

struct AppleLogGradingTests {
    @Test func prototypeGradesMigrateWithoutLosingTheLastLUT() {
        let defaults = UserDefaults.standard
        let mode = defaults.object(forKey: "HDRCaptureMode")
        let lut = defaults.object(forKey: "AppleLogLUT")
        defer {
            defaults.set(mode, forKey: "HDRCaptureMode")
            defaults.set(lut, forKey: "AppleLogLUT")
        }

        defaults.removeObject(forKey: "HDRCaptureMode")
        defaults.removeObject(forKey: "AppleLogLUT")
        #expect(Settings.preferredHDRCaptureMode == .native)
        #expect(Settings.appleLogLUT == .natural)
        for choice: AppleLogLUT in [.natural, .cinematic] {
            defaults.set(choice.rawValue, forKey: "HDRCaptureMode")
            defaults.removeObject(forKey: "AppleLogLUT")
            #expect(Settings.preferredHDRCaptureMode == .appleLog)
            #expect(Settings.appleLogLUT == choice)
            Settings.preferredHDRCaptureMode = .native
            #expect(Settings.preferredHDRCaptureMode == .native)
            Settings.preferredHDRCaptureMode = .appleLog
            #expect(Settings.appleLogLUT == choice)
        }

        // New LUT names must never enable Apple Log as a legacy capture mode.
        defaults.set("golden", forKey: "HDRCaptureMode")
        #expect(Settings.preferredHDRCaptureMode == .native)
        for choice in AppleLogLUT.allCases {
            Settings.appleLogLUT = choice
            Settings.preferredHDRCaptureMode = .native
            Settings.preferredHDRCaptureMode = .appleLog
            #expect(Settings.appleLogLUT == choice)
        }

        // A live change can precede the first Settings save after upgrading.
        defaults.set("cinematic", forKey: "HDRCaptureMode")
        Settings.appleLogLUT = .natural
        Settings.preferredHDRCaptureMode = .appleLog
        #expect(Settings.appleLogLUT == .natural)
    }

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
        // A saturated light with reconstructed R' above 1 in every format.
        let highlight = [890, 400, 650]
        // Additional video-range BT.2020 reference patches for the look comparison.
        let colors = [color, highlight, [412, 464, 642], [509, 444, 413], [406, 621, 471], [541, 479, 549]]
        let neutralCount = y.count
        y += colors.map { $0[0] }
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
                    let code = if plane == 0 { y[patch] }
                               else if patch < neutralCount { 512 }
                               else { colors[patch - neutralCount][1 + x % 2] }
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
        return (0..<(CVPixelBufferGetWidth(pixels) / 16)).map { patch in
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
        try await processor.prepareHDR(.appleLog)
        for lut in AppleLogLUT.allCases {
            await processor.setAppleLogLUT(lut)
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
            let reference: [Int] = switch lut {
            case .natural:
                full ? [67, 142, 199, 396, 596, 722, 859, 909, 938] : [69, 142, 200, 396, 597, 720, 859, 908, 938]
            case .cinematic:
                full ? [66, 123, 175, 396, 624, 745, 864, 910, 936] : [68, 124, 175, 396, 625, 743, 864, 910, 936]
            case .golden:
                full ? [66, 137, 192, 395, 603, 727, 854, 907, 935] : [68, 137, 193, 395, 604, 726, 854, 906, 935]
            case .nordic:
                full ? [66, 131, 186, 396, 613, 739, 864, 912, 937] : [68, 132, 186, 396, 614, 738, 864, 912, 937]
            case .vintage:
                full ? [116, 165, 219, 400, 580, 692, 823, 881, 918] : [117, 165, 220, 400, 581, 691, 823, 881, 918]
            case .silver:
                full ? [66, 114, 164, 396, 635, 757, 872, 912, 935] : [67, 114, 165, 396, 636, 756, 871, 912, 935]
            }
            for (index, expected) in reference.enumerated() {
                #expect(abs(codes[index][0] - expected) <= 1, "Patch \(index) in \(lut.title)")
                if lut == .natural || index == reference.count - 1 {
                    #expect(codes[index][1] == 512 && codes[index][2] == 512)
                }
                if index > 0 { #expect(codes[index][0] > codes[index - 1][0]) }
            }
            if lut == .natural {
                for (actual, expected) in zip(codes[9], [436, 383, 623]) {
                    #expect(abs(actual - expected) <= 4)
                }
            }

            // Saturated highlight before interpolation, ordered video 2020,
            // video 709, full 2020, full 709.
            let highlights: [[Int]] = switch lut {
            case .natural: [[619, 337, 735], [622, 329, 733], [662, 345, 705], [665, 337, 703]]
            case .cinematic: [[631, 401, 726], [634, 397, 724], [668, 401, 701], [670, 396, 699]]
            case .golden: [[709, 358, 672], [710, 354, 671], [731, 371, 657], [732, 366, 656]]
            case .nordic: [[700, 412, 679], [701, 409, 677], [726, 417, 661], [728, 414, 659]]
            case .vintage: [[790, 462, 616], [791, 461, 615], [787, 461, 608], [792, 460, 607]]
            case .silver: [[919, 507, 526], [919, 507, 526], [905, 507, 525], [909, 507, 525]]
            }
            let highlight = highlights[(full ? 2 : 0) + (matrix709 ? 1 : 0)]
            for (actual, expected) in zip(codes[10], highlight) {
                #expect(abs(actual - expected) <= 4, "Saturated highlight in \(lut.title)")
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
        try await processor.prepareHDR(.appleLog)
        await processor.setAppleLogLUT(.natural)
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

    @Test func liveLUTChangeIsReversibleOnTheSameInput() async throws {
        let processor = FrameTinkerer()
        try await processor.prepareHDR(.appleLog)
        let input = try chart(type: Self.types[0])
        func render(_ lut: AppleLogLUT) async throws -> [[Int]] {
            await processor.setAppleLogLUT(lut)
            let frame = await processor.renderFrame(input)
            return try patches(#require(frame?.value.imageBuffer))
        }
        var looks: [AppleLogLUT: [[Int]]] = [:]
        for lut in AppleLogLUT.allCases {
            let frame = try await render(lut)
            // Red, green, blue and skin-tone patches must visibly distinguish
            // every pair of looks, even at matched middle gray.
            for (other, previous) in looks {
                let difference = zip(frame.suffix(4).joined(), previous.suffix(4).joined())
                    .map { abs($0 - $1) }.max() ?? 0
                #expect(difference >= 12, "\(lut.title) vs \(other.title)")
            }
            looks[lut] = frame
        }
        let natural = try #require(looks[.natural])
        let cinematic = try #require(looks[.cinematic])
        let golden = try #require(looks[.golden])
        let nordic = try #require(looks[.nordic])
        let vintage = try #require(looks[.vintage])
        let silver = try #require(looks[.silver])
        #expect(cinematic[2][0] < natural[2][0] - 15 && cinematic[11][2] > natural[11][2] + 8)
        #expect(golden[3][1] < 490 && golden[3][2] > 525)
        #expect(nordic[3][1] > 522 && nordic[3][2] < 507)
        #expect(vintage[0][0] > 100 && vintage[5][0] < natural[5][0] - 20)
        for patch in silver.suffix(4) {
            #expect(abs(patch[1] - 512) < 40 && abs(patch[2] - 512) < 40)
        }
        for lut in AppleLogLUT.allCases.reversed() {
            let restored = try await render(lut)
            #expect(looks[lut] == restored)
        }
        #expect(processor.gradingDropCount() == 0)
    }

    @Test func stalledEncoderCannotGrowThePoolOrLeakUngradedFrames() async throws {
        let processor = FrameTinkerer()
        try await processor.prepareHDR(.appleLog)
        await processor.setAppleLogLUT(.natural)
        let log = try chart(type: Self.types[0])
        var held: [SendableSampleBuffer] = []
        for index in 0..<12 {
            // Live LUT changes must keep using the same bounded output pool.
            if index == 6 { await processor.setAppleLogLUT(.cinematic) }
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
        try await processor.prepareHDR(.appleLog)
        await processor.setAppleLogLUT(.natural)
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

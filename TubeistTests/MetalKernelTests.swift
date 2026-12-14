//
//  MetalKernelTests.swift
//  TubeistTests
//

import Metal
import Testing
@testable import Tubeist

struct MetalKernelTests {
    @Test func savedSpaceSelectionUsesAfterglow() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: "Style")
        defer { defaults.set(saved, forKey: "Style") }
        defaults.set("Space", forKey: "Style")
        #expect(Settings.style == AFTERGLOW_STYLE)
        #expect(AVAILABLE_STYLES.contains(AFTERGLOW_STYLE))
        #expect(!AVAILABLE_STYLES.contains("Space"))
        Settings.style = NO_STYLE
        #expect(Settings.style == nil)
    }

    @Test(arguments: [1, 2], [false, true])
    func afterglowPreservesNeutralAndLightsEdges(verticalRatio: Int, videoRange: Bool) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let function = try #require(device.makeDefaultLibrary()?.makeFunction(name: "afterglow"))
        let pipeline = try device.makeComputePipelineState(function: function)
        // Partial threadgroups and a sharp vertical edge between two neutral patches.
        let width = 642, height = 362
        func plane(_ format: MTLPixelFormat, _ w: Int, _ h: Int) throws -> MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w,
                                                                      height: h, mipmapped: false)
            descriptor.storageMode = .shared
            descriptor.usage = [.shaderRead, .shaderWrite]
            return try #require(device.makeTexture(descriptor: descriptor))
        }
        let y = try plane(.r16Unorm, width, height)
        let uv = try plane(.rg16Unorm, width / 2, height / verticalRatio)
        let yRegion = MTLRegionMake2D(0, 0, width, height)
        let uvRegion = MTLRegionMake2D(0, 0, uv.width, uv.height)
        let pitch = width * MemoryLayout<UInt16>.size
        let original: [UInt16] = (0..<(width * height)).map { ($0 % width < width / 2 ? 300 : 670) << 6 }
        let neutral = [UInt16](repeating: 512 << 6, count: width * uv.height)
        var source = AfterglowSource()
        func render(_ strength: Float) throws -> (luma: [UInt16], chroma: [UInt16]) {
            original.withUnsafeBytes { y.replace(region: yRegion, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: pitch) }
            neutral.withUnsafeBytes { uv.replace(region: uvRegion, mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: pitch) }
            let command = try #require(queue.makeCommandBuffer())
            let prepared = source.prepare(from: y, commandBuffer: command)
            try #require(prepared)
            let encoder = try #require(command.makeComputeCommandEncoder())
            var args = KernelArguments(strength: strength, widthRatio: 2, heightRatio: UInt32(verticalRatio),
                                       videoRange: videoRange ? 1 : 0, matrixKr: videoRange ? 0.2627 : 0.2126,
                                       matrixKb: videoRange ? 0.0593 : 0.0722)
            encoder.setComputePipelineState(pipeline)
            encoder.setBytes(&args, length: MemoryLayout<KernelArguments>.stride, index: 0)
            encoder.setTexture(y, index: 0)
            encoder.setTexture(uv, index: 1)
            encoder.setTexture(source.texture, index: 2)
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            try #require(command.status == .completed)
            var luma = original, chroma = neutral
            luma.withUnsafeMutableBytes { y.getBytes($0.baseAddress!, bytesPerRow: pitch, from: yRegion, mipmapLevel: 0) }
            chroma.withUnsafeMutableBytes { uv.getBytes($0.baseAddress!, bytesPerRow: pitch, from: uvRegion, mipmapLevel: 0) }
            return (luma, chroma)
        }

        let zero = try render(0)
        #expect(zero.luma == original)
        #expect(zero.chroma == neutral)
        let texture = try #require(source.texture)
        let neon = try render(1)
        let warm = try render(-1)
        #expect(source.texture === texture)
        let edge = (height / 2) * width + width / 2 - 1
        #expect(neon.luma[edge] > neon.luma[edge - 50])
        #expect(warm.luma[edge] > warm.luma[edge - 50])
        let bright = width - 2
        #expect(neon.chroma[bright] > neutral[bright])
        #expect(warm.chroma[bright] < neutral[bright])
        #expect(warm.chroma[bright + 1] > neutral[bright + 1])
        let yCodes = videoRange ? 64...940 : 0...1023
        let uvCodes = videoRange ? 64...960 : 1...1023
        for result in [neon, warm] {
            #expect(result.luma.allSatisfy { $0 & 63 == 0 && yCodes.contains(Int($0 >> 6)) })
            #expect(result.chroma.allSatisfy { $0 & 63 == 0 && uvCodes.contains(Int($0 >> 6)) })
        }
    }

    @Test func appLibraryContainsEveryConfiguredKernel() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let library = try #require(device.makeDefaultLibrary())
        let configuredKernels =
            AVAILABLE_STYLES.filter { $0 != NO_STYLE } +
            AVAILABLE_EFFECTS.filter { $0 != NO_EFFECT } +
            ["imprint"]

        for configuredName in configuredKernels {
            let functionName = configuredName.lowercased()
            let function = try #require(
                library.makeFunction(name: functionName),
                "Missing Metal function '\(functionName)'"
            )
            _ = try device.makeComputePipelineState(function: function)
        }
    }
}

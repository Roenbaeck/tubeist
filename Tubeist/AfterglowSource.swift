import Metal

/// A read-only luma pyramid lets the shader measure light at several scales
/// without sampling pixels other threads are writing back into the camera frame.
struct AfterglowSource {
    private(set) var texture: MTLTexture?

    mutating func prepare(from luma: MTLTexture, commandBuffer: MTLCommandBuffer) -> Bool {
        if texture?.width != luma.width || texture?.height != luma.height || texture?.pixelFormat != luma.pixelFormat {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: luma.pixelFormat, width: luma.width, height: luma.height, mipmapped: true
            )
            // Even at 2160p the widest glow samples only through level six.
            descriptor.mipmapLevelCount = min(descriptor.mipmapLevelCount, 7)
            descriptor.storageMode = .private
            descriptor.usage = .shaderRead
            texture = luma.device.makeTexture(descriptor: descriptor)
        }
        guard let texture, let blit = commandBuffer.makeBlitCommandEncoder() else { return false }
        let origin = MTLOrigin(x: 0, y: 0, z: 0)
        blit.copy(from: luma, sourceSlice: 0, sourceLevel: 0, sourceOrigin: origin,
                  sourceSize: MTLSize(width: luma.width, height: luma.height, depth: 1),
                  to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: origin)
        if texture.mipmapLevelCount > 1 { blit.generateMipmaps(for: texture) }
        blit.endEncoding()
        return true
    }
}

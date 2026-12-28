@unsafe @preconcurrency internal import Metal
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfacePlanes: Sendable {
    let positions: any MTLTexture
    let normals: any MTLTexture
    let identities: any MTLTexture
    let depth: any MTLTexture
    private let counts: any MTLTexture

    init(width: Int, height: Int, storage: MTLStorageMode = .private, on device: any MTLDevice) throws(RenderingError) {
        func plane(_ format: MTLPixelFormat, _ label: String, usage: MTLTextureUsage = [.renderTarget, .shaderRead], storage: MTLStorageMode) throws(RenderingError) -> any MTLTexture {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = (usage, storage)
            return try device.texture(descriptor, label: "Viewport.\(label)")
        }
        positions = try plane(.rgba32Float, "Positions", storage: storage)
        normals = try plane(.rgba16Float, "Normals", storage: storage)
        identities = try plane(.rg32Uint, "Identities", storage: storage)
        depth = try plane(.depth32Float, "Depth", storage: .private)
        counts = try plane(.rgba32Uint, "Counts", usage: .renderTarget, storage: .memoryless)
    }

    var kept: [any MTLAllocation] { [positions, normals, identities, depth] }

    func descriptor(counting: Bool, empty: Float) -> sending MTL4RenderPassDescriptor {
        let descriptor = MTL4RenderPassDescriptor()
        let targets = [(positions, MTLStoreAction.store), (normals, .store), (identities, .store)] + (counting ? [(counts, .dontCare)] : [])
        targets.enumerated().forEach { index, target in
            descriptor.colorAttachments[index]?.texture = target.0
            descriptor.colorAttachments[index]?.loadAction = .clear
            descriptor.colorAttachments[index]?.storeAction = target.1
            descriptor.colorAttachments[index]?.clearColor = MTLClearColorMake(0, 0, 0, 0)
        }
        descriptor.depthAttachment.texture = depth
        descriptor.depthAttachment.loadAction = .clear
        descriptor.depthAttachment.storeAction = .store
        descriptor.depthAttachment.clearDepth = Double(empty)
        return descriptor
    }
}

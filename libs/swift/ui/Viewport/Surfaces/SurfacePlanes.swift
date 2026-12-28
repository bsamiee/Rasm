internal import Algorithms
internal import Effects
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class SurfaceMemory: Sendable {
    private let held = Mutex<(any MTLHeap)?>(nil)

    func textures(_ descriptors: [MTLTextureDescriptor], on device: any MTLDevice) throws(RenderingError) -> [any MTLTexture] {
        let sizes = descriptors.map { descriptor in device.heapTextureSizeAndAlign(descriptor: descriptor) }
        let ends = sizes.reductions(0) { end, size in (end + size.align - 1) / size.align * size.align + size.size }
        let heap = try self.heap(holding: ends[sizes.count], on: device)
        return try zip(descriptors, zip(sizes, ends.dropFirst())).map { descriptor, place throws(RenderingError) in
            switch heap.makeTexture(descriptor: descriptor, offset: place.1 - place.0.size) {
            case let texture?: return texture
            case nil: throw .unavailable(.texture(width: descriptor.width, height: descriptor.height))
            }
        }
    }

    private func heap(holding bytes: Int, on device: any MTLDevice) throws(RenderingError) -> any MTLHeap {
        try held.withLock { held throws(RenderingError) in
            switch held {
            case let heap? where (heap.size / 4)...heap.size ~= bytes: return heap
            case nil, .some:
                let heap = try device.heap(bytes: held == nil ? bytes : bytes + bytes / 4, label: "Viewport.Surfaces")
                held = heap
                return heap
            }
        }
    }
}

struct SurfacePlanes: Sendable {
    let positions: any MTLTexture
    let normals: any MTLTexture
    let identities: any MTLTexture
    let depth: any MTLTexture
    let colors: (any MTLTexture)?
    private let counts: any MTLTexture

    init(_ planes: [any MTLTexture], on device: any MTLDevice) throws(RenderingError) {
        (positions, normals, identities, depth, colors) = (planes[0], planes[1], planes[2], planes[3], planes.dropFirst(4).first)
        counts = try device.texture(Self.descriptor(.rgba32Uint, width: planes[0].width, height: planes[0].height, usage: .renderTarget, storage: .memoryless), label: "Viewport.Counts")
    }

    static func descriptors(width: Int, height: Int, isColored: Bool = false, storage: MTLStorageMode = .private) -> [MTLTextureDescriptor] {
        let read = [MTLPixelFormat.rgba32Float, .rgba16Float, .rg32Uint].map { format in descriptor(format, width: width, height: height, storage: storage) }
        return read + ([.depth32Float] + (isColored ? [.rgba16Float] : [])).map { format in descriptor(format, width: width, height: height) }
    }

    static func descriptor(_ format: MTLPixelFormat, width: Int, height: Int, usage: MTLTextureUsage = [.renderTarget, .shaderRead], storage: MTLStorageMode = .private) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (descriptor.usage, descriptor.storageMode) = (usage, storage)
        return descriptor
    }

    func pass(counting: Bool, empty: Float) -> sending MTL4RenderPassDescriptor {
        let descriptor = MTL4RenderPassDescriptor()
        let own = colors.map { colors in [(colors, MTLStoreAction.store)] } ?? []
        let targets = [(positions, MTLStoreAction.store), (normals, .store), (identities, .store)] + (counting || colors != nil ? [(counts, .dontCare)] : []) + own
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Camera {
    public func depth(of positions: any MTLTexture, in graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        let texture = try graph.texture(SurfacePlanes.descriptor(.depth32Float, width: positions.width, height: positions.height), label: "Viewport.Depth")
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = texture
        descriptor.depthAttachment.loadAction = .dontCare
        descriptor.depthAttachment.storeAction = .store
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "viewport_fullscreen_vertex", fragment: "viewport_scene_depth", library: .bundle(EffectLibrary.bundle)), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: [.texture(0): .texture(positions), .buffer(0): .value(try view(of: positions))],
            state: RenderState(depthStencil: try positions.device.depthStencilState(.always, writes: true)))
        return (texture, .render(descriptor: descriptor, label: "Viewport.Depth") { draw })
    }
}

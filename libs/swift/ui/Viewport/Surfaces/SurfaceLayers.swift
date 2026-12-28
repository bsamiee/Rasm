internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SurfaceLayers: Equatable, Sendable {
    public static let xray = Self(castsShade: true, facing: 0.1, rim: 2, ordered: 0)
    public static let glass = Self(facing: 0.4, rim: 3, stain: 1)

    struct Subject: Equatable {
        let objects: Set<Int>?
        let keepsSurfaces: Bool
        var castsShade = false

        func holds(_ object: Int) -> Bool { objects?.contains(object) ?? true }
    }

    public var objects: Set<Int>? = nil
    public var keepsSurfaces: Bool = false
    public var castsShade: Bool = false
    public var tint: SIMD4<Float> = .one
    public var facing: Float = 1
    public var rim: Float = 1
    public var focus: Int? = nil
    public var others: Float = 0.25
    public var hidden: Float = 0
    public var fade: Float = .infinity
    public var bias: Float = 0.001
    public var stain: Float = .infinity
    public var ordered: Int = 4
    public var falloff: Float = 0
    public var rest: Float = 1

    var subject: Subject { Subject(objects: objects, keepsSurfaces: keepsSurfaces, castsShade: castsShade) }

    func record(focusing parts: Range<UInt32>, colors: UInt32) -> viewport_layers {
        viewport_layers(
            tint: tint, facing: facing, rim: rim, focus: parts.lowerBound, focused: UInt32(parts.count), others: others, hidden: hidden, fade: fade, bias: bias, stain: stain,
            ordered: UInt32(min(max(0, ordered), Int(viewport_most_layers))), falloff: falloff, rest: rest, colors: colors)
    }
}

struct LayerPlanes: Sendable {
    private let held: [any MTLTexture]

    init(width: Int, height: Int, on device: any MTLDevice) throws(RenderingError) {
        held = try [MTLPixelFormat.rgba32Uint, .rgba32Uint, .rgba32Float, .rgba32Float, .r32Float].map { format throws(RenderingError) in
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = (.renderTarget, .memoryless)
            return try device.texture(descriptor, label: "Viewport.Layers")
        }
    }

    func descriptor(over picture: any MTLTexture) -> sending MTL4RenderPassDescriptor {
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.colorAttachments[0].texture = picture
        (descriptor.colorAttachments[0].loadAction, descriptor.colorAttachments[0].storeAction) = (.load, .store)
        held.enumerated().forEach { index, texture in
            descriptor.colorAttachments[index + 1].texture = texture
            (descriptor.colorAttachments[index + 1].loadAction, descriptor.colorAttachments[index + 1].storeAction) = (.clear, .dontCare)
            descriptor.colorAttachments[index + 1].clearColor = MTLClearColorMake(0, 0, 0, 0)
        }
        return descriptor
    }
}

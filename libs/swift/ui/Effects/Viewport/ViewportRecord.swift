internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportSurfaces: Sendable {
    public let worldPosition: any MTLTexture
    public var worldNormal: (any MTLTexture)? = nil
    public var identity: (any MTLTexture)? = nil

    public init(depth: any MTLTexture, worldNormal: (any MTLTexture)? = nil, identity: (any MTLTexture)? = nil) {
        self.init(worldPosition: depth, worldNormal: worldNormal, identity: identity)
    }

    var places: (position: (any MTLTexture)?, depth: (any MTLTexture)?) { worldPosition.pixelFormat.isDepth ? (nil, worldPosition) : (worldPosition, nil) }

    var textures: [(any MTLTexture)?] { [places.position, worldNormal, identity, places.depth] }

    var faceted: Self { Self(worldPosition: worldPosition, identity: identity) }
}

public protocol ViewportRecord: ShaderRecord {}

extension ViewportRecord { public static var library: Pass.Library { .bundle(EffectLibrary.bundle) } }

extension ViewportRecord where Self: BitwiseCopyable {
    func pass(
        _ function: String = Self.function, into target: any MTLTexture, reading screen: [(any MTLTexture)?], tables: [(any MTLTexture)?] = [], masks: [any MTLTexture] = [],
        constants: FunctionConstants = [:], arguments: [Pass.Argument] = []
    ) throws(RenderingError) -> Pass {
        try target.requireExtent(of: screen.compactMap(\.self) + masks)
        let textures: [(any MTLTexture)?] = [target] + screen + tables + masks
        return EffectLibrary.pass(function, textures: textures, buffers: [.value(self)] + arguments, constants: constants)
    }
}

protocol CameraRecord: ViewportRecord { var camera: shading_camera_view { get set } }

extension CameraRecord {
    func seen(from camera: Camera, in target: any MTLTexture) throws(RenderingError) -> Self {
        let view = try camera.view(of: target)
        return with { $0.camera = view }
    }
}

// --- [DEPTH] ---------------------------------------------------------------------------

extension Camera {
    func depthState(on device: any MTLDevice, clip: MTLDepthClipMode = .clip) throws(RenderingError) -> RenderState {
        RenderState(depthStencil: try viewportDepthState(on: device, comparing: order.test.compare), depthClip: clip)
    }

    public func depth(of positions: any MTLTexture, in graph: inout PassGraph) throws(RenderingError) -> (texture: any MTLTexture, pass: Pass) {
        let texture = try graph.effectTexture(like: positions, format: .depth32Float, label: "Viewport.Depth", usage: [.renderTarget, .shaderRead])
        let descriptor = MTL4RenderPassDescriptor()
        descriptor.depthAttachment.texture = texture
        descriptor.depthAttachment.loadAction = .dontCare
        descriptor.depthAttachment.storeAction = .store
        let state = RenderState(depthStencil: try viewportDepthState(on: positions.device, comparing: .always, writes: true))
        let draw = Pass.RenderCommand.draw(
            .functions(vertex: "viewport_fullscreen_vertex", fragment: "viewport_scene_depth", library: .bundle(EffectLibrary.bundle)), .primitives(.triangle, vertexCount: 3),
            fragmentBindings: [.texture(0): .texture(positions), .buffer(0): .value(try view(of: positions))], state: state)
        return (texture, .render(descriptor: descriptor, label: "Viewport.Depth") { draw })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

func viewportDirection(_ vector: SIMD3<Float>) throws(RenderingError) -> SIMD3<Float> {
    let scale = simd_reduce_max(simd_abs(vector))
    return switch scale {
    case Float.leastNonzeroMagnitude...Float.greatestFiniteMagnitude where vector.x.isFinite && vector.y.isFinite && vector.z.isFinite: simd_normalize(vector / scale)
    default: throw .unmet(.parameters)
    }
}

func viewportDirection(_ vector: packed_float3) throws(RenderingError) -> packed_float3 { packed_float3(try viewportDirection(SIMD3(vector.x, vector.y, vector.z))) }

func held(_ value: Float, in range: ClosedRange<Float>) -> Float { Swift.min(Swift.max(value, range.lowerBound), range.upperBound) }

func viewportDepthState(on device: any MTLDevice, comparing: MTLCompareFunction, writes: Bool = false) throws(RenderingError) -> any MTLDepthStencilState {
    let descriptor = MTLDepthStencilDescriptor()
    descriptor.depthCompareFunction = comparing
    descriptor.isDepthWriteEnabled = writes
    return switch device.makeDepthStencilState(descriptor: descriptor) {
    case let state?: state
    case nil: throw .unavailable(.depthStencilState)
    }
}

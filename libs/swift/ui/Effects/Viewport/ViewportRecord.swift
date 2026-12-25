internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ViewportSurfaces: Sendable {
    public let worldPosition: any MTLTexture
    public let worldNormal: any MTLTexture

    var textures: [any MTLTexture] { [worldPosition, worldNormal] }
}

public protocol ViewportRecord: Sendable {}

extension ViewportRecord {
    public func with(_ edit: (inout Self) -> Void) -> Self {
        var record = self
        edit(&record)
        return record
    }
}

extension ViewportRecord where Self: BitwiseCopyable {
    func pass(
        _ function: String, into target: any MTLTexture, reading screen: [any MTLTexture], tables: [any MTLTexture] = [], masks: [any MTLTexture] = [], constants: FunctionConstants = [:],
        arguments: [Pass.Argument] = []
    ) throws(RenderingError) -> Pass {
        try requireMatchingExtent(screen + masks, as: target)
        return EffectLibrary.pass(function, textures: [target] + screen + tables + masks, buffers: [.value(self)] + arguments, constants: constants)
    }
}

protocol CameraRecord: ViewportRecord { var camera: ViewCameraRecord { get set } }

extension CameraRecord { func seen(from camera: ViewportCamera) -> Self { with { $0.camera = camera.uniforms } } }

// --- [OPERATIONS] ----------------------------------------------------------------------

func requireMatchingExtent(_ textures: [any MTLTexture], as target: any MTLTexture) throws(RenderingError) {
    try RenderingError.require(textures.allSatisfy { texture in texture.width == target.width && texture.height == target.height }, .matchingExtent)
}

func viewportDirection(_ vector: SIMD3<Float>) throws(RenderingError) -> SIMD3<Float> {
    let scale = simd_reduce_max(simd_abs(vector))
    return switch scale {
    case Float.leastNonzeroMagnitude...Float.greatestFiniteMagnitude where vector.x.isFinite && vector.y.isFinite && vector.z.isFinite: simd_normalize(vector / scale)
    default: throw .unmet(.parameters)
    }
}

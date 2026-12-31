public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct MotionLayer: Sendable {
    public var picture: any MTLTexture
    public var record: imaging_motion_layer

    public init(_ picture: any MTLTexture, field: shading_motion_field, corner: SIMD2<Float> = .zero, extent: SIMD2<Float> = .one, share: Float = 1, join: imaging_motion_join = .over) {
        self.picture = picture
        record = imaging_motion_layer(field: field, corner: corner, extent: extent, share: share, join: join)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [MotionLayer] {
    public func plan(over seconds: Float, into joined: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(count <= Int(imaging_motion_layer_limit), .capacity(count, limit: Int(imaging_motion_layer_limit)))
        let (pictures, records) = (try imaging_motion_role.layer.numbering(map(\.picture)), map(\.record))
        return unsafe Pass.Plan(imaging_motion_layers_plan, sampling: pictures, writing: [.joined: joined]) { arena in
            unsafe imaging_motion_stack(layers: arena.buffer(records), count: UInt32(records.count), seconds: seconds)
        }
    }
}

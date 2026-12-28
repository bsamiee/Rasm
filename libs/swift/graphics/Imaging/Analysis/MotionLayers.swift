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
        let reading = try imaging_motion_role_layer.resources(following: map(\.picture))
        let records = map(\.record)
        return Pass.Plan(reading: reading, writing: [imaging_motion_role_joined: .texture(joined)], library: .imaging) { request, storage, size, refusal in
            records.withUnsafeBufferPointer { layers in
                unsafe withUnsafePointer(to: imaging_motion_stack(layers: layers.baseAddress, count: UInt32(layers.count), seconds: seconds)) { stack in
                    unsafe imaging_motion_layers_plan(stack, request, storage, size, refusal)
                }
            }
        }
    }
}

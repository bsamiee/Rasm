public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [imaging_pose] {
    public func plan(
        of picture: any MTLTexture, objects: any MTLTexture, camera: (any MTLTexture)? = nil, field: shading_motion_field = .init(), plate: (any MTLTexture)? = nil,
        into shown: any MTLTexture, on stream: Pass.Plan.Stream, step: Int, interval: Float
    ) -> Pass.Plan {
        let read: [imaging_pose_role: (any MTLTexture)?] = [.picture: picture, .objects: objects, .camera: camera, .plate: plate]
        return Pass.Plan(reading: read.mapValues { texture in texture.map { .texture($0) } }, writing: [.shown: .texture(shown)], stream: stream, step: step, library: .imaging) {
            request, storage, size, refusal in
            self.withUnsafeBufferPointer { poses in
                unsafe withUnsafePointer(to: imaging_pose_hold(poses: poses.baseAddress, count: UInt32(poses.count), frame: UInt32(clamping: step), camera: field, interval: interval)) { hold in
                    unsafe imaging_pose_hold_plan(hold, request, storage, size, refusal)
                }
            }
        }
    }
}

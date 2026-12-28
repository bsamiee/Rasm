public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import ReconstructionLayout
public import Rendering
public import ShadingLayout
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHUTTER]

extension imaging_shutter {
    public static func rotary(degrees angle: Double = 180, framesPerSecond rate: Double = 24) -> Self {
        var shutter = Self.cine
        shutter.seconds = Float(angle / 360 / rate)
        return shutter
    }
}

// --- [CAMERA]

extension shading_camera_pose {
    fileprivate var turn: simd_quatf {
        let (right, up, backward, _) = view_to_world.rows
        return simd_quatf(simd_float3x3(simd_make_float3(right), simd_make_float3(up), simd_make_float3(backward)))
    }
}

extension reconstruction_frame_motion {
    private static let widestStep: Float = .pi / 90
    private static let mostPoses: Float = 128

    public func parted(over exposure: imaging_shutter, after interval: Float) -> (traveled: Self, poses: [packed_float4x4]) {
        let lens = current.camera.lens
        switch lens.kind {
        case .rectilinear where !shading_camera_bends(lens.distortion):
            let turn = current.camera.turn.inverse * previous.turn
            let span = imaging_shutter_span(exposure, SIMD2(0, 1))
            let shares = SIMD2(span.x, span.y) / -interval
            let whole: Float = 2 * acos(min(abs(turn.real), 1))
            let turned: Float = whole * abs(shares.y - shares.x)
            let steps: Float = (turned / Self.widestStep).rounded(.up)
            let last: Float = min(max(steps, 1), Self.mostPoses - 1)
            let poses = (0...Int(last)).map { index in
                let share: Float = shares.x + (shares.y - shares.x) * Float(index) / last
                return imaging_camera_turned(lens, simd_slerp(simd_quatf(ix: 0, iy: 0, iz: 0, r: 1), turn, share).vector)
            }
            var traveled = self
            (traveled.previous.view_to_world.rows.0, traveled.previous.view_to_world.rows.1, traveled.previous.view_to_world.rows.2) = (
                current.camera.view_to_world.rows.0, current.camera.view_to_world.rows.1, current.camera.view_to_world.rows.2
            )
            return (traveled, poses)
        default: return (self, [])
        }
    }
}

// --- [EXPOSURE]

extension imaging_motion_blur {
    public init(
        through shutter: imaging_shutter, following motion: shading_motion_field = .init(), depth: shading_camera_depth = .init(), light: SIMD2<Float> = SIMD2(0, 1), discontinuity: Float = 0.01,
        reach: Float = 0.06, taps: UInt32 = 24, seed: shading_random_seed = .init()
    ) { self.init(shutter: shutter, motion: motion, depth: depth, light: light, discontinuity: discontinuity, reach: reach, taps: taps, poses: 0, seed: seed) }

    public func plan(
        of scene: any MTLTexture, turning poses: [packed_float4x4] = [], reading measures: [imaging_motion_blur_role: (any MTLTexture)?] = [:], into picture: any MTLTexture
    ) -> Pass.Plan {
        let read = measures.merging([.scene: scene]) { _, light in light }
        return plan(turning: poses, reading: read.mapValues { held in held.map { texture in .texture(texture) } }, writing: [.picture: .texture(picture)])
    }

    public func plan(
        size: SIMD2<Int>? = nil, turning poses: [packed_float4x4] = [], reading: [imaging_motion_blur_role: Pass.Plan.Resource?], from origin: shading_kernel_origin = .init(),
        in whole: shading_kernel_origin = .init(), writing: [imaging_motion_blur_role: Pass.Plan.Resource] = [:], making: Set<imaging_motion_blur_role> = []
    ) -> Pass.Plan {
        var record = self
        record.poses = UInt32(clamping: poses.count)
        return Pass.Plan(size: size, reading: reading, writing: writing, making: making, library: .imaging) { [record] request, storage, size, refusal in
            poses.withUnsafeBufferPointer { poses in
                unsafe withUnsafePointer(to: imaging_motion_blur_scene(blur: record, poses: poses.baseAddress, origin: origin, whole: whole)) { scene in
                    unsafe imaging_motion_blur_plan(scene, request, storage, size, refusal)
                }
            }
        }
    }
}

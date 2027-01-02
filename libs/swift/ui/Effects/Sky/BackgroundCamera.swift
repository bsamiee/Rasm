internal import Encoding
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct BackgroundCamera: Equatable, Sendable {
    public var direction: SIMD3<Float> = SIMD3(0, 0, 1)
    public var verticalFieldOfView: Angle = .degrees(50)

    public func parameters(width: Int, height: Int) throws(RenderingError) -> shading_camera_pose {
        let length = simd.length(direction)
        let forward = length.isFinite && length > 0 ? direction / length : SIMD3(0, 0, 1)
        let level = simd.cross(SIMD3(0, 1, 0), forward)
        let right = simd.length_squared(level) > 1e-8 ? simd.normalize(level) : SIMD3(1, 0, 0)
        var lens = CameraLens.perspective(height: simd_clamp(verticalFieldOfView.radians, Double.ulpOfOne, Double.pi.nextDown)).projection
        try RenderingError.require(min(width, height) > 0 && max(width, height) <= Int(UInt32.max), .parameters)
        (lens.width, lens.height) = (UInt32(width), UInt32(height))
        lens.size.x = lens.size.y * Float(width) / Float(height)
        return shading_camera_pose(view_to_world: packed_float4x4(rows: (SIMD4(right, 0), SIMD4(simd.cross(forward, right), 0), SIMD4(-forward, 0), SIMD4(0, 0, 0, 1))), lens: lens)
    }
}

public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Lens_glass { public static let clear = Self(rings: 0, ring_depth: 0, density: 0, closing: 1, dust: 0, speck: 0.1, seed: .init()) }

extension imaging_defocus {
    public init(
        through lens: Lens, glass: Lens_glass = .clear, sharp zone: SIMD2<Float> = .zero, strength: SIMD2<Float> = .one, channels: SIMD4<Float> = .one, radius: Float = 0, limit: Float,
        highlights: Float = 0, detail: Float = 12, time: Float = 0, border: metal_wrap_mode_code = .clamp
    ) {
        self.init(
            lens: lens, glass: glass, zone: .init(x: zone.x, y: zone.y), strength: .init(x: strength.x, y: strength.y),
            channel_scale: .init(x: channels.x, y: channels.y, z: channels.z, w: channels.w), radius: radius, limit: limit, highlights: highlights, detail: detail, time: time, border: border)
    }

    public func plan(
        of scene: any MTLTexture, following fields: Data = Data(), over pictures: [any MTLTexture] = [], reading measures: [imaging_defocus_role: any MTLTexture] = [:], into picture: any MTLTexture
    ) -> Pass.Plan {
        let followed = pictures.enumerated().compactMap { index, texture in
            imaging_defocus_role(rawValue: imaging_defocus_role.followed.rawValue + UInt32(index)).map { role in (role, texture) }
        }
        let bound = measures.merging(followed) { stated, _ in stated }.merging([.scene: scene]) { _, light in light }
        return Pass.Plan(reading: bound.mapValues { texture in .texture(texture) }, writing: [.picture: .texture(picture)], library: .imaging) { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_defocus_shot(fields: chain.isEmpty ? nil : chain.baseAddress, defocus: self)) { shot in unsafe imaging_defocus_plan(shot, request, storage, size, refusal) }
            }
        }
    }
}

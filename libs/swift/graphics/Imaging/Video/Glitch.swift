internal import Color
public import Foundation
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Glitch {
    public static let shifted: Self = {
        var glitch = Self()
        (glitch.heading, glitch.lean, glitch.follow) = (SIMD2(1, 0), .init(x: 1, y: 0, z: -1), .init(x: 1, y: 1, z: 1))
        (glitch.shift, glitch.aspect, glitch.divided, glitch.stops, glitch.wrap) = (SIMD2(0.02, 0), 1, 0.5, 4, .clamp)
        glitch.light = .init(Gamut.sRGB.luminanceWeights)
        return glitch
    }()

    public func plan(
        of picture: any MTLTexture, following motion: (any MTLTexture)? = nil, driven fields: Data = Data(), over pictures: [any MTLTexture] = [], into torn: any MTLTexture,
        moves: (any MTLTexture)? = nil
    ) -> Pass.Plan {
        let read: [imaging_glitch_role: (any MTLTexture)?] = [.picture: picture, .motion: motion]
        let written: [imaging_glitch_role: (any MTLTexture)?] = [.torn: torn, .moves: moves]
        let followed = pictures.enumerated().compactMap { index, texture in
            imaging_glitch_role(rawValue: imaging_glitch_role.followed.rawValue + UInt32(index)).map { role in (role, texture) }
        }
        return Pass.Plan(
            reading: read.compactMapValues(\.self).merging(followed) { own, _ in own }.mapValues { .texture($0) }, writing: written.compactMapValues(\.self).mapValues { .texture($0) },
            library: .imaging
        ) { request, storage, size, refusal in
            unsafe fields.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_glitch(glitch: self, fields: chain.isEmpty ? nil : chain.baseAddress)) { asked in unsafe imaging_glitch_plan(asked, request, storage, size, refusal) }
            }
        }
    }
}

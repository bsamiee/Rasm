internal import Foundation
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BlockGlitch: DrawnEffect {
    public var damage: Glitch = .shifted
    public var blocks: Scatter = Scatter(spacing: 0.035, size: 0.0175, density: Varying(0.18, follows: .clusters(), least: 0.2), evenness: 0.75, levels: 3, growth: 1)
    public var rate: Double = 12
    public var motion: (any MTLTexture)? = nil

    public static func == (left: Self, right: Self) -> Bool {
        identical(left.damage, right.damage) && left.blocks == right.blocks && left.rate == right.rate && left.motion.map { ObjectIdentifier($0) } == right.motion.map { ObjectIdentifier($0) }
    }

    public var drivers: EffectDriver { rate > 0 ? blocks.drivers.union(.clock) : blocks.drivers }
    public var withoutFlashes: Self { with { glitch in glitch.rate = 0 } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let side = Float(max(frame.context.pixelLength, min(frame.bounds.width, frame.bounds.height)))
        var glitch = damage
        glitch.blocks = blocks.record(at: frame.context.time, stream: Glitch.self).elements
        glitch.blocks.spacing = max(glitch.blocks.spacing, Float(frame.context.pixelLength) / side)
        glitch.blocks.seed.draw = frame.context.period(rate)
        let slid = abs(glitch.tear) + abs(glitch.drift) + abs(glitch.ragged) + simd_length(glitch.split)
        let moved = side * (simd_abs(glitch.shift) * max(1, abs(glitch.follow.x), abs(glitch.follow.y), abs(glitch.follow.z)) + slid)
        return EffectDraw(
            PictureFunction.glitch, glitch, members: blocks.members(at: \Glitch.blocks, in: frame), reach: CGSize(width: CGFloat(moved.x), height: CGFloat(moved.y)), reads: [motion].compactMap(\.self)
        )
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let followed = motion.map { picture in FieldPicture.texture(picture) }
        try draw(in: frame).encode(source: textures.content(), destination: textures.destination, in: frame, into: &graph, image: followed, limit: textures.limit)
    }
}

@MemberwiseInit(.public) public struct SavedPicture: ComputeEffect, Equatable {
    public var saves: [imaging_jpeg_copy]

    public init(quality: Double = 0.75, color: Jpeg_color_code = .yCbCr420, generations: Int = 1, codedSize: SIMD2<Int>? = nil) {
        let percent = Int32((100 * (quality.isFinite ? min(max(quality, 0.01), 1) : 0.05)).rounded())
        let size = SIMD2<UInt32>(clamping: codedSize ?? .zero)
        let save = imaging_jpeg_copy(save: .init(coding: .init(quality: percent, color: color), left: 0, top: 0), width: size.x, height: size.y)
        self.init(saves: Array(repeating: save, count: max(0, generations)))
    }

    public static func == (left: Self, right: Self) -> Bool { left.saves.count == right.saves.count && zip(left.saves, right.saves).allSatisfy(identical) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(.srgb, in: frame, into: &graph)
        let saved = try saves.isEmpty ? picture : graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Saved")
        try graph.encode(saves.isEmpty ? [] : [.plan(saves.plan(of: picture, into: saved))])
        try textures.present(saved, as: encoding, in: frame, into: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectContext {
    internal func period(_ rate: Double) -> UInt32 {
        let duration = Double(UInt64(UInt32.max) + 1)
        let wrapped = floor(time * max(0, rate)).truncatingRemainder(dividingBy: duration)
        return wrapped.isFinite ? UInt32(wrapped < 0 ? duration + wrapped : wrapped) : 0
    }
}

extension SurfaceEffect where Self == BlockGlitch { public static var blockGlitch: Self { Self() } }

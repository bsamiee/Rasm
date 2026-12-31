public import Effects
internal import Foundation
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct Halo: DrawnEffect {
    private enum CodingKeys: String, CodingKey { case radius, color }

    private struct Varied: DrawnEffect {
        let halo: Halo

        var authoredColors: [EffectColor] { halo.authoredColors }

        func draw(in frame: EffectFrame) -> EffectDraw { halo.draw(in: frame, following: Following(.ramp(from: .zero, to: SIMD3(1, 0, 0)))) }
    }

    public static let shaders = ShaderBundle(.module, digest: shaderInterfaceDigest)

    public let storage: RecordStorage<Ring>
    public var radius: EffectLength
    public var color: EffectColor

    public init(radius: EffectLength = 24, color: EffectColor = .white) throws(RenderingError) {
        storage = try RecordStorage<Ring>(fields: [.init("radius", \.radius), .init("color", \.color)])
        (self.radius, self.color) = (radius, color)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(radius: values.decode(EffectLength.self, forKey: .radius), color: values.decode(EffectColor.self, forKey: .color))
    }

    public var authoredColors: [EffectColor] { [color] }
    public var varied: some DrawnEffect { Varied(halo: self) }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.radius == rhs.radius && lhs.color == rhs.color }

    public func draw(in frame: EffectFrame) -> EffectDraw { draw(in: frame, following: nil) }

    private func draw(in frame: EffectFrame, following: Following?) -> EffectDraw {
        let distance = Varying(frame.points(radius), follows: following)
        let record = Ring(radius: distance.value, color: color.displayP3(in: frame.context))
        let members = distance.members(at: \Ring.radius, storage: storage)
        return EffectDraw(record, in: Self.shaders, storage: storage, members: members)
    }
}

public struct Ring: BitwiseCopyable, Sendable {
    public let radius: Float
    public let color: SIMD4<Float>

    public init(radius: Double, color: SIMD4<Float>) { (self.radius, self.color) = (Float(radius), color) }

    public var diameter: Float { 2 * radius }
}

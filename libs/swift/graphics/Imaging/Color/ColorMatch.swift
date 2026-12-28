public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ColorMatch: Sendable {
    @MemberwiseInit(.public) public struct Fit: Equatable, Sendable {
        public var rounds: Int = 12
        public var size: Int = 25
        public var smoothing: Int = 2
        public var seed: UInt32 = 0
        public var adaptation: Float = 0.75
        public var span: Float = 1.25
        public var clipping: Float = 0.98
    }

    public var settings: Color_match
    public var protection: (any MTLTexture)?
    private let lattice: any MTLTexture

    // --- [FITTING]

    public static func fit(
        source: any MTLTexture, references: [any MTLTexture], by fit: Fit = Fit(), settings: Color_match = .standard, protection: (any MTLTexture)? = nil
    ) throws(RenderingError) -> (match: Self, passes: [Pass]) {
        try RenderingError.requireCompatible(references, source)
        try RenderingError.require(0...256 ~= fit.rounds, .capacity(fit.rounds, limit: 256))
        try RenderingError.require(
            !references.isEmpty && 2...128 ~= fit.size && 0...64 ~= fit.smoothing && 0...1 ~= fit.adaptation && fit.span > 0 && fit.span.isFinite && fit.clipping > 0, .parameters)
        let tables = try (0..<2).map { _ throws(RenderingError) in try ImageGPU.surface(source, width: fit.size * fit.size, height: fit.size, format: .rgba16Float) }
        let curve = try ImageGPU.surface(source, width: Int(match_bins), height: 1, format: .r32Float)
        let whole = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: curve.width, height: 1, depth: 1))
        let rounds = max(fit.rounds, 1)
        let matched = (0..<rounds).flatMap { round in
            let record = Pass.Argument.value(Color_match_round(round: UInt32(round), seed: fit.seed, adaptation: fit.rounds == 0 ? 0 : fit.adaptation, span: fit.span, clipping: fit.clipping))
            return [
                ImageGPU.kernel("color_match_curve", into: curve, reading: [source, references[round % references.count], tables[round % 2]], buffers: [record], grid: whole),
                ImageGPU.kernel("color_match_displaced", into: tables[(round + 1) % 2], reading: [tables[round % 2], curve], buffers: [record])
            ]
        }
        let smoothed = (rounds..<rounds + fit.smoothing).map { step in ImageGPU.kernel("color_match_smoothed", into: tables[(step + 1) % 2], reading: [tables[step % 2]]) }
        return (Self(settings: settings, protection: protection, lattice: tables[(rounds + fit.smoothing) % 2]), matched + smoothed)
    }

    // --- [APPLYING]

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let shares = [settings.strength, settings.tone, settings.color, settings.neutral_protection, settings.protection]
        try ImageGPU.match([source], target, sampling: [lattice] + [protection].compactMap(\.self))
        try RenderingError.require(
            shares.allSatisfy { share in 0...1 ~= share } && [settings.limit, settings.neutral_reach, settings.protected_reach].allSatisfy { $0 > 0 && $0.isFinite }, .parameters)
        return [ImageGPU.kernel("color_match_applied", into: target, reading: [source, lattice, protection], buffers: [.value(settings)])]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Color_match {
    public static let standard = Self(
        strength: 0.65, tone: 1, color: 1, limit: 0.25, neutral_protection: 0.75, neutral_reach: 0.03, protected_color: .init(x: 0.7, y: 0.05, z: 0.06), protected_reach: 0.1, protection: 0.75)
}

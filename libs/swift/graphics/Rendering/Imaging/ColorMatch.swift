public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

public struct ColorMatch: Sendable {
    public enum Fit: Equatable, Sendable {
        case statistics
        case transport(rounds: Int = 8, size: Int = 33, seed: UInt32 = 0, bins: Int = 128, samples: Int = 64, adaptation: Float = 0.75)
    }

    public var settings: ColorMatchParameters
    public var protection: (any MTLTexture)?
    private let model: any MTLTexture

    // --- [FITTING]

    public static func fit(
        source: any MTLTexture, reference: any MTLTexture, by fit: Fit = .statistics, settings: ColorMatchParameters = .standard, protection: (any MTLTexture)? = nil
    ) throws(RenderingError) -> (match: Self, passes: [Pass]) {
        try ImageGPU.requireCompatible([reference], source)
        let (model, passes): (any MTLTexture, [Pass]) =
            switch fit {
            case .statistics: try statistics(source, reference)
            case .transport(let rounds, let size, let seed, let bins, let samples, let adaptation):
                try transport(source, reference, rounds: rounds, size: size, seed: seed, bins: bins, samples: samples, adaptation: adaptation)
            }
        return (Self(settings: settings, protection: protection, model: model), passes)
    }

    private static func statistics(_ source: any MTLTexture, _ reference: any MTLTexture) throws(RenderingError) -> (any MTLTexture, [Pass]) {
        let model = try ImageGPU.surface(source, width: 64, height: 3)
        let observations = try ImageGPU.surface(source, width: 64, height: 4)
        let group = Pass.Grid.threadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        let passes = [
            ImageGPU.kernel("match_statistics", into: observations, reading: [source, reference], grid: group), ImageGPU.kernel("match_solve", into: model, reading: [observations], grid: group)
        ]
        return (model, passes)
    }

    private static func transport(
        _ source: any MTLTexture, _ reference: any MTLTexture, rounds: Int, size: Int, seed: UInt32, bins: Int, samples: Int, adaptation: Float
    ) throws(RenderingError) -> (any MTLTexture, [Pass]) {
        try RenderingError.require(0...64 ~= rounds, .capacity(rounds, limit: 64))
        try RenderingError.require(2...128 ~= size && 2...1_024 ~= bins && 1...1_024 ~= samples && 0...1 ~= adaptation, .parameters)
        let device = source.device
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        (descriptor.width, descriptor.height, descriptor.depth) = (size, size, size)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let lattice = try device.texture(descriptor, label: "Imaging.ColorTransport")
        let scratch = try device.texture(descriptor, label: "Imaging.ColorTransportScratch")
        let curve = try ImageGPU.surface(source, width: bins, height: 1, format: .r32Float)
        let histogram = try device.buffer(of: SIMD2<UInt32>.self, count: bins, label: "Imaging.ColorTransportHistogram")
        let tables = rounds.isMultiple(of: 2) ? [scratch, lattice] : [lattice, scratch]
        let extent = SIMD2(UInt32(min(samples, max(source.width, reference.width))), UInt32(min(samples, max(source.height, reference.height))))
        let grid = Pass.Grid.threads(MTLSize(width: Int(extent.x), height: Int(extent.y), depth: 1))
        let distributions = (0..<rounds).flatMap { round -> [Pass] in
            let record = Pass.Argument.value(ColorTransportParameters(samples: extent, bins: UInt32(bins), round: UInt32(round), seed: seed, adaptation: adaptation))
            let current = tables[round % 2]
            return [
                Pass.fill(histogram, range: 0..<histogram.length, value: 0),
                Pass("transport_sample", bindings: Pass.bindings([source, reference, current], buffers: [.buffer(histogram), record]), library: .rendering, grid: grid),
                Pass("transport_accumulate", bindings: Pass.bindings([], buffers: [.buffer(histogram), record]), library: .rendering, grid: .threads(MTLSize(width: 2, height: 1, depth: 1))),
                ImageGPU.kernel("transport_curve", into: curve, buffers: [.buffer(histogram)]),
                ImageGPU.kernel("transport_remap", into: tables[(round + 1) % 2], reading: [current, curve], buffers: [record])
            ]
        }
        return (lattice, [ImageGPU.kernel("transport_identity", into: tables[0])] + distributions + [ImageGPU.kernel("transport_smooth", into: lattice, reading: [scratch])])
    }

    // --- [APPLYING]

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let masks = [protection].compactMap(\.self)
        try ImageGPU.match([source] + masks, target)
        try ImageGPU.requireDisjoint([model], from: target)
        let shares = [settings.strength, settings.tone, settings.color, settings.neutralProtection, settings.skinProtection]
        try RenderingError.require(shares.allSatisfy { share in 0...1 ~= share }, .parameters)
        let kernel =
            switch (model.textureType, protection) {
            case (.type3D, _): "transport_apply"
            case (_, nil): "match_apply"
            case (_, .some): "match_apply_protected"
            }
        return [ImageGPU.kernel(kernel, into: target, reading: [source, model] + masks, buffers: [.value(settings), ImageGPU.origin])]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorMatchParameters { public static let standard = Self(strength: 0.65, tone: 1, color: 1, neutralProtection: 0.75, skinProtection: 0.75) }

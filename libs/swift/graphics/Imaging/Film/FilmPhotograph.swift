internal import Algorithms
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FilmPhotograph: Sendable {
    public enum Exposure: Sendable {
        case photograph(leak: (any MTLTexture)? = nil)
        case layers
    }

    public enum Scale: Sendable {
        case frameWidth(micrometers: Float)
        case pixelPitch(micrometers: Float)
    }

    @MemberwiseInit(.public) public struct Stage: Sendable {
        public var grain: SIMD3<Float> = .zero
        public var seed: metal_seed_parameters = .init()
        public var damage: Film_damage? = nil
        public var marks: [Film_marks] = []
    }

    private static let longestTexel: Float = 60

    public let table: any MTLTexture
    public let scale: Scale
    public var camera: Stage = .init()
    public var print: Stage? = .init()
    public var flicker: Float = 0
    public var origin: metal_grid_origin = .init()
    public var exposure: Exposure = .photograph()

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let pixel =
            switch scale {
            case .frameWidth(let width): width / Float(target.width)
            case .pixelPitch(let pitch): pitch
            }
        try ImageGPU.match([source], target, sampling: [table])
        try FilmStock.requireTable(table)
        try RenderingError.require(pixel.isFinite && pixel > 0 && flicker.isFinite, .parameters)
        let light = try ImageGPU.surface(target, format: .rgba32Float)
        let record: Pass.Argument = .value(Film_exposure(flicker: flicker))
        let exposed =
            switch exposure {
            case .photograph(nil): run("film_exposure", into: light, reading: [source], buffers: [record])
            case .layers: run("film_layer_exposure", into: light, reading: [source], buffers: [record])
            case .photograph(let leak?): try exposurePass(source: source, leak: leak, into: light, record: record)
            }
        let negative = try stage(camera, Film_format(pixel: pixel, stage: .camera), after: ([exposed], light))
        let shown = try print.map { positive throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) in
            let paper = try ImageGPU.surface(target, format: .rgba16Float)
            return try stage(positive, Film_format(pixel: pixel, stage: .print), after: (negative.passes + [run("film_printing", into: paper, reading: [negative.texture])], paper))
        }
        let last = shown ?? negative
        let format = Film_format(pixel: pixel, stage: shown == nil ? .camera : .print)
        let screen = try ImageGPU.surface(target, format: .rgba16Float)
        let focused = try ImageGPU.surface(screen, format: .rgba16Float)
        let projected = run("film_projection", into: screen, reading: [last.texture], buffers: [.value(format)])
        let covered = ImageGPU.kernel("film_coverage", into: target, reading: [focused, source])
        return last.passes + [projected] + (try spread(screen, into: focused, by: .lens, format)) + [covered]
    }

    // --- [STAGES]

    private func exposurePass(source: any MTLTexture, leak: any MTLTexture, into light: any MTLTexture, record: Pass.Argument) throws(RenderingError) -> Pass {
        try ImageGPU.match([leak], light)
        return run("film_exposure_with_leak", into: light, reading: [source, leak], buffers: [record])
    }

    private func stage(_ settings: Stage, _ format: Film_format, after light: (passes: [Pass], texture: any MTLTexture)) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let developed = try developed(light, format)
        let grained = try settings.grain == .zero ? developed : grained(developed, settings, format)
        switch settings.damage {
        case nil: return grained
        case let damage?:
            var record = damage
            (record.format, record.origin, record.populations) = (format, origin, UInt32(settings.marks.count))
            try record.requireDrawable(settings.marks)
            let worn = try ImageGPU.surface(grained.texture, format: .rgba16Float)
            let head: [UInt8] = withUnsafeBytes(of: record) { unsafe Array($0) }
            let marks: [UInt8] = settings.marks.withUnsafeBytes { unsafe Array($0) }
            return (grained.passes + [run("film_damage", into: worn, reading: [grained.texture], buffers: [.bytes(head + marks)])], worn)
        }
    }

    private func developed(_ light: (passes: [Pass], texture: any MTLTexture), _ format: Film_format) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let soft = try ImageGPU.surface(light.texture, format: light.texture.pixelFormat)
        let formed = try ImageGPU.surface(light.texture, format: .rgba16Float)
        let inhibitor = try ImageGPU.surface(light.texture, format: .rgba16Float)
        let dyes = try ImageGPU.surface(light.texture, format: .rgba16Float)
        let halo = try halo(light.texture, format)
        let softened = try spread(light.texture, into: soft, by: .light, format)
        let inhibited = try spread(formed, into: inhibitor, by: .inhibitor, format)
        return (
            light.passes + softened + halo.passes + [run("film_inhibition", into: formed, reading: [soft], buffers: [.value(format)])] + inhibited + [
                run("film_dyes", into: dyes, reading: [soft, halo.texture, inhibitor], buffers: [.value(format)])
            ], dyes
        )
    }

    private func grained(_ dyes: (passes: [Pass], texture: any MTLTexture), _ settings: Stage, _ format: Film_format) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        func planes() throws(RenderingError) -> [any MTLTexture] { try (0..<3).map { _ throws(RenderingError) in try ImageGPU.surface(dyes.texture, format: .rgba16Float) } }
        let (crystals, clouds) = (try planes(), try planes())
        let grained = try ImageGPU.surface(dyes.texture, format: .rgba16Float)
        let grain = Film_grain(format: format, origin: origin, seed: settings.seed, amount: .init(settings.grain))
        return (
            dyes.passes + [
                run("film_grain", into: crystals[0], alsoWriting: Array(crystals.dropFirst()), reading: [dyes.texture], buffers: [.value(grain)]),
                run("film_clouds", into: clouds[0], alsoWriting: Array(clouds.dropFirst()), reading: crystals, buffers: [.value(format)]),
                run("film_image", into: grained, reading: [dyes.texture] + clouds, buffers: [.value(format)])
            ], grained
        )
    }

    // --- [LIGHT]

    private func spread(_ light: any MTLTexture, into output: any MTLTexture, by cause: film_spread_code, _ format: Film_format) throws(RenderingError) -> [Pass] {
        let middle = try ImageGPU.surface(light, format: light.pixelFormat)
        return [(middle, light, UInt32(0)), (output, middle, 1)].map { target, source, vertical in
            run("film_spread", into: target, reading: [source], buffers: [.value(Film_spread(format: format, cause: cause, vertical: vertical))])
        }
    }

    private func halo(_ light: any MTLTexture, _ format: Film_format) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let halvings = min(max(0, Int((Self.longestTexel / format.pixel).exponent)), Int.bitWidth - 1 - min(light.width, light.height).leadingZeroBitCount)
        let levels = try (1..<(halvings + 1)).map { level throws(RenderingError) in
            try ImageGPU.surface(light, width: max(1, light.width >> level), height: max(1, light.height >> level), format: light.pixelFormat)
        }
        let reductions = chain(CollectionOfOne(light), levels).adjacentPairs().map { finer, coarse in ImageGPU.kernel("film_reduction", into: coarse, reading: [finer]) }
        let smallest = levels.last ?? light
        let halo = try ImageGPU.surface(smallest, format: light.pixelFormat)
        let coarse = Film_format(pixel: format.pixel * Float(light.width) / Float(smallest.width), stage: format.stage)
        return (reductions + [run("film_halation", into: halo, reading: [smallest], buffers: [.value(coarse)])], halo)
    }

    // --- [KERNELS]

    private func run(_ function: String, into target: any MTLTexture, alsoWriting outputs: [any MTLTexture] = [], reading inputs: [any MTLTexture], buffers: [Pass.Argument?] = []) -> Pass {
        ImageGPU.kernel(function, into: target, alsoWriting: outputs, reading: inputs + [table], buffers: buffers)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Film_damage {
    func requireDrawable(_ marks: [Film_marks]) throws(RenderingError) {
        let (populations, crowd) = (Int(Film_damage_limit.film_damage_limit_populations.rawValue), Float(Film_damage_limit.film_damage_limit_crowd.rawValue))
        try RenderingError.require(marks.count <= populations, .capacity(marks.count, limit: populations))
        let most = marks.lazy.map { $0.crowd(in: self) }.max() ?? 0
        try RenderingError.require(most.isFinite && most <= crowd, .capacity(most.isFinite ? Int(min(most.rounded(.up), 1e9)) : .max, limit: Int(crowd)))
    }
}

extension Film_marks {
    fileprivate func crowd(in film: Film_damage) -> Float {
        let (squareCentimeter, largest) = (Float(1e8), Float(2.5))
        let turned = shape == .stroke ? sin(min(abs(angle) + largest * angle_spread + 0.5 * curl, .pi / 2)) : 1
        let blur = SIMD2(film.format.pixel, height * (shadow > 0 ? 1 : film.defocus))
        let reach = 0.5 * size * exp(largest * size_spread) * SIMD2(turned, 1) + 2 * width + (blur * blur).sum().squareRoot()
        let (density, tall) = (density / squareCentimeter, (2 * reach.y).rounded(.up))
        return place == .frame || density <= 0 ? 0 : max(2 * reach.x * density * tall, 1)
    }
}

extension Film_gate: SingleImageKernel {
    public static let function = "film_gate"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(format.pixel.isFinite && format.pixel > 0 && focal_length.isFinite && focal_length > 0 && (0...1).contains(opening), .parameters)
    }
}

extension Film_burn: SingleImageKernel {
    public static let function = "film_burn"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(format.pixel.isFinite && format.pixel > 0 && seconds.isFinite && seconds >= 0 && beam.isFinite && beam > 0, .parameters)
    }
}

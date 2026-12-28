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
        case photograph
        case layers
    }

    public enum Scale: Sendable {
        case frameWidth(micrometers: Float)
        case pixelPitch(micrometers: Float)
    }

    @MemberwiseInit(.public) public struct Stage: Sendable {
        public var grain: SIMD3<Float> = .zero
        public var reel: UInt32 = 0
        public var damage: Film_damage? = nil
        public var marks: [Film_marks] = []
    }

    private static let longestTexel: Float = 60

    public let table: any MTLTexture
    public let scale: Scale
    public var camera: Stage = .init()
    public var print: Stage? = .init()
    public var enlargement: Float = 1
    public var index: UInt32 = 0
    public var flicker: Float = 0
    public var finish: Film_finish = .init(color: 1)
    public var origin: metal_grid_origin = .init()
    public var exposure: Exposure = .photograph
    public var held: (any MTLTexture)? = nil
    public var burn: (any MTLTexture)? = nil

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let pixel =
            switch scale {
            case .frameWidth(let width): width / Float(target.width)
            case .pixelPitch(let pitch): pitch
            }
        try ImageGPU.match([source], target, sampling: [table])
        try FilmStock.requireTable(table)
        try RenderingError.require(pixel.isFinite && pixel > 0 && flicker.isFinite && enlargement.isFinite && enlargement > 0, .parameters)
        try ImageGPU.match([held, burn].compactMap(\.self), target)
        let light = try ImageGPU.surface(target, format: .rgba16Float)
        let kind: film_light_code =
            switch exposure {
            case .photograph: .color
            case .layers: .layers
            }
        let record = Film_exposure(light: kind, shortest: 0, interval: 0, flicker: flicker)
        let exposed = run("imaging_film_exposure", into: light, reading: [source, nil, held], buffers: [.value(record)])
        let taken = frame(pixel, .camera, camera, of: target)
        let negative = try stage(camera, taken, after: ([exposed], light))
        let shown = try print.map { positive throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture, frame: Film_frame) in
            let paper = try ImageGPU.surface(target, format: .rgba16Float)
            let frame = frame(pixel * enlargement, .print, positive, of: target)
            let made = try stage(positive, frame, after: (negative.passes + [run("imaging_film_printing", into: paper, reading: [negative.texture, burn])], paper))
            return (made.passes, made.texture, frame)
        }
        let last = shown ?? (negative.passes, negative.texture, taken)
        let passed = try ImageGPU.surface(target, format: .rgba16Float)
        let screen = try ImageGPU.surface(target, format: .rgba16Float)
        let focused = try ImageGPU.surface(screen, format: .rgba16Float)
        let projected = [
            run("imaging_film_transmission", into: passed, reading: [last.texture], buffers: [.value(last.frame)]),
            run("imaging_film_projection", into: screen, reading: [passed], buffers: [.value(last.frame)])
        ]
        return last.passes + projected + (try spread(screen, into: focused, by: .lens, last.frame)) + [run("imaging_film_finish", into: target, reading: [focused, source], buffers: [.value(finish)])]
    }

    // --- [STAGES]

    private func frame(_ pixel: Float, _ stage: film_stage_code, _ settings: Stage, of target: any MTLTexture) -> Film_frame {
        let picture = pixel * SIMD2(Float(target.width), Float(target.height))
        return Film_frame(gauge: Film_gauge(picture: picture, pitch: picture.y, travel: 0, rate: 24), stage: stage, index: index, reel: settings.reel, pixel: pixel, origin: origin)
    }

    private func stage(_ settings: Stage, _ frame: Film_frame, after light: (passes: [Pass], texture: any MTLTexture)) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let grained = try dyed(developed(light, frame), settings, frame)
        switch settings.damage {
        case nil: return grained
        case let damage?:
            var record = damage
            (record.format, record.origin, record.populations) = (Film_format(pixel: frame.pixel, stage: frame.stage), origin, UInt32(settings.marks.count))
            try record.requireDrawable(settings.marks)
            let worn = try ImageGPU.surface(grained.texture, format: .rgba16Float)
            let head: [UInt8] = withUnsafeBytes(of: record) { unsafe Array($0) }
            let marks: [UInt8] = settings.marks.withUnsafeBytes { unsafe Array($0) }
            return (grained.passes + [run("film_damage", into: worn, reading: [grained.texture], buffers: [.bytes(head + marks)])], worn)
        }
    }

    private func developed(_ light: (passes: [Pass], texture: any MTLTexture), _ frame: Film_frame) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let soft = try ImageGPU.surface(light.texture, format: light.texture.pixelFormat)
        let formed = try ImageGPU.surface(light.texture, format: .rgba16Float)
        let inhibitor = try ImageGPU.surface(light.texture, format: .rgba16Float)
        let image = try ImageGPU.surface(light.texture, format: .rgba16Float)
        let halo = try halo(light.texture, frame)
        let softened = try spread(light.texture, into: soft, by: .light, frame)
        let inhibited = try spread(formed, into: inhibitor, by: .inhibitor, frame)
        return (
            light.passes + softened + halo.passes + [run("imaging_film_inhibition", into: formed, reading: [soft], buffers: [.value(frame)])] + inhibited + [
                run("imaging_film_development", into: image, reading: [soft, halo.texture, inhibitor], buffers: [.value(frame)])
            ], image
        )
    }

    private func dyed(_ image: (passes: [Pass], texture: any MTLTexture), _ settings: Stage, _ frame: Film_frame) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        func planes() throws(RenderingError) -> [any MTLTexture] { try (0..<3).map { _ throws(RenderingError) in try ImageGPU.surface(image.texture, format: .rgba16Float) } }
        func clouded() throws(RenderingError) -> (passes: [Pass], planes: [(any MTLTexture)?]) {
            let (crystals, clouds) = (try planes(), try planes())
            let grain = Film_grain(frame: frame, amount: .init(settings.grain))
            return (
                [
                    run("imaging_film_grain", into: crystals[0], alsoWriting: Array(crystals.dropFirst()), reading: [image.texture], buffers: [.value(grain)]),
                    run("imaging_film_clouds", into: clouds[0], alsoWriting: Array(clouds.dropFirst()), reading: crystals, buffers: [.value(frame)])
                ], clouds
            )
        }
        let dyes = try ImageGPU.surface(image.texture, format: .rgba16Float)
        let grain = settings.grain == .zero ? ([], [nil, nil, nil]) : try clouded()
        return (image.passes + grain.passes + [run("imaging_film_dyes", into: dyes, reading: [image.texture] + grain.planes, buffers: [.value(frame)])], dyes)
    }

    // --- [LIGHT]

    private func spread(_ light: any MTLTexture, into output: any MTLTexture, by cause: film_spread_code, _ frame: Film_frame) throws(RenderingError) -> [Pass] {
        let middle = try ImageGPU.surface(light, format: light.pixelFormat)
        return [(middle, light, UInt32(0)), (output, middle, 1)].map { target, source, vertical in
            run("imaging_film_spread", into: target, reading: [source], buffers: [.value(Film_spread(frame: frame, cause: cause, vertical: vertical))])
        }
    }

    private func halo(_ light: any MTLTexture, _ frame: Film_frame) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let halvings = min(max(0, Int((Self.longestTexel / frame.pixel).exponent)), Int.bitWidth - 1 - min(light.width, light.height).leadingZeroBitCount)
        let levels = try (1..<(halvings + 1)).map { level throws(RenderingError) in
            try ImageGPU.surface(light, width: max(1, light.width >> level), height: max(1, light.height >> level), format: light.pixelFormat)
        }
        let reductions = chain(CollectionOfOne(light), levels).adjacentPairs().map { finer, coarse in ImageGPU.kernel("imaging_film_reduction", into: coarse, reading: [finer]) }
        let smallest = levels.last ?? light
        let halo = try ImageGPU.surface(smallest, format: light.pixelFormat)
        var coarse = frame
        coarse.pixel *= Float(light.width) / Float(smallest.width)
        return (reductions + [run("imaging_film_halation", into: halo, reading: [smallest], buffers: [.value(coarse)])], halo)
    }

    // --- [KERNELS]

    private func run(_ function: String, into target: any MTLTexture, alsoWriting outputs: [any MTLTexture] = [], reading inputs: [(any MTLTexture)?], buffers: [Pass.Argument?] = []) -> Pass {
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

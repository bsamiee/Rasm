internal import Algorithms
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FilmWear: Sendable {
    public var marks: [Film_marks] = []
    public var events: [Film_event] = []
    public var points: [Film_point] = []
    public var drawings: (any MTLTexture)? = nil
    public var guide: (any MTLTexture)? = nil

    fileprivate func following(_ record: some BitwiseCopyable) -> Pass.Argument {
        let head: [UInt8] = withUnsafeBytes(of: record) { unsafe Array($0) }
        let rows: [[UInt8]] = [marks.withUnsafeBytes { unsafe Array($0) }, events.withUnsafeBytes { unsafe Array($0) }, points.withUnsafeBytes { unsafe Array($0) }]
        return .bytes(head + rows.joined())
    }
}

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
        public var wear: FilmWear = .init()
    }

    private static let longestTexel: Float = 60

    public let table: any MTLTexture
    public let scale: Scale
    public var camera: Stage = .init()
    public var print: Stage? = .init()
    public var enlargement: Float = 1
    public var gauge: Film_gauge = .init(picture: .zero, pitch: 0, travel: 0, rate: 24)
    public var index: Int32 = 0
    public var flicker: Float = 0
    public var finish: Film_finish = .init(color: 1)
    public var origin: metal_grid_origin = .init()
    public var exposure: Exposure = .photograph
    public var held: (any MTLTexture)? = nil
    public var leaks: [Light_leak] = []
    public var burn: (any MTLTexture)? = nil
    public var gate: Film_gate? = nil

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
        let taken = frame(pixel, .camera, camera, of: target)
        let fog = try held == nil && !leaks.isEmpty ? ImageGPU.surface(target, format: .rgba16Float) : nil
        let fallen = try fog.map { fog throws(RenderingError) in try Light_leak.passes(leaks.map { leak in leak.lying(on: taken) }, into: fog) } ?? []
        let exposed = run("imaging_film_exposure", into: light, reading: [source, nil, held ?? fog], buffers: [.value(record)])
        let negative = try stage(camera, taken, after: (fallen + [exposed], light))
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
        let framed = try gate.map { _ throws(RenderingError) in try ImageGPU.surface(target, format: .rgba16Float) }
        let gated = try gate.flatMap { gate in framed.map { framed in (gate, framed) } }.map { gate, framed throws(RenderingError) -> [Pass] in
            var record = gate
            record.marking.frame = last.frame
            return try record.passes(from: passed, wear: (print ?? camera).wear, into: framed)
        } ?? []
        let projected =
            [run("imaging_film_transmission", into: passed, reading: [last.texture], buffers: [.value(last.frame)])] + gated + [
                run("imaging_film_projection", into: screen, reading: [framed ?? passed], buffers: [.value(last.frame)])
            ]
        return last.passes + projected + (try spread(screen, into: focused, by: .lens, last.frame)) + [run("imaging_film_finish", into: target, reading: [focused, source], buffers: [.value(finish)])]
    }

    // --- [STAGES]

    private func frame(_ pixel: Float, _ stage: film_stage_code, _ settings: Stage, of target: any MTLTexture) -> Film_frame {
        let picture = pixel * SIMD2(Float(target.width), Float(target.height))
        let pitch = gauge.pitch > 0 ? gauge.pitch * (stage == .print ? enlargement : 1) : picture.y
        return Film_frame(gauge: Film_gauge(picture: picture, pitch: pitch, travel: gauge.travel, rate: gauge.rate), stage: stage, index: index, reel: settings.reel, pixel: pixel, origin: origin)
    }

    private func stage(_ settings: Stage, _ frame: Film_frame, after light: (passes: [Pass], texture: any MTLTexture)) throws(RenderingError) -> (passes: [Pass], texture: any MTLTexture) {
        let grained = try dyed(developed(light, frame), settings, frame)
        switch settings.damage {
        case nil: return grained
        case let damage?:
            var record = damage
            (record.marking.frame, record.stock) = (frame, .none)
            let worn = try ImageGPU.surface(grained.texture, format: .rgba16Float)
            return (grained.passes + [try record.pass(from: grained.texture, wear: settings.wear, table: table, into: worn)], worn)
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

extension Film_marking {
    fileprivate mutating func carry(_ wear: FilmWear) throws(RenderingError) {
        let (populations, bursts) = (Int(Film_damage_limit.film_damage_limit_populations.rawValue), Int(Film_damage_limit.film_damage_limit_events.rawValue))
        try RenderingError.require(wear.marks.count <= populations, .capacity(wear.marks.count, limit: populations))
        try RenderingError.require(wear.events.count <= bursts, .capacity(wear.events.count, limit: bursts))
        try RenderingError.require(wear.marks.allSatisfy { mark in Int(mark.first_point) + Int(mark.points) <= wear.points.count } && frame.pixel.isFinite && frame.pixel > 0, .parameters)
        (marks, events) = (UInt32(wear.marks.count), UInt32(wear.events.count))
    }
}

extension Film_damage {
    public func passes(from picture: any MTLTexture, wear: FilmWear = .init(), into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([picture], target)
        try RenderingError.require(stock != .none && stock != .measured, .parameters)
        return [try pass(from: picture, wear: wear, table: nil, into: target)]
    }

    fileprivate func pass(from film: any MTLTexture, wear: FilmWear, table: (any MTLTexture)?, into target: any MTLTexture) throws(RenderingError) -> Pass {
        var record = self
        try record.marking.carry(wear)
        return ImageGPU.kernel("imaging_film_damage", into: target, reading: [film, wear.drawings, wear.guide, table], buffers: [wear.following(record)])
    }
}

extension Film_gate {
    public func passes(from light: any MTLTexture, wear: FilmWear = .init(), into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([light], target)
        try RenderingError.require(focal_length.isFinite && focal_length > 0 && opening.isFinite && opening >= 0, .parameters)
        var record = self
        try record.marking.carry(wear)
        return [ImageGPU.kernel("imaging_film_gate", into: target, reading: [light, wear.drawings, wear.guide], buffers: [wear.following(record)])]
    }
}

extension Light_leak {
    fileprivate func lying(on frame: Film_frame) -> Self {
        var leak = self
        leak.frame = frame
        return leak
    }

    public static func passes(_ leaks: [Self], over picture: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let limit = Int(Light_leak_limit.light_leak_limit_leaks.rawValue)
        try ImageGPU.match([picture].compactMap(\.self), target)
        try RenderingError.require(leaks.count <= limit, .capacity(leaks.count, limit: limit))
        try RenderingError.require(leaks.allSatisfy { leak in leak.frame.pixel > 0 && leak.distance > 0 && leak.reach > 0 && leak.exposure.isFinite }, .parameters)
        return [ImageGPU.kernel("imaging_light_leak", into: target, reading: [picture], buffers: [.bytes(leaks.withUnsafeBytes { unsafe Array($0) }), .value(UInt32(leaks.count))])]
    }
}

extension Film_burn: SingleImageKernel {
    public static let function = "film_burn"

    public func validate(into _: any MTLTexture) throws(RenderingError) {
        try RenderingError.require(format.pixel.isFinite && format.pixel > 0 && seconds.isFinite && seconds >= 0 && beam.isFinite && beam > 0, .parameters)
    }
}

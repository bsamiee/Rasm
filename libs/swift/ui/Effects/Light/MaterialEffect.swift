internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal struct MaterialFunction: EffectFunction {
    enum Pattern: String, CaseIterable {
        case paper
        case timber
        case stone
        case concrete
        case runningBond = "masonry_running"
        case flemishBond = "masonry_flemish"
        case herringbone = "masonry_herringbone"
        case patternedBond = "masonry_patterned"
        case fabric
        case liquidMetal = "liquid_metal"
        case metalFlake = "metal_flake"
        case ceramic
        case terrazzo
        case linearMachining = "machined_linear"
        case circularMachining = "machined_circular"
        case crossedMachining = "machined_crossed"
        case lit
        case thinFilm = "thin_film"
    }

    enum Placement: String {
        case planar
        case projected
        case layered
    }

    static let allCases = Pattern.allCases.flatMap { pattern in [Self(pattern: pattern, masked: false), Self(pattern: pattern, masked: true)] }

    let pattern: Pattern
    let masked: Bool

    var name: String { masked ? "masked_\(pattern.rawValue)" : pattern.rawValue }
    var kernel: String { kernel(.layered) }
    var usage: Shader.UsageType { .colorEffect }
    var readsImage: Bool { masked }
    var kernelReadsImage: Bool { true }

    func kernel(_ placement: Placement) -> String { "\(placement.rawValue)_\(pattern.rawValue)" }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MaterialEffect: DrawnEffect {
    public enum MasonryBond: Equatable, Sendable {
        public struct Course: Equatable, Sendable {
            public var offset: Float
            public var brickWidth: Float

            public init(offset: Float, brickWidth: Float) {
                self.offset = offset
                self.brickWidth = brickWidth
            }
        }

        case running
        case flemish
        case herringbone
        case patterned(courses: [Course])
    }

    public enum Machining: Equatable, Sendable {
        case linear
        case circular
        case crossed
    }

    public enum Output: Equatable, Sendable {
        case litColor
        case surfaceProperties
        case normal
        case baseColor

        fileprivate var channels: MaterialChannels {
            switch self {
            case .litColor: .lit
            case .surfaceProperties: .properties
            case .normal: .normal
            case .baseColor: .base
            }
        }

        fileprivate var isColor: Bool {
            switch self {
            case .litColor, .baseColor: true
            case .surfaceProperties, .normal: false
            }
        }
    }

    public enum Geometry: Equatable, Sendable {
        case height(scale: Float = 1)
        case normal
    }

    public enum LiquidShape: Equatable, Sendable {
        case alphaMask
        case roundedBox(center: SIMD2<Float>, halfExtent: SIMD2<Float>)
    }

    public struct TimberSpecies: Equatable, Sendable {
        public var ringSpacing: Float
        public var latewoodFraction: Float
        public var fiberDistortion: Float
        public var poreDepth: Float
        public var rayVisibility: Float

        public init(ringSpacing: Float, latewoodFraction: Float, fiberDistortion: Float, poreDepth: Float, rayVisibility: Float) {
            self.ringSpacing = ringSpacing
            self.latewoodFraction = latewoodFraction
            self.fiberDistortion = fiberDistortion
            self.poreDepth = poreDepth
            self.rayVisibility = rayVisibility
        }

        public static let oak = Self(ringSpacing: 0.0028, latewoodFraction: 0.34, fiberDistortion: 0.9, poreDepth: 0.7, rayVisibility: 0.84)
        public static let walnut = Self(ringSpacing: 0.0032, latewoodFraction: 0.42, fiberDistortion: 1.4, poreDepth: 0.35, rayVisibility: 0.19)
        public static let maple = Self(ringSpacing: 0.0019, latewoodFraction: 0.27, fiberDistortion: 0.7, poreDepth: 0.15, rayVisibility: 0.29)
    }

    public struct PaperFold: Equatable, Sendable {
        public var center: SIMD2<Float>
        public var angle: Angle
        public var relief: Float

        public init(center: SIMD2<Float>, angle: Angle, relief: Float) {
            self.center = center
            self.angle = angle
            self.relief = relief
        }
    }

    public struct Weave: Equatable, Sendable {
        public let columns: Int
        public let rows: Int
        public let warpOnTop: [Bool]

        public init?(columns: Int, rows: Int, warpOnTop: [Bool]) {
            switch (columns, rows) {
            case (1...16, 1...16) where warpOnTop.count == columns * rows: self.init(warpOnTop, columns: columns, rows: rows)
            default: return nil
            }
        }

        private init(_ warpOnTop: [Bool], columns: Int, rows: Int) {
            self.columns = columns
            self.rows = rows
            self.warpOnTop = warpOnTop
        }

        private init(period: Int, rowShift: Int, warpRun: Range<Int>) {
            let cells = (0..<(period * period)).map { index in
                let (row, column) = index.quotientAndRemainder(dividingBy: period)
                return warpRun.contains((column + rowShift * row) % period)
            }
            self.init(cells, columns: period, rows: period)
        }

        public static let plain = Self(period: 2, rowShift: 1, warpRun: 0..<1)
        public static let twill = Self(period: 4, rowShift: 3, warpRun: 0..<2)
        public static let satin = Self(period: 5, rowShift: 2, warpRun: 1..<5)
    }

    public enum Pattern: Equatable, Sendable {
        case paper(scale: Float, tooth: Float, fiber: Float, laidSpacing: Float, folds: [PaperFold] = [], tint: Color)
        case timber(boardSize: SIMD2<Float>, joint: Float, species: TimberSpecies, cutAngle: Float, contrast: Float, age: Float, earlywood: Color, latewood: Color, patina: Color)
        case stone(veinScale: Float, sharpness: Float, slabSize: SIMD2<Float>, bookmatched: Bool, ground: Color, cloud: Color, vein: Color)
        case concrete(
            panelSize: SIMD2<Float>, tieGrid: SIMD2<UInt16>, tieRadius: Float, boardWidth: Float, boardRelief: Float, jointWidth: Float, porePitch: Float, poreDensity: Float, stainAngle: Float,
            stainStrength: Float, base: Color, stain: Color, recess: Color)
        case masonry(bond: MasonryBond, module: SIMD2<Float>, origin: SIMD2<Float>, stagger: Float, mortarWidth: Float, depth: Float, light: Color, dark: Color, mortar: Color)
        case fabric(weave: Weave, threadsPerMeter: SIMD2<Float>, twist: Float, threadHeight: Float, warp: Color, weft: Color)
        case liquidMetal(speed: Float, flowScale: Float, displacement: Float, radius: Float, shape: LiquidShape, tint: Color)
        case metalFlake(pitch: Float, density: Float, flakeRadius: Float, flakeRoughness: Float, binder: Color, light: Color, dark: Color)
        case ceramic(tileSize: SIMD2<Float>, joint: Float, depth: Float, crackleScale: Float, crackleWidth: Float, pooling: Float, crackle: Float, glaze: Color, absorption: Color, mortar: Color)
        case terrazzo(chipSize: ClosedRange<Float>, density: Float, chipRelief: Float, binder: Color, chips: [Color])
        case machined(direction: Machining, center: SIMD2<Float>, angle: Float, grooveSpacing: Float, grooveDepth: Float, tint: Color)
        case lit(base: Color? = nil, colorRelief: Float = 0)
        case thinFilm(MaterialLighting.Film, base: Color? = nil, angle: Float = 0, thicknessVariation: Float = 0)
    }

    public var pattern: Pattern
    public var lighting: MaterialLighting
    public var origin: SIMD3<Float>
    public var metersPerPoint: Float
    public var opacity: Float
    public var seed: UInt32

    public init(pattern: Pattern, lighting: MaterialLighting = .init(), origin: SIMD3<Float> = .zero, metersPerPoint: Float = 0.001, opacity: Float = 1, seed: UInt32 = 0) {
        self.pattern = pattern
        self.lighting = lighting
        self.origin = origin
        self.metersPerPoint = metersPerPoint
        self.opacity = opacity
        self.seed = seed
    }

    // --- [ROUTES]

    public var drivers: EffectDriver {
        switch pattern {
        case .liquidMetal(let speed, _, _, _, _, _): speed == 0 ? [] : .clock
        case .paper, .timber, .stone, .concrete, .masonry, .fabric, .metalFlake, .ceramic, .terrazzo, .machined, .lit, .thinFilm: []
        }
    }

    public var authoredColors: Set<Color> { pattern.authoredColors.union(lighting.lights.prefix(MaterialLighting.lightCapacity).map(\.color)) }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { draw(masked: CoverageField(), layered: true, context: context) }

    public func masked(by field: CoverageField) -> MaskedMaterial { MaskedMaterial(material: self, field: field) }

    public struct MaskedMaterial: DrawnEffect {
        fileprivate let material: MaterialEffect
        fileprivate let field: CoverageField

        public var authoredColors: Set<Color> { material.authoredColors }
        public var drivers: EffectDriver { material.drivers }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { material.draw(masked: field, layered: true, context: context) }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, into graph: inout PassGraph
        ) throws(RenderingError) {
            try RenderingError.require(field.image == nil || image != nil, .requiredInput)
            try RenderingError.require((source.width, source.height) == (destination.width, destination.height), .matchingExtent)
            try material.encode(.layered, to: destination, source: source, image: image, masked: field, context: context, into: &graph)
        }
    }

    public func encode(source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError)
    { try masked(by: CoverageField()).encode(source: source, image: image, destination: destination, context: context, budget: budget, into: &graph) }

    public func encode(to output: any MTLTexture, into graph: inout PassGraph, positions: (any MTLTexture)? = nil, channels: Output = .litColor, context: EffectContext = .idle) throws(RenderingError)
    {
        try RenderingError.require(channels.isColor || !output.pixelFormat.appliesSRGBTransfer, .pixelFormat(output.pixelFormat))
        try RenderingError.require(positions.map { ($0.width, $0.height) == (output.width, output.height) } ?? true, .matchingExtent)
        try encode(positions == nil ? .planar : .projected, to: output, positions: positions, channels: channels, context: context, into: &graph)
    }

    public func encode(
        base: any MTLTexture, geometry: any MTLTexture, geometryKind: Geometry, to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle,
        sourceColorSpace: PixelColorSpace? = nil
    ) throws(RenderingError) {
        try output.validateField(inputs: [base, geometry], device: graph.commandQueue.device)
        let (height, normals): (Float, UInt32) =
            switch geometryKind {
            case .height(let scale): (scale, 0)
            case .normal: (0, 1)
            }
        let record = ReliefMapRecord(
            finish: finish(masked: CoverageField(), scale: metersPerPoint * Float(context.pixelLength), context: context), height: height, normals: normals,
            source: (sourceColorSpace ?? context.destination).stored(in: base.pixelFormat).displayEncoding, destination: context.destination.stored(in: output.pixelFormat).displayEncoding)
        let lights = Data(elements: lighting.lights(in: context))
        let pass = EffectLibrary.pass("relief_map", textures: [output, base, geometry], buffers: [.value(record), .bytes(lights.isEmpty ? [0] : Array(lights))])
        try EffectLibrary.encode([pass], into: &graph)
    }

    // --- [RECORDS]

    private func encode(
        _ placement: MaterialFunction.Placement, to output: any MTLTexture, source: (any MTLTexture)? = nil, image: (any MTLTexture)? = nil, positions: (any MTLTexture)? = nil,
        masked field: CoverageField = CoverageField(), channels: Output = .litColor, context: EffectContext, into graph: inout PassGraph
    ) throws(RenderingError) {
        try output.validateField(inputs: [source, image, positions].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        let record = draw(masked: field, layered: placement == .layered, context: context).record
        let frame = EffectFrameRecord(pixel: Float(context.pixelLength), encoding: context.destination.stored(in: output.pixelFormat).displayEncoding, size: Int32(record.count))
        let tiles = Pass.Grid.threads(MTLSize(width: output.width, height: output.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        let pass = EffectLibrary.pass(
            MaterialFunction(pattern: pattern.function, masked: false).kernel(placement), textures: [output, source, image, positions], buffers: [.value(frame), .bytes(Array(record), accesses: [])],
            constants: [0: .uint32(channels.channels.rawValue)], grid: tiles)
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.\(pattern.function.rawValue)")
    }

    private func finish(masked field: CoverageField, scale: Float, context: EffectContext) -> SurfaceFinishRecord {
        lighting.record(coverage: field, film: pattern.film, origin: origin, scale: scale, opacity: opacity, seed: seed, time: context.time)
    }

    private func draw(masked field: CoverageField, layered: Bool, context: EffectContext) -> EffectDraw {
        let finish = finish(masked: field, scale: metersPerPoint, context: context)
        let function = MaterialFunction(pattern: pattern.function, masked: field.image != nil)
        return pattern.draw(function, finish: finish, lights: Data(elements: lighting.lights(in: context)), image: field.image, layered: layered, context: context)
    }
}

extension MaterialEffect.Pattern {
    fileprivate var authoredColors: Set<Color> {
        switch self {
        case .paper(_, _, _, _, _, let tint), .liquidMetal(_, _, _, _, _, let tint), .machined(_, _, _, _, _, let tint): [tint]
        case .timber(_, _, _, _, _, _, let first, let second, let third), .stone(_, _, _, _, let first, let second, let third),
            .concrete(_, _, _, _, _, _, _, _, _, _, let first, let second, let third), .masonry(_, _, _, _, _, _, let first, let second, let third),
            .metalFlake(_, _, _, _, let first, let second, let third), .ceramic(_, _, _, _, _, _, _, let first, let second, let third):
            [first, second, third]
        case .fabric(_, _, _, _, let warp, let weft): [warp, weft]
        case .terrazzo(_, _, _, let binder, let chips): Set(chips.prefix(32)).union([binder])
        case .lit(let base, _), .thinFilm(_, let base, _, _): base.map { [$0] } ?? []
        }
    }

    fileprivate var function: MaterialFunction.Pattern {
        switch self {
        case .paper: .paper
        case .timber: .timber
        case .stone: .stone
        case .concrete: .concrete
        case .masonry(.flemish, _, _, _, _, _, _, _, _): .flemishBond
        case .masonry(.herringbone, _, _, _, _, _, _, _, _): .herringbone
        case .masonry(.patterned(let courses), _, _, _, _, _, _, _, _) where !courses.isEmpty: .patternedBond
        case .masonry: .runningBond
        case .fabric: .fabric
        case .liquidMetal: .liquidMetal
        case .metalFlake: .metalFlake
        case .ceramic: .ceramic
        case .terrazzo: .terrazzo
        case .machined(.linear, _, _, _, _, _): .linearMachining
        case .machined(.circular, _, _, _, _, _): .circularMachining
        case .machined(.crossed, _, _, _, _, _): .crossedMachining
        case .lit: .lit
        case .thinFilm: .thinFilm
        }
    }

    fileprivate var film: MaterialLighting.Film? {
        switch self {
        case .thinFilm(let film, _, _, _): film
        case .paper, .timber, .stone, .concrete, .masonry, .fabric, .liquidMetal, .metalFlake, .ceramic, .terrazzo, .machined, .lit: nil
        }
    }

    fileprivate func draw(_ function: MaterialFunction, finish: SurfaceFinishRecord, lights: Data, image: Image?, layered: Bool, context: EffectContext) -> EffectDraw {
        let least: Float = 0.000001
        let color = context.resolveLinearSRGB
        let unit: (Float) -> Float = { value in min(max(value, 0), 1) }
        let positive: (SIMD2<Float>) -> SIMD2<Float> = { value in pointwiseMax(value, SIMD2(repeating: least)) }
        let sourced: (Color?) -> UInt32 = { base in base == nil && layered ? 1 : 0 }
        switch self {
        case .paper(let scale, let tooth, let fiber, let laid, let folds, let tint):
            let creases = folds.prefix(8).map { fold in PaperFoldRecord(center: fold.center, angle: Float(fold.angle.radians), relief: fold.relief) }
            let record = PaperRecord(finish: finish, tint: color(tint), scale: max(scale, least), tooth: max(tooth, 0), fiber: max(fiber, 0), laid: max(laid, least), folds: UInt32(creases.count))
            return EffectDraw(function, record, payload: lights + Data(elements: creases), image: image)
        case .timber(let size, let joint, let species, let angle, let contrast, let age, let early, let late, let patina):
            let record = TimberRecord(
                finish: finish, earlywood: color(early), latewood: color(late), patina: color(patina), board: positive(size), joint: max(joint, 0), cutAngle: angle,
                ringSpacing: max(species.ringSpacing, least), latewoodFraction: min(max(species.latewoodFraction, 0.02), 0.98), fiberDistortion: max(species.fiberDistortion, 0),
                poreDepth: max(species.poreDepth, 0), rayVisibility: max(species.rayVisibility, 0), contrast: max(contrast, 0), age: max(age, 0))
            return EffectDraw(function, record, payload: lights, image: image)
        case .stone(let scale, let sharpness, let slab, let mirrored, let ground, let cloud, let vein):
            let record = StoneRecord(
                finish: finish, ground: color(ground), cloud: color(cloud), vein: color(vein), slab: positive(slab), veinScale: max(scale, least), sharpness: max(sharpness, 1),
                bookmatched: mirrored ? 1 : 0)
            return EffectDraw(function, record, payload: lights, image: image)
        case .concrete(let panel, let holes, let tie, let board, let relief, let joint, let pitch, let density, let angle, let strength, let base, let stain, let recess):
            let record = ConcreteRecord(
                finish: finish, base: color(base), stain: color(stain), recess: color(recess), panel: positive(panel), ties: SIMD2<Float>(holes), tieRadius: max(tie, 0), boardWidth: max(board, least),
                boardRelief: unit(relief), jointWidth: max(joint, least), porePitch: max(pitch, least), poreDensity: unit(density), stainAngle: angle, stainStrength: unit(strength))
            return EffectDraw(function, record, payload: lights, image: image)
        case .masonry(let bond, let size, let origin, let stagger, let mortar, let depth, let light, let dark, let joints):
            let courses: [MasonryCourseRecord] =
                switch bond {
                case .patterned(let courses): courses.prefix(32).map { course in MasonryCourseRecord(offset: course.offset, brickWidth: max(course.brickWidth, 0.1)) }
                case .running, .flemish, .herringbone: []
                }
            let record = MasonryRecord(
                finish: finish, light: color(light), dark: color(dark), mortar: color(joints), module: positive(size), origin: origin, stagger: stagger, mortarWidth: max(mortar, least),
                depth: max(depth, 0), courses: UInt32(courses.count))
            return EffectDraw(function, record, payload: lights + Data(elements: courses), image: image)
        case .fabric(let weave, let counts, let twist, let height, let warp, let weft):
            let words = (0..<Int(shader_weave_words)).map { word in
                weave.warpOnTop.dropFirst(word * 32).prefix(32).enumerated().reduce(UInt32.zero) { bits, cell in bits | (cell.element ? 1 << UInt32(cell.offset) : 0) }
            }
            let record = FabricRecord(
                finish: finish, warp: color(warp), weft: color(weft), threads: pointwiseMax(counts, SIMD2(repeating: 1)), twist: twist, threadHeight: max(height, 0),
                warpShare: Float(weave.warpOnTop.count(where: \.self)) / Float(weave.warpOnTop.count), columns: UInt32(weave.columns), rows: UInt32(weave.rows),
                warpOnTop: (words[0], words[1], words[2], words[3], words[4], words[5], words[6], words[7]))
            return EffectDraw(function, record, payload: lights, image: image)
        case .liquidMetal(let speed, let scale, let displacement, let radius, let shape, let tint):
            let (center, extent, masked): (SIMD2<Float>, SIMD2<Float>, UInt32) =
                switch shape {
                case .alphaMask: (.zero, .zero, 1)
                case .roundedBox(let center, let extent): (center, positive(extent), 0)
                }
            let record = LiquidMetalRecord(
                finish: finish, tint: color(tint), center: center, halfExtent: extent, speed: speed, flowScale: max(scale, least), displacement: max(displacement, 0), radius: max(radius, least),
                masked: masked)
            return EffectDraw(function, record, payload: lights, image: image)
        case .metalFlake(let pitch, let density, let radius, let roughness, let base, let light, let dark):
            let record = MetalFlakeRecord(
                finish: finish, binder: color(base), light: color(light), dark: color(dark), pitch: max(pitch, least), density: unit(density), flakeRadius: min(max(radius, 0), 0.45),
                flakeRoughness: min(max(roughness, 0.05), 1))
            return EffectDraw(function, record, payload: lights, image: image)
        case .ceramic(let tile, let edge, let depth, let scale, let width, let pool, let crackle, let glaze, let absorption, let mortar):
            let record = CeramicRecord(
                finish: finish, glaze: color(glaze), absorption: color(absorption), mortar: color(mortar), tile: positive(tile), joint: max(edge, least), depth: max(depth, least),
                crackleScale: max(scale, least), crackleWidth: max(width, 0), pooling: max(pool, 0), crackle: unit(crackle))
            return EffectDraw(function, record, payload: lights, image: image)
        case .terrazzo(let size, let density, let relief, let binder, let chips):
            let palette = chips.isEmpty ? [binder] : Array(chips.prefix(32))
            let record = TerrazzoRecord(
                finish: finish, binder: color(binder), smallestChip: max(size.lowerBound, least), largestChip: max(size.upperBound, least), density: unit(density), chipRelief: relief,
                chips: UInt32(palette.count))
            return EffectDraw(function, record, payload: lights + Data(elements: palette.map(color)), image: image)
        case .machined(_, let center, let angle, let groove, let depth, let tint):
            let record = MachinedRecord(finish: finish, tint: color(tint), center: center, angle: angle, grooveSpacing: max(groove, least), grooveDepth: max(depth, 0))
            return EffectDraw(function, record, payload: lights, image: image)
        case .lit(let base, let relief): return EffectDraw(function, LitRecord(finish: finish, base: color(base ?? .white), relief: relief, sourced: sourced(base)), payload: lights, image: image)
        case .thinFilm(_, let base, let angle, let variation):
            let record = ThinFilmRecord(finish: finish, base: color(base ?? .black), cosine: Float(cos(Double(angle))), variation: variation, sourced: sourced(base))
            return EffectDraw(function, record, payload: lights, image: image)
        }
    }
}

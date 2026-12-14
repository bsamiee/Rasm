@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MaterialEffect: InlineSurfaceEffect {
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

    public enum Machining: UInt8, Equatable, Sendable {
        case linear
        case circular
        case crossed
    }

    public enum Output: UInt8, Equatable, Sendable {
        case litColor
        case surfaceProperties
        case normal
        case baseColor
    }

    public enum Geometry: Float, Equatable, Sendable {
        case height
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
        case .liquidMetal(let speed, _, _, _, _, _) where speed != 0: .clock
        default: []
        }
    }

    public var authoredColors: Set<Color> { pattern.authoredColors.union(lighting.lights.prefix(16).map(\.color)) }

    public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass { masked(by: CoverageField()).pass(context: context) }

    public func masked(by field: CoverageField) -> MaskedMaterial { MaskedMaterial(material: self, field: field) }

    public struct MaskedMaterial: InlineSurfaceEffect {
        fileprivate let material: MaterialEffect
        fileprivate let field: CoverageField

        public var authoredColors: Set<Color> { material.authoredColors }
        public var drivers: EffectDriver { material.drivers }

        public func inlinePass(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> InlinePass { pass(context: context) }

        fileprivate func pass(context: EffectContext) -> InlinePass {
            let binding = field.binding
            let function = binding.image == nil ? "material_finish" : "image_material_finish"
            let arguments = VisualShaderParameters.destinationColorArguments + binding.arguments + (binding.image.map { [$0] } ?? [])
            return .color(material.parameters(context, output: .litColor).shader(function, arguments: arguments))
        }
    }

    public func encode(to output: any MTLTexture, into graph: inout PassGraph, positions: (any MTLTexture)? = nil, channels: Output = .litColor, context: EffectContext = .idle) throws(RenderingError)
    {
        try RenderingError.require((channels != .surfaceProperties && channels != .normal) || !output.pixelFormat.appliesSRGBTransfer, .pixelFormat(output.pixelFormat))
        let parameters = parameters(context, output: channels, destination: output.pixelFormat)
        let step = 15
        let tiles = Pass.Grid.threadgroups(
            MTLSize(width: (output.width - 1) / step + 1, height: (output.height - 1) / step + 1, depth: 1), threadsPerThreadgroup: MTLSize(width: step + 1, height: step + 1, depth: 1))
        switch positions {
        case nil: try parameters.encode("finish_material_planar", output: output, into: &graph, constants: parameters.kindConstants, grid: tiles)
        case let positions? where positions.width == output.width && positions.height == output.height:
            try parameters.encode("finish_material_projected", output: output, into: &graph, inputs: [positions], constants: parameters.kindConstants, grid: tiles)
        case .some: throw .init(.unmet(.matchingExtent))
        }
    }

    public func encode(
        base: any MTLTexture, geometry: any MTLTexture, geometryKind: Geometry, to output: any MTLTexture, into graph: inout PassGraph, heightScale: Float = 1, context: EffectContext = .idle,
        sourceColorSpace: PixelColorSpace? = nil
    ) throws(RenderingError) {
        try encodeMapped(
            base: base, field: geometry, output: output, function: "finish_lit_field", controls: SIMD3(heightScale, 0, geometryKind.rawValue), context: context, sourceColorSpace: sourceColorSpace,
            into: &graph)
    }

    public func encode(
        base: any MTLTexture, thicknessAndAngle: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, context: EffectContext = .idle, sourceColorSpace: PixelColorSpace? = nil
    ) throws(RenderingError) {
        switch pattern {
        case .thinFilm:
            try encodeMapped(base: base, field: thicknessAndAngle, output: output, function: "finish_film_map", controls: .zero, context: context, sourceColorSpace: sourceColorSpace, into: &graph)
        default: throw .init(.unmet(.effectCase))
        }
    }

    private func encodeMapped(
        base: any MTLTexture, field: any MTLTexture, output: any MTLTexture, function: String, controls: SIMD3<Float>, context: EffectContext, sourceColorSpace: PixelColorSpace?,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        try RenderingError.require([base, field].allSatisfy { $0.width == output.width && $0.height == output.height }, .matchingExtent)
        let transfer = (sourceColorSpace ?? context.destination).textureEncoding(base.pixelFormat)
        let constants = parameters(context, output: .litColor, destination: output.pixelFormat, field: SIMD4(controls, transfer))
        try constants.encode(function, output: output, into: &graph, inputs: [base, field])
    }

    // --- [PARAMETERS]

    private func parameters(_ context: EffectContext, output: Output, destination: MTLPixelFormat? = nil, field: SIMD4<Float>? = nil) -> VisualShaderParameters {
        let shape = pattern.parameters(context)
        let control = SIMD4<Float>.visualControl(shape.kind, seed: seed, time: context.time)
        let transfer = destination.map(context.destination.textureEncoding) ?? 0
        let surface = lighting.parameters(scale: metersPerPoint, opacity: opacity, output: output.rawValue, film: shape.film, transfer: transfer, context: context)
        return VisualShaderParameters([control, field ?? shape.first, shape.second, shape.third] + shape.colors + surface + [SIMD4(origin, Float(context.pixelLength))] + shape.payload)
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

    fileprivate func parameters(
        _ context: EffectContext
    ) -> (kind: UInt8, first: SIMD4<Float>, second: SIMD4<Float>, third: SIMD4<Float>, colors: [SIMD4<Float>], film: MaterialLighting.Film?, payload: [SIMD4<Float>]) {
        let minimum: Float = 0.000001
        let colors = { (base: Color, detail: Color, accent: Color) in [base, detail, accent].map(context.resolveLinearSRGB) }
        switch self {
        case .paper(let scale, let tooth, let fiber, let laid, let folds, let tint):
            let payload = folds.prefix(8).map { SIMD4($0.center.x, $0.center.y, Float($0.angle.radians), $0.relief) }
            return (0, SIMD4(max(scale, minimum), max(tooth, 0), max(fiber, 0), max(laid, minimum)), SIMD4(Float(payload.count), 0, 0, 0), .zero, colors(tint, tint, tint), nil, payload)
        case .timber(let size, let joint, let species, let angle, let contrast, let age, let early, let late, let patina):
            return (
                1, SIMD4(max(size.x, minimum), max(size.y, minimum), max(joint, 0), 0), SIMD4(angle, max(species.ringSpacing, minimum), max(contrast, 0), max(age, 0)),
                SIMD4(min(max(species.latewoodFraction, 0.02), 0.98), max(species.fiberDistortion, 0), max(species.poreDepth, 0), max(species.rayVisibility, 0)), colors(early, late, patina), nil, []
            )
        case .stone(let scale, let sharpness, let slab, let mirrored, let ground, let cloud, let vein):
            return (2, SIMD4(max(scale, minimum), max(sharpness, 1), 0, 0), SIMD4(max(slab.x, minimum), max(slab.y, minimum), mirrored ? 1 : 0, 0), .zero, colors(ground, cloud, vein), nil, [])
        case .concrete(let panel, let holes, let tie, let board, let relief, let joint, let pitch, let density, let angle, let strength, let base, let stain, let recess):
            return (
                3, SIMD4(max(panel.x, minimum), max(panel.y, minimum), max(board, minimum), max(tie, 0)), SIMD4(Float(holes.x), Float(holes.y), min(max(density, 0), 1), max(pitch, minimum)),
                SIMD4(min(max(relief, 0), 1), max(joint, minimum), angle, min(max(strength, 0), 1)), colors(base, stain, recess), nil, []
            )
        case .masonry(let bond, let size, let origin, let stagger, let mortar, let depth, let light, let dark, let joints):
            let layout: (mode: Float, data: [SIMD4<Float>]) =
                switch bond {
                case .running: (0, [])
                case .flemish: (1, [])
                case .herringbone: (2, [])
                case .patterned(let courses) where !courses.isEmpty: (3, courses.prefix(32).map { SIMD4($0.offset, max($0.brickWidth, 0.1), 0, 0) })
                case .patterned: (0, [])
                }
            return (
                4, SIMD4(max(size.x, minimum), max(size.y, minimum), max(mortar, minimum), max(depth, 0)), SIMD4(origin.x, origin.y, layout.mode, stagger), SIMD4(Float(layout.data.count), 0, 0, 0),
                colors(light, dark, joints), nil, layout.data
            )
        case .fabric(let weave, let counts, let twist, let height, let warp, let weft):
            let bits: [Float] = weave.warpOnTop.map { $0 ? 1 : 0 }
            let payload = stride(from: 0, to: bits.count, by: 4).map { index in
                let chunk = Array(bits[index..<min(index + 4, bits.count)]) + [0, 0, 0]
                return SIMD4(chunk[0], chunk[1], chunk[2], chunk[3])
            }
            return (
                5, SIMD4(max(counts.x, 1), max(counts.y, 1), twist, max(height, 0)), SIMD4(Float(weave.columns), Float(weave.rows), bits.reduce(0, +) / Float(bits.count), 0), .zero,
                colors(weft, warp, warp), nil, payload
            )
        case .liquidMetal(let speed, let scale, let displacement, let radius, let shape, let tint):
            let geometry: (box: SIMD4<Float>, mode: Float) =
                switch shape {
                case .alphaMask: (.zero, 1)
                case .roundedBox(let center, let extent): (SIMD4(center.x, center.y, max(extent.x, minimum), max(extent.y, minimum)), 0)
                }
            return (6, SIMD4(speed, max(scale, minimum), max(displacement, 0), max(radius, minimum)), geometry.box, SIMD4(geometry.mode, 0, 0, 0), colors(tint, tint, tint), nil, [])
        case .metalFlake(let pitch, let density, let radius, let roughness, let base, let light, let dark):
            return (7, SIMD4(max(pitch, minimum), min(max(density, 0), 1), min(max(radius, 0), 0.45), min(max(roughness, 0.05), 1)), .zero, .zero, colors(base, light, dark), nil, [])
        case .ceramic(let tile, let edge, let depth, let scale, let width, let pool, let crackle, let glaze, let absorption, let mortar):
            return (
                8, SIMD4(max(tile.x, minimum), max(tile.y, minimum), max(edge, minimum), max(depth, minimum)), SIMD4(max(scale, minimum), max(width, 0), max(pool, 0), min(max(crackle, 0), 1)), .zero,
                colors(glaze, absorption, mortar), nil, []
            )
        case .terrazzo(let size, let density, let relief, let binder, let chips):
            let palette = chips.isEmpty ? [binder] : Array(chips.prefix(32))
            return (
                9, SIMD4(max(size.lowerBound, minimum), max(size.upperBound, minimum), min(max(density, 0), 1), relief), SIMD4(Float(palette.count), 0, 0, 0), .zero, colors(binder, binder, binder),
                nil, palette.map(context.resolveLinearSRGB)
            )
        case .machined(let direction, let center, let angle, let groove, let depth, let tint):
            return (10, SIMD4(max(groove, minimum), max(depth, 0), 0, 0), SIMD4(center.x, center.y, angle, Float(direction.rawValue)), .zero, colors(tint, tint, tint), nil, [])
        case .lit(let base, let relief):
            let tint = base ?? .white
            return (11, SIMD4(relief, base == nil ? 1 : 0, 0, 0), .zero, .zero, colors(tint, tint, tint), nil, [])
        case .thinFilm(let film, let base, let angle, let variation):
            let tint = base ?? .black
            return (12, SIMD4(0, base == nil ? 1 : 0, Float(cos(Double(angle))), variation), .zero, .zero, colors(tint, tint, tint), film, [])
        }
    }
}

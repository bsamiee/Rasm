internal import Algorithms
internal import EffectsLayout
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum MaterialFunction: String, EffectFunction {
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

    var usage: Shader.UsageType { .colorEffect }
}

// --- [MODELS] --------------------------------------------------------------------------

extension MaterialEffect {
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
        public var rayCount: UInt32
        public var rayWidth: Float
        public var plateShare: Float
        public var plateRise: Float
        public var bendFrequency: Float
        public var tissueRelief: Float

        public init(
            ringSpacing: Float, latewoodFraction: Float, fiberDistortion: Float, poreDepth: Float, rayVisibility: Float, rayCount: UInt32 = 96, rayWidth: Float = 0.055, plateShare: Float = 0.16,
            plateRise: Float = 0.42, bendFrequency: Float = 0.08, tissueRelief: Float = 0.009
        ) {
            self.ringSpacing = ringSpacing
            self.latewoodFraction = latewoodFraction
            self.fiberDistortion = fiberDistortion
            self.poreDepth = poreDepth
            self.rayVisibility = rayVisibility
            self.rayCount = rayCount
            self.rayWidth = rayWidth
            self.plateShare = plateShare
            self.plateRise = plateRise
            self.bendFrequency = bendFrequency
            self.tissueRelief = tissueRelief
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
            let capacity = Int(shader_weave_words) * UInt32.bitWidth
            switch (columns, rows) {
            case (1...capacity, 1...capacity) where warpOnTop.count <= capacity && warpOnTop.count == columns * rows:
                self.init(warpOnTop, columns: columns, rows: rows)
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
        case timber(
            boardSize: SIMD2<Float>, joint: Float, species: TimberSpecies, cutAngle: Float, contrast: Float, age: Float, earlywood: Color, latewood: Color, patina: Color,
            stockOrigin: SIMD3<Float> = .zero, stockPitch: Float = 0, growthVariation: Float = 0.2, continuousStock: Bool = false)
        case stone(
            veinScale: Float, sharpness: Float, slabSize: SIMD2<Float>, bookmatched: Bool, ground: Color, cloud: Color, vein: Color, cutAngles: SIMD2<Float> = .zero,
            veinAngles: SIMD2<Float> = SIMD2(0.72, 0.34), cutSpacing: Float = 0.001, veinWidth: Float? = nil, veinBend: Float = 0.72, veinRelief: Float? = nil, mineralScale: Float = 0.00035,
            mineralContrast: Float = 0.18, mineralRelief: Float = 0.000008, veinRoughness: Float? = nil)
        case concrete(
            panelSize: SIMD2<Float>, tieGrid: SIMD2<UInt16>, tieRadius: Float, boardWidth: Float, boardRelief: Float, jointWidth: Float, porePitch: Float, poreDensity: Float, stainAngle: Float,
            stainStrength: Float, base: Color, stain: Color, recess: Color, poreRadii: ClosedRange<Float>? = nil, aggregateRadii: ClosedRange<Float>? = nil, poreDepth: Float? = nil,
            aggregatePitch: Float? = nil, aggregateRelief: Float? = nil, aggregateExposure: Float = 0.75, aggregateRoughness: Float? = nil, jointDepth: Float? = nil, tieDepth: Float? = nil,
            boardAngle: Float = 0, stainScale: Float? = nil, removalDepth: Float = 0, aggregateCover: Float = 0, pasteRelief: Float = 0, wash: Float = 0, fracture: Float = 0, poreAspect: Float = 1,
            poreClustering: Float = 0, aggregateLight: Color? = nil, aggregateDark: Color? = nil, pasteScale: Float = 0, matrixScale: Float = 0, boardLength: Float = 0, boardJointWidth: Float = 0,
            boardLift: Float = 0, boardTransferDepth: Float = 0, sawSpacing: Float = 0, sawDepth: Float = 0, tieSeatRadius: Float = 0, tieFill: Float = 0, pasteContrast: Float = 0.58,
            boardContact: Float = 0)
        case masonry(
            bond: MasonryBond, module: SIMD2<Float>, origin: SIMD2<Float>, stagger: Float, mortarWidth: Float, depth: Float, light: Color, dark: Color, mortar: Color, arris: Float? = nil,
            spall: Float = 0, mortarCrown: Float = 0, mortarRoughness: Float = 0.85, faceRelief: Float = 0, facePitch: Float? = nil, faceAngle: Float = 0, faceStretch: Float = 1)
        case fabric(weave: Weave, threadsPerMeter: SIMD2<Float>, twist: Float, threadHeight: Float, warp: Color, weft: Color, yarnWidths: SIMD2<Float> = .one, crimp: Float = 0.28)
        case liquidMetal(speed: Float, flowScale: Float, displacement: Float, radius: Float, shape: LiquidShape, tint: Color)
        case metalFlake(
            pitch: Float, density: Float, flakeRadius: Float, flakeRoughness: Float, binder: Color, light: Color, dark: Color, slope: ClosedRange<Float> = 0.189...0.42,
            tintRange: ClosedRange<Float> = 0.42...1, embedDepth: Float? = nil, centerJitter: Float = 0.64, radiusVariation: Float = 0.3)
        case ceramic(
            tileSize: SIMD2<Float>, joint: Float, depth: Float, crackleScale: Float, crackleWidth: Float, pooling: Float, crackle: Float, glaze: Color, absorption: Color, mortar: Color,
            glazeThickness: Float? = nil, poolReach: Float? = nil, crackleDepth: Float? = nil, mortarRoughness: Float = 0.85, body: Color? = nil, spall: Float = 0, arris: Float? = nil,
            bodyRoughness: Float? = nil, glazeRoughness: Float? = nil)
        case terrazzo(
            chipSize: ClosedRange<Float>, density: Float, chipRelief: Float, binder: Color, chips: [Color], grading: Float = 0.5, angularity: Float = 0.75, chipRoughness: Float? = nil,
            wear: Float = 0.3)
        case machined(
            direction: Machining, center: SIMD2<Float>, angle: Float, grooveSpacing: Float, grooveDepth: Float, tint: Color, jitter: Float = 0.08, jitterScale: SIMD2<Float> = SIMD2(0.2, 0.63),
            crossFrequencies: SIMD2<Float> = SIMD2(2, 1.26))
        case lit(base: Color? = nil, colorReliefMeters: Float = 0)
        case thinFilm(MaterialLighting.Film, base: Color? = nil, angleRadians: Float = 0, thicknessVariationMicrometers: Float = 0)

        public var requiresBakeSource: Bool { requiresSource(allowsDefaultBase: false) }

        internal func requiresSource(allowsDefaultBase: Bool) -> Bool {
            switch self {
            case .lit(let base, let influence), .thinFilm(_, let base, _, let influence): influence != 0 || (!allowsDefaultBase && base == nil)
            case .liquidMetal(_, _, _, _, .alphaMask, _): true
            case .paper, .timber, .stone, .concrete, .masonry, .fabric, .liquidMetal, .metalFlake, .ceramic, .terrazzo, .machined: false
            }
        }
    }
}

internal struct MaterialShader {
    let colors: Set<Color>
    let draw: (SurfaceFinishRecord, Data, Bool, EffectContext) -> EffectDraw

    init<Record: BitwiseCopyable>(
        _ function: MaterialFunction, colors: Set<Color>, payload: (((Color) -> SIMD4<Float>) -> Data)? = nil,
        record: @escaping (SurfaceFinishRecord, (Color) -> SIMD4<Float>, (Color?) -> UInt32) -> Record
    ) {
        self.colors = colors
        self.draw = { finish, studio, hasSource, context in
            let color = context.resolveLinearSRGB
            let uniforms = record(finish, color) { base in base == nil && hasSource ? 1 : 0 }
            return EffectDraw(function, uniforms, payload: payload.map { studio + $0(color) } ?? studio)
        }
    }
}

extension MaterialEffect.Pattern {
    internal var layers: (film: MaterialLighting.Film?, coat: Float, metalness: Float) {
        switch self {
        case .thinFilm(let film, _, _, _): (film, 0, 0)
        case .ceramic: (nil, 1, 0)
        case .liquidMetal, .machined: (nil, 0, 1)
        case .paper, .timber, .stone, .concrete, .masonry, .fabric, .metalFlake, .terrazzo, .lit: (nil, 0, 0)
        }
    }

    internal var shader: MaterialShader {
        let least: Float = 0.000001
        let unit: (Float) -> Float = { min(max($0, 0), 1) }
        let positive: (SIMD2<Float>) -> SIMD2<Float> = { pointwiseMax($0, SIMD2(repeating: least)) }
        func limits(_ range: ClosedRange<Float>) -> SIMD2<Float> { SIMD2(range.lowerBound, range.upperBound) }
        switch self {
        case .paper(let scale, let tooth, let fiber, let laid, let folds, let tint):
            let creases = folds.map { fold in PaperFoldRecord(center: fold.center, angle: Float(fold.angle.radians), relief: fold.relief) }
            return MaterialShader(.paper, colors: [tint]) { _ in
                Data(elements: creases)
            } record: { finish, color, _ in
                PaperRecord(finish: finish, tint: color(tint), scale: max(scale, least), tooth: max(tooth, 0), fiber: max(fiber, 0), laid: max(laid, least), folds: UInt32(creases.count))
            }
        case .timber(let size, let joint, let species, let angle, let contrast, let age, let early, let late, let patina, let stockOrigin, let stockPitch, let growthVariation, let continuousStock):
            return MaterialShader(.timber, colors: [early, late, patina]) { finish, color, _ in
                TimberRecord(
                    finish: finish, earlywood: color(early), latewood: color(late), patina: color(patina), board: positive(size), joint: max(joint, 0), cutAngle: angle,
                    ringSpacing: max(species.ringSpacing, least), latewoodFraction: unit(species.latewoodFraction), fiberDistortion: max(species.fiberDistortion, 0),
                    poreDepth: max(species.poreDepth, 0), rayVisibility: max(species.rayVisibility, 0), contrast: max(contrast, 0), age: max(age, 0), stock: SIMD4(stockOrigin, stockPitch),
                    growthVariation: max(0, growthVariation), continuousStock: continuousStock ? 1 : 0, rayCount: species.rayCount, rayWidth: max(species.rayWidth, 0),
                    plateShare: unit(species.plateShare), plateRise: unit(species.plateRise), bendFrequency: max(species.bendFrequency, 0), tissueRelief: max(species.tissueRelief, 0))
            }
        case .stone(
            let scale, let sharpness, let slab, let mirrored, let ground, let cloud, let vein, let cutAngles, let veinAngles, let cutSpacing, let veinWidth, let veinBend, let veinRelief,
            let mineralScale, let mineralContrast, let mineralRelief, let veinRoughness):
            return MaterialShader(.stone, colors: [ground, cloud, vein]) { finish, color, _ in
                StoneRecord(
                    finish: finish, ground: color(ground), cloud: color(cloud), vein: color(vein), slab: positive(slab), veinScale: max(scale, least), sharpness: max(sharpness, 1),
                    bookmatched: mirrored ? 1 : 0, cutAngles: cutAngles, veinAngles: veinAngles, cutSpacing: cutSpacing, veinWidth: max(veinWidth ?? (scale * 0.085), 0), veinBend: veinBend,
                    veinRelief: veinRelief ?? (scale * -0.0015), mineralScale: max(mineralScale, least), mineralContrast: max(0, mineralContrast), mineralRelief: mineralRelief,
                    veinRoughness: unit(veinRoughness ?? (finish.roughness + 0.08)))
            }
        case .concrete(
            let panel, let holes, let tie, let board, let relief, let joint, let pitch, let density, let angle, let strength, let base, let stain, let recess, let poreRadii, let aggregateRadii,
            let poreDepth, let aggregatePitch, let aggregateRelief, let aggregateExposure, let aggregateRoughness, let jointDepth, let tieDepth, let boardAngle, let stainScale, let removalDepth,
            let aggregateCover, let pasteRelief, let wash, let fracture, let poreAspect, let poreClustering, let aggregateLight, let aggregateDark, let pasteScale, let matrixScale, let boardLength,
            let boardJointWidth, let boardLift, let boardTransferDepth, let sawSpacing, let sawDepth, let tieSeatRadius, let tieFill, let pasteContrast, let boardContact):
            let aggregate = aggregatePitch ?? 0.0042
            return MaterialShader(.concrete, colors: Set([base, stain, recess, aggregateLight, aggregateDark].compactMap(\.self))) { finish, color, _ in
                ConcreteRecord(
                    finish: finish, base: color(base), stain: color(stain), recess: color(recess), panel: positive(panel), ties: SIMD2<Float>(holes), tieRadius: max(tie, 0), boardWidth: board,
                    boardRelief: relief, jointWidth: joint, porePitch: pitch, poreDensity: density, stainAngle: angle, stainStrength: strength, poreSizes: poreRadii.map(limits) ?? .zero,
                    aggregateSizes: aggregateRadii.map(limits) ?? SIMD2(0.19, 0.43) * aggregate, poreDepth: max(poreDepth ?? (0.08 * pitch), 0), aggregatePitch: aggregate,
                    aggregateRelief: aggregateRelief ?? (0.045 * aggregate), aggregateExposure: unit(aggregateExposure), aggregateRoughness: unit(aggregateRoughness ?? finish.roughness),
                    jointDepth: jointDepth ?? (0.7 * joint), tieDepth: max(tieDepth ?? (0.35 * tie), 0), boardAngle: boardAngle, stainScale: stainScale ?? 0, removalDepth: removalDepth,
                    aggregateCover: aggregateCover, pasteRelief: pasteRelief, wash: wash, fracture: unit(fracture), poreAspect: unit(poreAspect), poreClustering: unit(poreClustering),
                    aggregateLight: aggregateLight.map(color) ?? .zero, aggregateDark: aggregateDark.map(color) ?? .zero, pasteScale: pasteScale, matrixScale: matrixScale, boardLength: boardLength,
                    boardJointWidth: boardJointWidth, boardLift: boardLift, boardTransferDepth: boardTransferDepth, sawSpacing: sawSpacing, sawDepth: sawDepth, tieSeatRadius: tieSeatRadius,
                    tieFill: tieFill, pasteContrast: pasteContrast, boardContact: boardContact)
            }
        case .masonry(
            let bond, let size, let origin, let stagger, let mortar, let depth, let light, let dark, let joints, let arris, let spall, let mortarCrown, let mortarRoughness, let faceRelief,
            let facePitch, let faceAngle, let faceStretch):
            let (function, courses): (MaterialFunction, [MasonryCourseRecord]) =
                switch bond {
                case .patterned(let courses) where !courses.isEmpty: (.patternedBond, courses.map { course in MasonryCourseRecord(offset: course.offset, brickWidth: max(course.brickWidth, 0.1)) })
                case .running, .patterned: (.runningBond, [])
                case .flemish: (.flemishBond, [])
                case .herringbone: (.herringbone, [])
                }
            return MaterialShader(function, colors: [light, dark, joints]) { _ in
                Data(elements: courses)
            } record: { finish, color, _ in
                MasonryRecord(
                    finish: finish, light: color(light), dark: color(dark), mortar: color(joints), module: positive(size), origin: origin, stagger: stagger, mortarWidth: max(mortar, least),
                    depth: max(depth, 0), courses: UInt32(courses.count), arris: max(arris ?? (0.2 * mortar), 0), spall: max(0, spall), mortarCrown: mortarCrown,
                    mortarRoughness: unit(mortarRoughness), faceRelief: faceRelief, facePitch: max(facePitch ?? mortar, least), faceAngle: faceAngle, faceStretch: max(faceStretch, 1))
            }
        case .fabric(let weave, let counts, let twist, let height, let warp, let weft, let yarnWidths, let crimp):
            let words = weave.warpOnTop.chunks(ofCount: UInt32.bitWidth).map { cells in
                cells.enumerated().reduce(UInt32.zero) { bits, cell in bits | (cell.element ? 1 << cell.offset : 0) }
            }
            let share = Float(words.reduce(0) { $0 + $1.nonzeroBitCount }) / Float(weave.warpOnTop.count)
            return MaterialShader(.fabric, colors: [warp, weft]) { finish, color, _ in
                var record = FabricRecord(
                    finish: finish, warp: color(warp), weft: color(weft), threads: pointwiseMax(counts, SIMD2(repeating: 1)), twist: twist, threadHeight: max(height, 0),
                    warpShare: share, columns: UInt32(weave.columns), rows: UInt32(weave.rows), warpOnTop: FabricRecord().warpOnTop,
                    yarnWidths: pointwiseMin(.one, positive(yarnWidths)), crimp: crimp)
                withUnsafeMutableBytes(of: &record.warpOnTop) { bytes in
                    words.withUnsafeBytes { unsafe bytes.copyBytes(from: $0) }
                }
                return record
            }
        case .liquidMetal(let speed, let scale, let displacement, let radius, let shape, let tint):
            let (center, extent, masked): (SIMD2<Float>, SIMD2<Float>, UInt32) =
                switch shape {
                case .alphaMask: (.zero, .zero, 1)
                case .roundedBox(let center, let extent): (center, positive(extent), 0)
                }
            return MaterialShader(.liquidMetal, colors: [tint]) { finish, color, _ in
                LiquidMetalRecord(
                    finish: finish, tint: color(tint), center: center, halfExtent: extent, speed: speed, flowScale: max(scale, least), displacement: max(displacement, 0), radius: max(radius, least),
                    masked: masked)
            }
        case .metalFlake(let pitch, let density, let radius, let roughness, let base, let light, let dark, let slope, let tintRange, let embedDepth, let centerJitter, let radiusVariation):
            return MaterialShader(.metalFlake, colors: [base, light, dark]) { finish, color, _ in
                MetalFlakeRecord(
                    finish: finish, binder: color(base), light: color(light), dark: color(dark), pitch: max(pitch, least), density: unit(density), flakeRadius: max(radius, 0),
                    flakeRoughness: unit(roughness), slopeRange: limits(slope), tintRange: limits(tintRange), embedDepth: embedDepth ?? (pitch * 0.12), centerJitter: unit(centerJitter),
                    radiusVariation: unit(radiusVariation))
            }
        case .ceramic(
            let tile, let edge, let depth, let scale, let width, let pool, let crackle, let glaze, let absorption, let mortar, let glazeThickness, let poolReach, let crackleDepth, let mortarRoughness,
            let body, let spall, let arris, let bodyRoughness, let glazeRoughness):
            return MaterialShader(.ceramic, colors: [glaze, absorption, mortar, body ?? glaze]) { finish, color, _ in
                CeramicRecord(
                    finish: finish, glaze: color(glaze), absorption: color(absorption), mortar: color(mortar), tile: positive(tile), joint: max(edge, 0), depth: max(depth, 0),
                    crackleScale: max(scale, least), crackleWidth: max(width, 0), pooling: max(pool, 0), crackle: unit(crackle), glazeThickness: max(glazeThickness ?? (0.1 * depth), 0),
                    poolReach: max(poolReach ?? depth, 0), crackleDepth: max(crackleDepth ?? width, 0), mortarRoughness: unit(mortarRoughness), spall: max(0, spall),
                    arris: max(arris ?? (0.2 * edge), 0), bodyRoughness: unit(bodyRoughness ?? finish.roughness), glazeRoughness: unit(glazeRoughness ?? finish.coatRoughness),
                    body: color(body ?? glaze))
            }
        case .terrazzo(let size, let density, let relief, let binder, let chips, let grading, let angularity, let chipRoughness, let wear):
            let palette = chips.isEmpty ? [binder] : chips
            return MaterialShader(.terrazzo, colors: Set(palette).union([binder])) { color in
                Data(elements: palette.map(color))
            } record: { finish, color, _ in
                TerrazzoRecord(
                    finish: finish, binder: color(binder), smallestChip: max(size.lowerBound, least), largestChip: max(size.upperBound, least), density: unit(density), chipRelief: relief,
                    chips: UInt32(palette.count), grading: grading, angularity: unit(angularity), chipRoughness: unit(chipRoughness ?? (0.8 * finish.roughness)), wear: unit(wear))
            }
        case .machined(let direction, let center, let angle, let groove, let depth, let tint, let jitter, let jitterScale, let crossFrequencies):
            let function: MaterialFunction =
                switch direction {
                case .linear: .linearMachining
                case .circular: .circularMachining
                case .crossed: .crossedMachining
                }
            return MaterialShader(function, colors: [tint]) { finish, color, _ in
                MachinedRecord(
                    finish: finish, tint: color(tint), center: center, angle: angle, grooveSpacing: max(groove, least), grooveDepth: max(depth, 0), jitter: max(0, jitter), jitterScale: jitterScale,
                    crossFrequencies: positive(crossFrequencies))
            }
        case .lit(let base, let relief):
            return MaterialShader(.lit, colors: Set([base].compactMap(\.self))) { finish, color, sourced in
                LitRecord(finish: finish, base: color(base ?? .white), relief: relief, sourced: sourced(base))
            }
        case .thinFilm(_, let base, let angle, let variation):
            return MaterialShader(.thinFilm, colors: Set([base].compactMap(\.self))) { finish, color, sourced in
                ThinFilmRecord(finish: finish, base: color(base ?? .black), cosine: Float(cos(Double(angle))), variation: variation, sourced: sourced(base))
            }
        }
    }
}

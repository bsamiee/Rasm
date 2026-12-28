internal import ChartsLayout
public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import ViewportLayout
internal import simd

// --- [MARKS] ---------------------------------------------------------------------------

extension hatch_family {
    public static let lines = Self(
        angle: 0, origin: .zero, spacing: 1, shift: 0, pen: 0, wander: 0, wave: 2,
        marks: Stroke_marks(length: 0, width: 1, onset: 0, full: 1, breaking: 0, jitter: 0, shortening: 0, thinning: 0, unevenness: 0, leaning: 0, pressure: .zero, taper: .zero), dashes: 0,
        lengths: (0, 0, 0, 0, 0, 0))

    public static let dots = Self.lines.with { family in
        family.dashes = 2
        family.lengths = (0, -1, 0, 0, 0, 0)
    }

    public func with(_ change: (inout Self) -> Void) -> Self {
        var changed = self
        change(&changed)
        return changed
    }
}

extension viewport_mark {
    public init(_ family: hatch_family, ink: SIMD4<Float>, on material: UInt32 = viewport_every_surface, cut: UInt32 = viewport_every_surface) {
        self.init(family: family, ink: ink, material: material, cut: cut)
    }

    public static func hatch(angle: Float, wander: Float, width: Float, crossingFrom onset: Float, over softness: Float, ink: SIMD4<Float>) -> [Self] {
        let first = hatch_family.lines.with { family in
            family.angle = angle
            family.wander = wander
            family.marks.width = width
        }
        let second = first.with { family in
            family.angle = angle + .pi / 2
            family.marks.onset = onset
            family.marks.full = onset + softness
        }
        return [Self(first, ink: ink), Self(second, ink: ink)]
    }

    public static func dots(angle: Float = 0, diameter: Float, ink: SIMD4<Float>) -> [Self] {
        let family = hatch_family.dots.with { family in
            family.angle = angle
            family.marks.width = diameter
        }
        return [Self(family, ink: ink)]
    }

    public static func grid(every major: Float, minor: SIMD4<Float>, heavy: SIMD4<Float>, horizontal: SIMD4<Float>, vertical: SIMD4<Float>, width: Float, heavyWidth: Float) -> [Self] {
        func pair(spacing: Float, pen: Float, _ inks: (SIMD4<Float>, SIMD4<Float>)) -> [Self] {
            [(Float(0), inks.0), (.pi / 2, inks.1)].map { angle, ink in
                Self(
                    hatch_family.lines.with { family in
                        family.angle = angle
                        family.spacing = spacing
                        family.pen = pen
                    }, ink: ink)
            }
        }
        let alone: Float = 0x1p20
        return pair(spacing: 1, pen: width, (minor, minor)) + pair(spacing: major, pen: heavyWidth, (heavy, heavy)) + pair(spacing: alone, pen: heavyWidth, (horizontal, vertical))
    }
}

extension viewport_marks: CameraRecord {
    public static let function = "viewport_marked"

    public static let drawn = Self(
        camera: .init(), frame: viewport_plane(origin: .init(), across: packed_float3(x: 1, y: 0, z: 0), up: packed_float3(x: 0, y: 1, z: 0)), paper: .model, unit: 1e-6, least: 6, growth: 2, aspect: 0.2,
        sharpness: 0, softness: 0, weights: packed_float3(x: 0.2126, y: 0.7152, z: 0.0722), tone: SIMD2(1, 0), gamma: 1, ground: SIMD4(0.96, 0.94, 0.9, 1), outline: .zero, outline_width: 0, reach: .infinity,
        count: 0, seed: 0)

    public static let hidden = Self.drawn.with { marks in
        marks.weights = packed_float3(x: 1, y: 0, z: 0)
        marks.tone = SIMD2(0, 0)
        marks.ground = .zero
        marks.outline_width = 2
    }

    public static let grid = Self.drawn.with { marks in
        marks.paper = .plane
        marks.unit = 1
        marks.least = 4
        marks.growth = 10
        marks.ground = .zero
        marks.reach = 100
    }

    private func laying(_ rows: [viewport_mark], from camera: Camera, in target: any MTLTexture) throws(RenderingError) -> Self {
        try RenderingError.require(1...Int(viewport_most_marks) ~= rows.count, .capacity(rows.count, limit: Int(viewport_most_marks)))
        try RenderingError.require(unit > 0 && growth >= 2 && gamma > 0 && sharpness.isFinite, .parameters)
        return try seen(from: camera, in: target).with { $0.count = UInt32(rows.count) }
    }

    public func pass(
        _ rows: [viewport_mark], over surface: ViewportSurfaces, tone: (any MTLTexture)? = nil, cuts: [ViewportPlane] = [], camera: Camera, into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        try RenderingError.require(paper != .cut || !cuts.isEmpty, .parameters)
        let planes = cuts.isEmpty ? [frame] : cuts.map(\.uniforms)
        return try laying(rows, from: camera, in: target)
            .pass(
                into: target, reading: [surface.places.position], tables: [tone, surface.worldNormal, surface.identity, surface.places.depth], arguments: [.array(rows), .array(planes)])
    }

    public func pass(_ rows: [viewport_mark], on plane: ViewportPlane, behind positions: any MTLTexture, camera: Camera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try laying(rows, from: camera, in: target).with { $0.frame = plane.uniforms }.pass("viewport_plane_marked", into: target, reading: [positions], arguments: [.array(rows)])
    }
}

// --- [ANALYSIS] ------------------------------------------------------------------------

@MemberwiseInit(.public) public struct IsolineMap: Sendable {
    public static let standard = Self()

    public var interval: Float = 0.1
    public var indexEvery: Int = 5
    public var origin: Float = 0
    public var width: Float = 1
    public var indexWidth: Float = 1.8
    public var banding: Float = 0.5
    public var range: ClosedRange<Float> = 0...1
    public var ink: SIMD4<Float> = SIMD4(0.08, 0.08, 0.1, 1)
    public var lane: field_lane = .x

    public func with(_ change: (inout Self) -> Void) -> Self {
        var changed = self
        change(&changed)
        return changed
    }

    public func pass(_ scalar: any MTLTexture, ramp: VisualizationRamp, labels: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.require(interval > 0 && indexEvery > 0, .parameters)
        try target.requireExtent(of: [scalar] + [labels].compactMap(\.self))
        var scale = try range.scale()
        (scale.origin, scale.interval, scale.banding) = (origin, interval, held(banding, in: 0...1))
        return unsafe ScaledPicture(scalar, on: scale, into: target).with { picture in
            unsafe picture.record.lines = chart_isolines(
                origin: origin, interval: interval, every: Float(indexEvery), widths: SIMD2(width, indexWidth), ink: ink)
            unsafe picture.record.value = lane
            unsafe picture.labels = labels
        }.pass(ramp)
    }
}

extension viewport_normal_fit: CameraRecord {
    public static let function = "viewport_normals_fitted"

    public static let scan = Self(camera: .init(), reach: 0.05, samples: 32)

    public func pass(_ surface: ViewportSurfaces, camera: Camera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.require(1...UInt32(viewport_normal_most_samples) ~= samples, .capacity(Int(samples), limit: Int(viewport_normal_most_samples)))
        return try seen(from: camera, in: target).pass(into: target, reading: surface.textures + [surface.places.depth, surface.identity])
    }
}

extension viewport_measure: CameraRecord {
    public static let function = "viewport_measured"

    public static let standard = Self(
        camera: .init(), reading: .angle, axis: packed_float3(x: 0, y: 0, z: 1), north: packed_float3(x: 0, y: 1, z: 0), origin: .init(), tolerance: 0.005, reach: 0.01)

    public func pass(_ surface: ViewportSurfaces, behind scene: (any MTLTexture)? = nil, camera: Camera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(axis)
        return try seen(from: camera, in: target).with { $0.axis = direction }.pass(into: target, reading: surface.textures + [scene, surface.places.depth, surface.identity])
    }
}

extension viewport_light: CameraRecord {
    public static let function = "viewport_lit"

    public static let standard = Self(camera: .init(), ground: packed_float3(x: 0, y: 0, z: 1), ambient: 0, aspect: 1, lamps: 0)

    public func pass(_ surface: ViewportSurfaces, lamps lights: [metal_light], camera: Camera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.require(1...Int(metal_most_lamps) ~= lights.count, .capacity(lights.count, limit: Int(metal_most_lamps)))
        return try seen(from: camera, in: target).with { $0.lamps = UInt32(lights.count) }
            .pass(into: target, reading: surface.textures + [surface.places.depth, surface.identity], arguments: [.array(lights)])
    }
}

@MemberwiseInit(.public) public struct AngleMap: Sendable {
    public enum Measure: Sendable {
        case slope
        case aspect(north: SIMD3<Float>)
        case draft
    }

    public static let standard = Self()

    public var measure: Measure = .slope
    public var axis: SIMD3<Float> = SIMD3(0, 0, 1)
    public var range: ClosedRange<Float> = 0...(.pi / 2)
    public var opacity: Float = 1
    public var bands: Int = 12
    public var isFaceted: Bool = false

    public func passes(_ surface: ViewportSurfaces, ramp: VisualizationRamp, camera: Camera, through angles: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let up = try viewportDirection(axis)
        let (reading, against, north, shift, period): (viewport_reading, SIMD3<Float>, SIMD3<Float>, Float, Float) =
            switch measure {
            case .slope: (.angle, up, .zero, 0, 0)
            case .aspect(let north): (.heading, up, try viewportDirection(north - up * simd_dot(north, up)), 0, 2 * .pi)
            case .draft: (.angle, -up, .zero, .pi / 2, 0)
            }
        let measured = viewport_measure.standard.with { record in
            record.reading = reading
            record.axis = packed_float3(against)
            record.north = packed_float3(north)
        }
        var scale = value_scale(from: range.lowerBound + shift, to: max(range.lowerBound + 1e-6, range.upperBound) + shift).banded(into: Float(max(2, bands)))
        scale.period = period
        let colored = unsafe ScaledPicture(angles, on: scale, into: target).with { picture in unsafe picture.record.coverage = .y }
        return [try measured.pass(isFaceted ? surface.faceted : surface, camera: camera, into: angles), unsafe colored.pass(try ramp.faded(to: held(opacity, in: 0...1)))]
    }
}

// --- [SHADING] -------------------------------------------------------------------------

extension viewport_tone_table: CameraRecord {
    public static let function = "viewport_toned"

    public static let captured = Self(
        camera: .init(), across: .init(tone: .right, range: SIMD2(-1, 1)), down: .init(tone: .up, range: SIMD2(1, -1)), light: packed_float3(x: 0.4, y: 0.6, z: 0.7), turn: 0, material: 1,
        highlight: 0, shininess: 32)

    public static let lit = Self.captured.with { table in
        table.across = .init(tone: .light, range: SIMD2(-1, 1))
        table.down = .init(tone: .depth, range: SIMD2(0, .infinity))
        table.material = 0.4
        table.highlight = 0.5
    }

    public func pass(
        _ surface: ViewportSurfaces, table: (any MTLTexture)? = nil, object: (any MTLTexture)? = nil, colors: [SIMD4<Float>] = [], measure: (any MTLTexture)? = nil, camera: Camera,
        into target: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let direction = try viewportDirection(light)
        let record = try seen(from: camera, in: target).with { table in
            table.light = direction
            table.colors = UInt32(colors.count)
        }
        return try record.pass(into: target, reading: surface.textures, tables: [table, object, measure, surface.identity, surface.places.depth], arguments: [.array(colors.isEmpty ? [.one] : colors)])
    }
}

extension viewport_relief: CameraRecord {
    public static let function = "viewport_relieved"

    public static let creased = Self(camera: .init(), ridge: 0.6, valley: 0.8, edge: 0, reach: 0.5, near_radius: 1, far_radius: 1, far_share: 0)
    public static let edged = Self(camera: .init(), ridge: 0, valley: 0, edge: 1.4, reach: .infinity, near_radius: 2, far_radius: 8, far_share: 0.45)

    public func pass(_ surface: ViewportSurfaces, color: any MTLTexture, camera: Camera, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try seen(from: camera, in: target).pass(into: target, reading: [color] + surface.textures + [surface.places.depth])
    }
}

@MemberwiseInit(.public) public struct ReflectionLines: Sendable {
    public static let standard = Self()

    public var axis: SIMD3<Float> = SIMD3(0, 0, 1)
    public var dark: SIMD3<Float> = SIMD3(repeating: 0.08)
    public var light: SIMD3<Float> = SIMD3(repeating: 0.95)
    public var cycles: Float = 12
    public var softness: Float = 0.12
    public var opacity: Float = 1

    public func with(_ change: (inout Self) -> Void) -> Self {
        var changed = self
        change(&changed)
        return changed
    }

    public func passes(_ surface: ViewportSurfaces, camera: Camera, through angles: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try RenderingError.require(1...Float(field_rows_limit / 16) ~= cycles, .parameters)
        let direction = try viewportDirection(axis)
        let measured = viewport_measure.standard.with { record in
            record.reading = .reflection
            record.axis = packed_float3(direction)
        }
        let colored = unsafe ScaledPicture(angles, on: value_scale(from: 0, to: .pi), into: target).with { picture in unsafe picture.record.coverage = .y }
        return [try measured.pass(surface, camera: camera, into: angles), unsafe colored.pass(stripes)]
    }

    private var stripes: [field_knot] {
        let (last, fade, alpha) = (Int(2 * cycles), held(softness, in: 0...0.25), held(opacity, in: 0...1))
        return (-last...last).reversed().flatMap { edge -> [field_knot] in
            [(Float(edge) / 2 + fade, edge), (Float(edge) / 2 - fade, edge - 1)].map { phase, stripe in
                field_knot(at: acos(held(phase / cycles, in: -1...1)) / .pi, value: SIMD4(stripe.isMultiple(of: 2) ? dark : light, alpha))
            }
        }
    }
}

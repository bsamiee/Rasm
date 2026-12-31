internal import Algorithms
public import Color
internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import ParametersLayout
public import Rendering
public import ShadingLayout
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PictureMeasurement: Sendable {
    @MemberwiseInit(.public) public struct Ranks: Sendable {
        public var shares: [Float]
        public var order: imaging_ranks_order = .ranged
        public var takesLanes = false
    }

    @MemberwiseInit(.public) public struct Scope: Sendable {
        public var drawing: imaging_scope_drawing
        public var marks: [imaging_scope_mark] = []
        public var size: SIMD2<Int> = .zero

        fileprivate var bins: Int { Int(drawing.scope.columns) * Int(drawing.scope.rows) * Int(drawing.scope.planes) }

        public static func role(_ role: imaging_measurement_role, of scope: Int) -> imaging_measurement_role? {
            let isNamed = (0..<Int(imaging_scope_limit)).contains(scope) && [.drawing, .counts, .cells].contains(role)
            return isNamed ? imaging_measurement_role(rawValue: imaging_scope_role(UInt32(scope), role)) : nil
        }
    }

    public struct Reading: Sendable {
        public let mean: SIMD4<Float>
        public let deviation: SIMD4<Float>
        public let least: SIMD4<Float>
        public let greatest: SIMD4<Float>
        public let weight: Float
        public let count: Float
        public let share: Float
        public let coverage: Float
        public let place: SIMD2<Float>
        public let spread: SIMD2<Float>
        public let peak: SIMD2<Float>

        fileprivate init(_ columns: ArraySlice<SIMD4<Float>>) {
            func column(_ column: imaging_measured_column) -> SIMD4<Float> { columns[columns.startIndex + Int(column.rawValue)] }
            (mean, deviation, least, greatest) = (column(.mean), column(.deviation), column(.least), column(.greatest))
            let amount = column(.amount)
            (weight, count, share, coverage) = (amount.x, amount.y, amount.z, amount.w)
            (place, spread, peak) = (column(.place).lowHalf, column(.place).highHalf, column(.peak).lowHalf)
        }
    }

    public struct Answers: Sendable {
        public let readings: [Reading]
        public let followed: [Reading]
        public let ranks: [SIMD4<Float>]
        public let palette: [(color: SIMD3<Float>, share: Float, place: SIMD2<Float>)]
        public let tallies: [[UInt32]]
        public let tones: [SIMD4<Float>]
        public let patches: [SIMD4<Float>]

        fileprivate init(_ held: Held, to asked: PictureMeasurement) throws(RenderingError) {
            let texels = try held.tables.mapValues { table throws(RenderingError) in try table.rgba32FloatTexels() }
            func table(_ role: imaging_measurement_role) -> [SIMD4<Float>] { texels[role] ?? [] }
            func rows(_ role: imaging_measurement_role) -> [Reading] { table(role).chunks(ofCount: Int(imaging_measured_columns)).map(Reading.init) }
            let colors = table(.palette)
            let half = colors.count / 2
            (readings, followed, ranks, tones, patches) = (rows(.readings), rows(.followed), table(.ranks), table(.tones), table(.patches))
            palette = zip(colors.prefix(half), colors.dropFirst(half)).filter { color, _ in color.w > 0 }.map { color, place in
                (color: SIMD3<Float>(color.x, color.y, color.z), share: color.w, place: SIMD2<Float>(place.x, place.y))
            }
            let bins = asked.scopes.map(\.bins)
            tallies = withExtendedLifetime(held.tallies) { buffer in
                let counts = unsafe UnsafeBufferPointer(start: buffer?.contents().assumingMemoryBound(to: UInt32.self), count: bins.reduce(0, +))
                return zip(bins, bins.reductions(0, +)).map { count, start in unsafe Array(counts[start..<(start + count)]) }
            }
        }
    }

    fileprivate struct Held {
        let tables: [imaging_measurement_role: any MTLTexture]
        let tallies: (any MTLBuffer)?

        init(_ asked: PictureMeasurement, on device: any MTLDevice) throws(RenderingError) {
            try asked.requireStated(on: device)
            let rows = SIMD2(Int(imaging_measured_columns), asked.rows.count)
            let sizes: [imaging_measurement_role: SIMD2<Int>?] = [
                .readings: rows, .followed: asked.followed.map { _ in rows }, .ranks: asked.ranks.map { ranks in SIMD2(ranks.shares.count, 1) },
                .palette: asked.palette.map { palette in SIMD2(Int(palette.count), 2) }, .tones: asked.tiles.map { tiles in SIMD2(Int(tiles.columns), Int(tiles.rows)) },
                .patches: asked.patches.map { patches in SIMD2(Int(patches.columns), Int(patches.rows)) }
            ]
            tables = try sizes.compactMapValues(\.self).mapValues { size throws(RenderingError) in try device.texture(width: size.x, height: size.y, storage: .shared) }
            tallies = asked.tallyBytes == 0 ? nil : try device.buffer(of: UInt32.self, count: asked.tallyBytes / MemoryLayout<UInt32>.stride, options: .storageModeShared)
        }

        var resources: [imaging_measurement_role: Pass.Plan.Resource] {
            var resources = tables.mapValues { table in Pass.Plan.Resource.texture(table) }
            resources[.tallies] = tallies.map { counts in .buffer(counts) }
            return resources
        }
    }

    private static let mostRows = 1 << 14

    public var rows: [imaging_measured]
    public var isSingleColumn = false
    public var followed: imaging_followed? = nil
    public var ranks: Ranks? = nil
    public var palette: imaging_palette? = nil
    public var scopes: [Scope] = []
    public var tiles: imaging_tiles? = nil
    public var patches: imaging_patches? = nil
    public var sum: imaging_running_sum? = nil
    public var alignment: packed_float3x2 = .init()
    public var samples: UInt32 = 0
    public var part: imaging_part = .init()

    // --- [LIMITS]

    private var tallyBytes: Int { scopes.lazy.map(\.bins).reduce(0, +) * MemoryLayout<UInt32>.stride }

    private func requireStated(on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require((1...Self.mostRows).contains(rows.count), .capacity(rows.count, limit: Self.mostRows))
        try RenderingError.require(ranks.map { ranks in (1...Int(imaging_ranks_limit)).contains(ranks.shares.count) } ?? true, .capacity(ranks?.shares.count ?? 0, limit: Int(imaging_ranks_limit)))
        try RenderingError.require(scopes.count <= Int(imaging_scope_limit), .capacity(scopes.count, limit: Int(imaging_scope_limit)))
        let (sides, marks) = (1...imaging_scope_most_bins, scopes.lazy.map(\.marks.count).max() ?? 0)
        let isStated = scopes.allSatisfy { scope in
            let held = scope.drawing.scope
            return sides.contains(held.columns) && sides.contains(held.rows) && (1...imaging_scope_planes).contains(held.planes) && scope.size.min() >= 0 && scope.size.max() <= Int(UInt32.max)
        }
        try RenderingError.require(isStated, .parameters)
        try RenderingError.require(marks <= Int(imaging_scope_most_marks), .capacity(marks, limit: Int(imaging_scope_most_marks)))
        try RenderingError.require(tallyBytes <= device.maxBufferLength, .capacity(tallyBytes, limit: device.maxBufferLength))
    }

    private func tallies(in resource: Pass.Plan.Resource) throws(RenderingError) -> (buffer: (any MTLBuffer)?, offset: Int, length: Int, bytes: [UInt8]) {
        switch resource {
        case .buffer(let buffer, let offset, let length, _, _): (buffer, offset, offset < 0 ? 0 : min(length ?? .max, buffer.length - offset), [])
        case .bytes(let bytes, _, _): (nil, 0, bytes.count, bytes)
        case .texture, .destination, .expected: throw .unmet(.requiredInput)
        }
    }

    // --- [PLANS]

    public func plan(
        of picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource] = [:], writing: [imaging_measurement_role: Pass.Plan.Resource] = [:],
        making: Set<imaging_measurement_role> = [], stream: Pass.Plan.Stream? = nil
    ) throws(RenderingError) -> Pass.Plan {
        try requireStated(on: picture.device)
        let counts = [reading[.tallies], writing[.tallies].flatMap { counts in counts.buffer == nil ? nil : counts }].compactMap(\.self)
        let rooms = try counts.map(tallies)
        try RenderingError.require(rooms.allSatisfy { room in room.length >= tallyBytes }, .capacity(tallyBytes, limit: rooms.map(\.length).min() ?? 0))
        let read = reading.merging([.picture: .texture(picture)]) { _, scene in scene }
        return unsafe Pass.Plan(imaging_measurement_plan, size: picture.extent, reading: read, writing: writing, making: making, stream: stream, library: .imaging) { arena in
            let ranked = unsafe ranks.map { ranks in unsafe imaging_ranks(shares: arena.copy(ranks.shares), count: ranks.shares.count, order: ranks.order, lanes: ranks.takesLanes ? 1 : 0) }
            let views = unsafe scopes.map { scope in
                unsafe imaging_scope_view(drawing: scope.drawing, marks: arena.buffer(scope.marks), mark_count: scope.marks.count, width: UInt32(scope.size.x), height: UInt32(scope.size.y))
            }
            return unsafe imaging_measurement(
                rows: arena.copy(rows), row_count: rows.count, single: isSingleColumn ? 1 : 0, followed: arena.stored(followed), ranks: arena.stored(ranked), palette: arena.stored(palette),
                scopes: arena.buffer(views), scope_count: views.count, tiles: arena.stored(tiles), patches: arena.stored(patches), sum: arena.stored(sum), alignment: alignment, samples: samples,
                part: part)
        }
    }

    // --- [ANSWERS]

    public func answers(
        of picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource] = [:], following stream: Pass.Plan.Stream? = nil, using renderer: Renderer
    ) async throws(RenderingError) -> Answers { try await answers(of: [(picture, reading)], following: stream, using: renderer)[0] }

    public func answers(
        of frames: [(picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource])], following stream: Pass.Plan.Stream? = nil, using renderer: Renderer
    ) async throws(RenderingError) -> [Answers] {
        var asking = self
        asking.isSingleColumn = false
        let held = try frames.map { _ throws(RenderingError) in try Held(asking, on: renderer.device) }
        let passes = try zip(frames, held).map { frame, result throws(RenderingError) -> [Pass] in
            let pass = Pass.plan(try asking.plan(of: frame.picture, reading: frame.reading, writing: result.resources, stream: stream))
            switch (try frame.reading[.tallies].map(asking.tallies), result.tallies) {
            case (nil, _), (_, nil): return [pass]
            case (let given?, let target?):
                let source: any MTLBuffer =
                    switch given.buffer {
                    case let buffer?: buffer
                    case nil: try renderer.device.buffer(copying: given.bytes.span)
                    }
                return [pass, .copy(from: source, to: target, size: target.length, sourceOffset: given.offset)]
            }
        }
        _ = try await renderer.run(Array(passes.joined()))
        return try held.map { held throws(RenderingError) in try Answers(held, to: asking) }
    }

    public static func digest(of picture: any MTLTexture, using renderer: Renderer) async throws(RenderingError) -> SIMD4<UInt32> {
        let words = try renderer.device.buffer(copying: SIMD4<UInt32>.zero)
        let plan = try Self(rows: [.init()]).plan(of: picture, writing: [.digest: .buffer(words)])
        _ = try await renderer.run([.plan(plan)])
        return withExtendedLifetime(words) { words in unsafe words.contents().load(as: SIMD4<UInt32>.self) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RasterRevision {
    public func answers(
        longestSide: Int? = nil, using renderer: Renderer, to question: (imaging_measured) throws(RenderingError) -> PictureMeasurement
    ) async throws(RenderingError) -> PictureMeasurement.Answers {
        let color = PixelContract(keeping: layout)
        let texture = try await renderer.imageContext(color: color).picture(of: self, longestSide: longestSide).texture
        var pixels = imaging_measured(.channels, light: color.drawableColorSpace.gamut.luminanceWeights)
        pixels.coverage = 1
        return try await question(pixels).answers(of: texture, using: renderer)
    }
}

extension imaging_measures {
    public static let channels = Self(x: .red, y: .green, z: .blue, w: .light)
    public static let levels = Self(x: .light, y: .peak, z: .least, w: .spread)
}

extension imaging_measured {
    public init(_ measures: imaging_measures, light: SIMD3<Float> = Gamut.sRGB.luminanceWeights, alpha: shading_color_alpha = .premultiplied) {
        self.init()
        (self.measures, self.light, self.alpha) = (measures, imaging_light_weights(light), alpha)
    }
}

extension imaging_scope {
    public static func histogram(of pixels: imaging_measured, bins: Int, perStop: Float, from start: Float = 1, toe: Float = 1) throws(RenderingError) -> Self {
        let size = try bounded(SIMD2(bins, 1))
        return Self(
            kind: .histogram, columns: size.x, rows: size.y, planes: UInt32(imaging_scope_planes), levels: .init(stops: 1, start: start, bins: perStop, toe: toe), to_plane: .init(), seed: 0,
            pixels: pixels)
    }

    public static func waveform(of pixels: imaging_measured, size: SIMD2<Int>) throws(RenderingError) -> Self {
        let size = try bounded(size)
        return Self(
            kind: .waveform, columns: size.x, rows: size.y, planes: UInt32(imaging_scope_planes), levels: .init(stops: 0, start: 0, bins: Float(size.y), toe: 0), to_plane: .init(), seed: 0,
            pixels: pixels)
    }

    public static func vectorscope(of pixels: imaging_measured, size: SIMD2<Int>, toYPbPr transform: packed_float4x4, magnification: Float) throws(RenderingError) -> Self {
        try plane(of: pixels, size: size, placing: transform, by: simd_float4x4(.zero, SIMD4(magnification, 0, 0, 0), SIMD4(0, magnification, 0, 0), SIMD4(0.5, 0.5, 0, 1)))
    }

    public static func chromaticity(of pixels: imaging_measured, size: SIMD2<Int>, toXYZ transform: packed_float4x4) throws(RenderingError) -> Self {
        try plane(of: pixels, size: size, placing: transform, by: simd_float4x4(SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1), SIMD4(0, 0, 0, 1), .zero))
    }

    private static func bounded(_ size: SIMD2<Int>) throws(RenderingError) -> SIMD2<UInt32> {
        try RenderingError.require(size.min() > 0 && size.max() <= Int(imaging_scope_most_bins), .capacity(size.max(), limit: Int(imaging_scope_most_bins)))
        return SIMD2<UInt32>(truncatingIfNeeded: size)
    }

    private static func plane(of pixels: imaging_measured, size: SIMD2<Int>, placing color: packed_float4x4, by place: simd_float4x4) throws(RenderingError) -> Self {
        let size = try bounded(size)
        let columns = (place * simd_float4x4(color.rows.0, color.rows.1, color.rows.2, color.rows.3)).columns
        return Self(kind: .plane, columns: size.x, rows: size.y, planes: 1, levels: .init(), to_plane: .init(rows: (columns.0, columns.1, columns.2, columns.3)), seed: 0, pixels: pixels)
    }
}

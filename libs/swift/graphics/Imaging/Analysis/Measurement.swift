internal import Algorithms
public import Color
internal import Concurrency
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
        public let peakValue: Float
        public let peakWeight: Float

        fileprivate init(_ columns: ArraySlice<SIMD4<Float>>) {
            func column(_ column: imaging_measured_column) -> SIMD4<Float> { columns[columns.startIndex + Int(column.rawValue)] }
            (mean, deviation, least, greatest) = (column(.mean), column(.deviation), column(.least), column(.greatest))
            let amount = column(.amount)
            (weight, count, share, coverage) = (amount.x, amount.y, amount.z, amount.w)
            let (location, maximum) = (column(.place), column(.peak))
            (place, spread, peak, peakValue, peakWeight) = (location.lowHalf, location.highHalf, maximum.lowHalf, maximum.z, maximum.w)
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

        fileprivate init(_ held: Held, bins: [Range<Int>]) throws(RenderingError) {
            func table(_ role: imaging_measurement_role) throws(RenderingError) -> [SIMD4<Float>] { try held.tables[role]?.rgba32FloatTexels() ?? [] }
            func rows(_ role: imaging_measurement_role) throws(RenderingError) -> [Reading] { try table(role).chunks(ofCount: Int(imaging_measured_columns)).map(Reading.init) }
            (readings, followed, ranks, tones, patches) = try (rows(.readings), rows(.followed), table(.ranks), table(.tones), table(.patches))
            let colors = try table(.palette)
            let columns = held.tables[.palette]?.width ?? 0
            palette = zip(colors.prefix(columns), colors.dropFirst(columns)).compactMap { color, place in
                color.w > 0 ? (color: SIMD3<Float>(color.x, color.y, color.z), share: color.w, place: place.lowHalf) : nil
            }
            tallies =
                switch held.tallies {
                case .bytes(let bytes, _, _)?: bins.map { range in range.map { index in bytes.span.bytes.load(fromByteOffset: index * MemoryLayout<UInt32>.stride, as: UInt32.self) } }
                case .buffer(let buffer, _, _, _, _)?:
                    try unsafe buffer.withRows(of: UInt32.self) { counts in bins.map { range in counts.extracting(range).withUnsafeBufferPointer { rows in unsafe Array(rows) } } }
                default: []
                }
        }
    }

    fileprivate struct Held {
        let tables: [imaging_measurement_role: any MTLTexture]
        let tallies: Pass.Plan.Resource?
        let passes: [Pass]
    }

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

    public func plan(
        of picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource] = [:], writing: [imaging_measurement_role: Pass.Plan.Resource] = [:],
        making: Set<imaging_measurement_role> = [], stream: Pass.Plan.Stream? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let count = try tallyCount(on: picture.device)
        try Self.requireTallies(reading[.tallies], count: count, on: picture.device)
        try Self.requireTallies(writing[.tallies], count: count, on: picture.device)
        return measured(of: picture, reading: reading, writing: writing, making: making, stream: stream)
    }

    private func measured(
        of picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource], writing: [imaging_measurement_role: Pass.Plan.Resource], making: Set<imaging_measurement_role>,
        stream: Pass.Plan.Stream?
    ) -> Pass.Plan {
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

    public func answers(
        of picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource] = [:], following stream: Pass.Plan.Stream? = nil, using renderer: Renderer
    ) async throws(RenderingError) -> Answers { try await answers(of: [(picture, reading)], following: stream, using: renderer)[0] }

    public func answers(
        of frames: [(picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource])], following stream: Pass.Plan.Stream? = nil, using renderer: Renderer
    ) async throws(RenderingError) -> [Answers] {
        try RenderingError.checkCancellation()
        var asking = self
        asking.isSingleColumn = false
        let device = renderer.device
        let table = SIMD2(Int(imaging_measured_columns), rows.count)
        let sizes: [imaging_measurement_role: SIMD2<Int>?] = [
            .readings: table, .followed: followed.map { _ in table }, .ranks: ranks.map { SIMD2($0.shares.count, 1) }, .palette: palette.map { SIMD2(Int($0.count), 2) },
            .tones: tiles.map { SIMD2(Int($0.columns), Int($0.rows)) }, .patches: patches.map { SIMD2(Int($0.columns), Int($0.rows)) }
        ]
        let requested = sizes.compactMapValues(\.self)
        let count = try asking.tallyCount(on: device)
        let longest = requested.values.lazy.map { $0.max() }.max() ?? 0
        try RenderingError.require(longest <= device.maximumTexture2DExtent, .capacity(longest, limit: device.maximumTexture2DExtent))
        try frames.forEach { frame throws(RenderingError) in
            try RenderingError.checkCancellation()
            try RenderingError.require(frame.picture.device === device, .sameDevice)
            try RenderingError.requireCompatible(frame.reading.values.compactMap(\.texture), frame.picture)
            try Self.requireTallies(frame.reading[.tallies], count: count, on: device, forReadback: true)
            try frame.reading.lazy.filter { requested[$0.key] != nil }.forEach { role, resource throws(RenderingError) in
                try RenderingError.require([imaging_measurement_role.readings, .ranks, .palette].contains(role), .parameters)
                let source = try RenderingError.require(resource.texture, or: .unmet(.requiredInput))
                try RenderingError.require(source.extent == requested[role], .matchingExtent)
                try RenderingError.require(source.pixelFormat == .rgba32Float, .pixelFormat(.rgba32Float))
            }
        }
        let held = try frames.map { frame throws(RenderingError) in
            try RenderingError.checkCancellation()
            let tables = try requested.mapValues { size throws(RenderingError) in try device.texture(width: size.x, height: size.y, storage: .shared) }
            let supplied = frame.reading[.tallies]
            let tallies: Pass.Plan.Resource? =
                switch supplied {
                case _ where count == 0: nil
                case .bytes?: supplied
                default: .buffer(try device.buffer(of: UInt32.self, count: count, options: .storageModeShared))
                }
            var outputs = tables.filter { role, _ in frame.reading[role] == nil }.resources
            outputs[.tallies] = supplied == nil ? tallies : nil
            let measured: [Pass] = outputs.isEmpty ? [] : [.plan(asking.measured(of: frame.picture, reading: frame.reading, writing: outputs, making: [], stream: stream))]
            let copies = tables.compactMap { role, table in frame.reading[role]?.texture.map { texture in Pass.copy(from: texture, to: table) } }
            let counts: [Pass] =
                switch (supplied, tallies?.buffer) {
                case (.buffer(let buffer, let offset, _, _, _)?, let target?): [.copy(from: buffer, to: target, size: target.length, sourceOffset: offset)]
                default: []
                }
            return Held(tables: tables, tallies: tallies, passes: measured + copies + counts)
        }
        _ = try await renderer.run(held.flatMap(\.passes))
        let bins = scopes.reductions(0) { start, scope in start + scope.bins }.adjacentPairs().map { start, end in start..<end }
        return try held.map { result throws(RenderingError) in
            try RenderingError.checkCancellation()
            return try Answers(result, bins: bins)
        }
    }

    public static func digest(of picture: any MTLTexture, using renderer: Renderer) async throws(RenderingError) -> SIMD4<UInt32> {
        let words = try renderer.device.buffer(copying: SIMD4<UInt32>.zero)
        let plan = try Self(rows: [.init()]).plan(of: picture, writing: [.digest: .buffer(words)])
        _ = try await renderer.run([.plan(plan)])
        return try unsafe words.withRows(of: SIMD4<UInt32>.self, count: 1) { digest in digest[0] }
    }

    private func tallyCount(on device: any MTLDevice) throws(RenderingError) -> Int {
        let mostRows = Int(imaging_measurement_row_limit)
        try RenderingError.require((1...mostRows).contains(rows.count), .capacity(rows.count, limit: mostRows))
        let shares = ranks?.shares ?? []
        let limit = Int(imaging_ranks_limit)
        try RenderingError.require(ranks == nil || (1...limit).contains(shares.count), .capacity(shares.count, limit: limit))
        try RenderingError.require(shares.allSatisfy { (0...1).contains($0) }, .parameters)
        try RenderingError.require(none: palette?.refusals ?? [])
        try RenderingError.require(none: tiles?.refusals ?? [])
        try RenderingError.require(none: patches?.refusals ?? [])
        try RenderingError.require(tiles.map { $0.low <= $0.high } ?? true, .parameters)
        try RenderingError.require(scopes.count <= Int(imaging_scope_limit), .capacity(scopes.count, limit: Int(imaging_scope_limit)))
        let (sides, marks) = (1...imaging_scope_most_bins, scopes.lazy.map(\.marks.count).max() ?? 0)
        let isStated = scopes.allSatisfy { scope in
            let held = scope.drawing.scope
            return sides.contains(held.columns) && sides.contains(held.rows) && (1...imaging_scope_planes).contains(held.planes)
                && (scope.size == .zero || (scope.size.min() > 0 && scope.size.max() <= device.maximumTexture2DExtent))
        }
        try RenderingError.require(isStated, .parameters)
        try RenderingError.require(marks <= Int(imaging_scope_most_marks), .capacity(marks, limit: Int(imaging_scope_most_marks)))
        let count = scopes.lazy.map(\.bins).reduce(0, +)
        let bytes = count * MemoryLayout<UInt32>.stride
        try RenderingError.require(bytes <= device.maxBufferLength, .capacity(bytes, limit: device.maxBufferLength))
        return count
    }

    private static func requireTallies(_ held: Pass.Plan.Resource?, count: Int, on device: any MTLDevice, forReadback: Bool = false) throws(RenderingError) {
        let needed = count * MemoryLayout<UInt32>.stride
        let available: Int
        switch held {
        case nil: return
        case .expected where !forReadback: return
        case .buffer(let buffer, let offset, let length, _, _):
            try RenderingError.require(buffer.device === device, .sameDevice)
            available = try buffer.region(offset: offset, length: length).count
        case .bytes(let bytes, _, _): available = bytes.count
        default: throw .unmet(.requiredInput)
        }
        try RenderingError.require(needed <= available, .capacity(needed, limit: available))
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
        try RenderingError.require(size.min() > 0, .parameters)
        try RenderingError.require(size.max() <= Int(imaging_scope_most_bins), .capacity(size.max(), limit: Int(imaging_scope_most_bins)))
        return SIMD2<UInt32>(truncatingIfNeeded: size)
    }

    private static func plane(of pixels: imaging_measured, size: SIMD2<Int>, placing color: packed_float4x4, by place: simd_float4x4) throws(RenderingError) -> Self {
        let size = try bounded(size)
        let columns = (place * simd_float4x4(color.rows.0, color.rows.1, color.rows.2, color.rows.3)).columns
        return Self(kind: .plane, columns: size.x, rows: size.y, planes: 1, levels: .init(), to_plane: .init(rows: (columns.0, columns.1, columns.2, columns.3)), seed: 0, pixels: pixels)
    }
}

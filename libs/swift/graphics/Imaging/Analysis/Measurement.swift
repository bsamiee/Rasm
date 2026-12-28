internal import Algorithms
public import Color
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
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
            func column(_ column: Measured_column) -> SIMD4<Float> { columns[columns.startIndex + Int(column.rawValue)] }
            (mean, deviation, least, greatest) = (column(.measured_column_mean), column(.measured_column_deviation), column(.measured_column_least), column(.measured_column_greatest))
            let amount = column(.measured_column_amount)
            (weight, count, share, coverage) = (amount.x, amount.y, amount.z, amount.w)
            (place, spread, peak) = (column(.measured_column_place).lowHalf, column(.measured_column_place).highHalf, column(.measured_column_peak).lowHalf)
        }
    }

    public struct Answers: Sendable {
        public let readings: [Reading]
        public let ranks: [SIMD4<Float>]
        public let palette: [(color: SIMD3<Float>, share: Float, place: SIMD2<Float>)]
        public let tallies: [UInt32]
        public let tones: [SIMD4<Float>]
        public let patches: [SIMD4<Float>]
    }

    private struct Parts {
        var followed = Imaging_followed()
        var palette = imaging_palette()
        var tiles = imaging_tiles()
        var patches = imaging_patches()
        var sum = imaging_running_sum()
    }

    public var rows: [Imaging_measured]
    public var isSingleColumn = false
    public var followed: Imaging_followed? = nil
    public var ranks: Ranks? = nil
    public var palette: imaging_palette? = nil
    public var scope: Scope? = nil
    public var tiles: imaging_tiles? = nil
    public var patches: imaging_patches? = nil
    public var sum: imaging_running_sum? = nil
    public var alignment: metal_packed_float3x2 = .init()
    public var samples: UInt32 = 0
    public var part: imaging_part = .init()

    // --- [PLANS]

    public func plan(
        of picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource] = [:], writing: [imaging_measurement_role: Pass.Plan.Resource] = [:],
        making: Set<imaging_measurement_role> = [], stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let read = reading.merging([.picture: .texture(picture)]) { _, scene in scene }
        return Pass.Plan(
            size: SIMD2(picture.width, picture.height), reading: read.mapValues(Optional.some), writing: writing, making: making, stream: stream, library: .imaging
        ) { request, storage, size, refusal in
            unsafe withRecord { record in unsafe imaging_measurement_plan(record, request, storage, size, refusal) }
        }
    }

    // --- [ANSWERS]

    public func answers(
        of picture: any MTLTexture, reading: [imaging_measurement_role: Pass.Plan.Resource] = [:], using renderer: Renderer
    ) async throws(RenderingError) -> Answers {
        var asked = self
        asked.isSingleColumn = false
        let sizes: [imaging_measurement_role: SIMD2<Int>?] = [
            .readings: SIMD2(Int(measured_columns), rows.count), .ranks: ranks.map { ranks in SIMD2(ranks.shares.count, 1) }, .palette: palette.map { palette in SIMD2(Int(palette.count), 2) },
            .tones: tiles.map { tiles in SIMD2(Int(tiles.columns), Int(tiles.rows)) }, .patches: patches.map { patches in SIMD2(Int(patches.columns), Int(patches.rows)) }
        ]
        let tables = try sizes.compactMapValues(\.self).mapValues { size throws(RenderingError) in
            try ImageGPU.texture(on: renderer.device, width: size.x, height: size.y, format: .rgba32Float, storage: .shared, usage: [.shaderRead, .shaderWrite])
        }
        let bins = scope.map { scope in Int(scope.drawing.scope.columns) * Int(scope.drawing.scope.rows) * Int(scope.drawing.scope.planes) } ?? 0
        let empty = [UInt32](repeating: 0, count: bins)
        let tallies = try renderer.device.buffer(copying: empty.span)
        let writing = tables.mapValues { table in Pass.Plan.Resource.texture(table) }.merging(bins == 0 ? [:] : [.tallies: .buffer(tallies)]) { table, _ in table }
        _ = try await renderer.run([.plan(asked.plan(of: picture, reading: reading, writing: writing))])
        let texels = tables.mapValues(ImageGPU.texels)
        let readings = (texels[.readings] ?? []).chunks(ofCount: Int(measured_columns)).map(Reading.init)
        let colors = texels[.palette] ?? []
        let half = colors.count / 2
        let swatches = zip(colors.prefix(half), colors.dropFirst(half)).filter { color, _ in color.w > 0 }.map { color, place in
            (color: SIMD3<Float>(color.x, color.y, color.z), share: color.w, place: SIMD2<Float>(place.x, place.y))
        }
        let counts = unsafe Array(UnsafeBufferPointer(start: tallies.contents().assumingMemoryBound(to: UInt32.self), count: bins))
        return Answers(readings: readings, ranks: texels[.ranks] ?? [], palette: swatches, tallies: counts, tones: texels[.tones] ?? [], patches: texels[.patches] ?? [])
    }

    public static func digest(of picture: any MTLTexture, using renderer: Renderer) async throws(RenderingError) -> SIMD4<UInt32> {
        let words = try renderer.device.buffer(copying: SIMD4<UInt32>.zero)
        _ = try await renderer.run([.plan(Self(rows: [.init()]).plan(of: picture, writing: [.digest: .buffer(words)]))])
        return unsafe words.contents().load(as: SIMD4<UInt32>.self)
    }

    private func withRecord(_ body: (UnsafePointer<imaging_measurement>) -> Int) -> Int {
        let parts = Parts(followed: followed ?? .init(), palette: palette ?? .init(), tiles: tiles ?? .init(), patches: patches ?? .init(), sum: sum ?? .init())
        let (shares, marks) = (ranks?.shares ?? [], scope?.marks ?? [])
        return rows.withUnsafeBufferPointer { rows in
            shares.withUnsafeBufferPointer { shares in
                marks.withUnsafeBufferPointer { marks in
                    withUnsafePointer(to: parts) { parts in
                        let ranked = unsafe shares.baseAddress.map { first in
                            unsafe imaging_ranks(shares: first, count: shares.count, order: ranks?.order ?? .ranged, lanes: ranks?.takesLanes == true ? 1 : 0)
                        }
                        let view = unsafe imaging_scope_view(
                            drawing: scope?.drawing ?? .init(), marks: marks.baseAddress, mark_count: marks.count, width: UInt32(scope?.size.x ?? 0), height: UInt32(scope?.size.y ?? 0))
                        return withUnsafePointer(to: view) { view in
                            unsafe [ranked].compactMap(\.self).withUnsafeBufferPointer { ranked in
                                unsafe withUnsafePointer(
                                    to: imaging_measurement(
                                        rows: rows.baseAddress.unsafelyUnwrapped, row_count: rows.count, single: isSingleColumn ? 1 : 0, followed: followed == nil ? nil : parts.pointer(to: \.followed),
                                        ranks: ranks == nil ? nil : ranked.baseAddress, palette: palette == nil ? nil : parts.pointer(to: \.palette), scope: scope == nil ? nil : view,
                                        tiles: tiles == nil ? nil : parts.pointer(to: \.tiles), patches: patches == nil ? nil : parts.pointer(to: \.patches),
                                        sum: sum == nil ? nil : parts.pointer(to: \.sum), alignment: alignment, samples: samples, part: part), body)
                            }
                        }
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RasterRevision {
    public func answers(
        longestSide: Int? = nil, using renderer: Renderer, to question: (Imaging_measured) throws(RenderingError) -> PictureMeasurement
    ) async throws(RenderingError) -> PictureMeasurement.Answers {
        let color = PixelContract(keeping: layout)
        let texture = try await renderer.imageContext(color: color).picture(of: self, longestSide: longestSide).texture
        var pixels = Imaging_measured(.channels, light: color.drawableColorSpace.gamut.luminanceWeights)
        pixels.coverage = 1
        return try await question(pixels).answers(of: texture, using: renderer)
    }
}

extension imaging_measures {
    public static let channels = Self(x: .red, y: .green, z: .blue, w: .light)
    public static let levels = Self(x: .light, y: .peak, z: .least, w: .spread)
}

extension Imaging_measured {
    public init(_ measures: imaging_measures, light: SIMD3<Float> = Gamut.sRGB.luminanceWeights, alpha: metal_pixel_alpha = .premultiplied) {
        self.init()
        (self.measures, self.light, self.alpha) = (measures, Light_weights(light), alpha)
    }
}

extension imaging_scope {
    public static func histogram(of pixels: Imaging_measured, bins: Int, perStop: Float, from start: Float = 1, toe: Float = 1) -> Self {
        Self(
            kind: .histogram, columns: UInt32(bins), rows: 1, planes: UInt32(imaging_scope_planes), levels: .init(stops: 1, start: start, bins: perStop, toe: toe), to_plane: .init(), seed: 0,
            pixels: pixels)
    }

    public static func waveform(of pixels: Imaging_measured, size: SIMD2<Int>) -> Self {
        Self(
            kind: .waveform, columns: UInt32(size.x), rows: UInt32(size.y), planes: UInt32(imaging_scope_planes), levels: .init(stops: 0, start: 0, bins: Float(size.y), toe: 0), to_plane: .init(),
            seed: 0, pixels: pixels)
    }

    public static func vectorscope(of pixels: Imaging_measured, size: SIMD2<Int>, toYPbPr transform: metal_packed_float4x4, magnification: Float) -> Self {
        plane(of: pixels, size: size, placing: transform, by: simd_float4x4(.zero, SIMD4(magnification, 0, 0, 0), SIMD4(0, magnification, 0, 0), SIMD4(0.5, 0.5, 0, 1)))
    }

    public static func chromaticity(of pixels: Imaging_measured, size: SIMD2<Int>, toXYZ transform: metal_packed_float4x4) -> Self {
        plane(of: pixels, size: size, placing: transform, by: simd_float4x4(SIMD4(1, 0, 0, 1), SIMD4(0, 1, 0, 1), SIMD4(0, 0, 0, 1), .zero))
    }

    private static func plane(of pixels: Imaging_measured, size: SIMD2<Int>, placing color: metal_packed_float4x4, by place: simd_float4x4) -> Self {
        let columns = (place * simd_float4x4(color.rows.0, color.rows.1, color.rows.2, color.rows.3)).columns
        return Self(
            kind: .plane, columns: UInt32(size.x), rows: UInt32(size.y), planes: 1, levels: .init(), to_plane: .init(rows: (columns.0, columns.1, columns.2, columns.3)), seed: 0, pixels: pixels)
    }
}

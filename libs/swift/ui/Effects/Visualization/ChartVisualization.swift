public import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct SeriesSamples: Sendable {
    public let buffer: any MTLBuffer
    public let offset: Int
    public let count: Int

    public init(buffer: any MTLBuffer, count: Int, offset: Int = 0) throws(RenderingError) {
        let stride = MemoryLayout<Float>.stride
        try RenderingError.require(
            count >= 0 && count <= Int(UInt32.max) && offset >= 0 && offset.isMultiple(of: stride) && offset <= buffer.length && count <= (buffer.length - offset) / stride, .parameters)
        self.buffer = buffer
        self.offset = offset
        self.count = count
    }

    public init(_ values: [Float], on device: any MTLDevice) throws(RenderingError) { try self.init(values.span, on: device) }

    public init(_ values: Span<Float>, on device: any MTLDevice) throws(RenderingError) { try self.init(buffer: device.buffer(copying: values, label: "SeriesInput"), count: values.count) }

    public func slice(_ range: Range<Int>) throws(RenderingError) -> Self {
        try RenderingError.require(range.lowerBound >= 0 && range.upperBound <= count, .parameters)
        return try Self(buffer: buffer, count: range.count, offset: offset + range.lowerBound * MemoryLayout<Float>.stride)
    }

    fileprivate func plot(
        _ range: Range<Int>?, into target: any MTLTexture, load: MTLLoadAction, bucketWidth: Double? = nil, peak: Float = 0, _ draw: (any MTLBuffer, UInt32) throws(RenderingError) -> Pass
    ) throws(RenderingError) -> [Pass] {
        try target.validateWrite(usage: .renderTarget)
        try RenderingError.require(target.device === buffer.device, .sameDevice)
        let requested = range ?? 0..<count
        try RenderingError.require(requested.lowerBound >= 0 && requested.upperBound <= count, .parameters)
        return switch requested.isEmpty {
        case true: load == .load ? [] : [Pass.render(descriptor: .color(target, load: load), label: "Empty series", [])]
        case false:
            try { () throws(RenderingError) in
                let bucketSize: UInt32 =
                    bucketWidth.map { width in
                        let limit = max(1, Int(Double(target.width) / width))
                        let minimum = (requested.count - 1) / limit + 1
                        return UInt32(clamping: 1 << (Int.bitWidth - (minimum - 1).leadingZeroBitCount))
                    } ?? 0
                let block = Int(bucketSize)
                let columns = block == 0 ? min(target.width, requested.count) : (requested.upperBound - 1) / block - requested.lowerBound / block + 1
                let plan = SeriesReductionRecord(samples: SIMD2(UInt32(requested.lowerBound), UInt32(requested.upperBound)), columns: UInt32(columns), bucket_size: bucketSize, peak: peak)
                let pipeline = try EffectLibrary.computePipeline("chart_reduce", device: buffer.device)
                let grid = Pass.Grid.threadgroups(RasterVisualization.grid(columns), threadsPerThreadgroup: RasterVisualization.grid(pipeline.threadExecutionWidth))
                let output = try buffer.device.buffer(of: SeriesColumnRecord.self, count: columns, label: "SeriesColumns")
                let pass = Pass(pipeline: pipeline, bindings: Pass.bindings(buffers: [.buffer(buffer, offset: offset), .buffer(output), .value(plan)]), grid: grid)
                return [pass, try draw(output, plan.columns)]
            }()
        }
    }
}

public struct PlotRegion: Sendable {
    public let minimum: SIMD2<Float>
    public let extent: SIMD2<Float>

    public init(minimum: SIMD2<Float>, extent: SIMD2<Float>) {
        precondition(minimum.x.isFinite && minimum.y.isFinite && extent.x.isFinite && extent.y.isFinite && extent.x > 0 && extent.y > 0)
        self.minimum = minimum
        self.extent = extent
    }

    fileprivate var packed: SIMD4<Float> { SIMD4(minimum.x, minimum.y, extent.x, extent.y) }
}

public enum ChartVisualization: Sendable {
    public struct DensityGrid: Sendable {
        public enum Shape: Sendable {
            case rectangular
            case hexagonal
        }

        public let origin: SIMD2<Float>
        public let dimensions: SIMD2<UInt32>
        public let cellSize: Float
        public let shape: Shape

        public init(origin: SIMD2<Float>, dimensions: SIMD2<UInt32>, cellSize: Float, shape: Shape = .rectangular) {
            precondition(origin.x.isFinite && origin.y.isFinite && cellSize.isFinite && cellSize > 0 && dimensions.x > 0 && dimensions.y > 0)
            self.origin = origin
            self.dimensions = dimensions
            self.cellSize = cellSize
            self.shape = shape
        }

        fileprivate var packed: SIMD4<Float> { SIMD4(origin.x, origin.y, cellSize, shape == .hexagonal ? 1 : 0) }

        fileprivate func accumulate(_ points: any MTLBuffer, count: Int, packedMarks: Bool = false) throws(RenderingError) -> (passes: [Pass], bins: any MTLBuffer) {
            let device = points.device
            let cells = UInt64(dimensions.x) * UInt64(dimensions.y)
            let stride = packedMarks ? MemoryLayout<ScatterMarkRecord>.stride : MemoryLayout<SIMD2<Float>>.stride
            try RenderingError.require(cells <= UInt32.max, .capacity(Int(clamping: cells), limit: Int(UInt32.max)))
            try RenderingError.require(count >= 0 && count <= Int(UInt32.max) && count <= points.length / stride, .parameters)
            let buffer = try device.buffer(of: UInt32.self, count: Int(cells), label: "DensityBins")
            let clear = Pass.fill(buffer, range: 0..<buffer.length, value: 0)
            let kernel = packedMarks ? "density_accumulate_marks" : "density_accumulate"
            let deposit = EffectLibrary.pass(kernel, buffers: [.buffer(points), .buffer(buffer), .value(packed), .value(dimensions)], grid: .threads(RasterVisualization.grid(count)))
            return (count == 0 ? [clear] : [clear, deposit], buffer)
        }
    }

    public enum WaveformStyle: Sendable {
        case bars(width: Float, gap: Float)
        case envelope
    }

    public enum DensityScale: UInt32, Sendable {
        case linear
        case logarithmic
    }

    public struct ScatterMark: Sendable {
        public let location: SIMD2<Float>
        public let radius: Float
        public let category: UInt32
        public let shape: ScatterShape
        public let opacity: Float
        public let corner: Float

        public init(at location: SIMD2<Float>, radius: Float, category: UInt32, shape: ScatterShape = .disk, opacity: Float = 1, corner: Float = 0.12) {
            self.location = location
            self.radius = radius
            self.category = category
            self.shape = shape
            self.opacity = opacity
            self.corner = RasterVisualization.unit(corner)
        }

        fileprivate var packed: ScatterMarkRecord {
            ScatterMarkRecord(location: location, radius: radius, shape: shape, category: category, opacity: RasterVisualization.unit(opacity), corner: corner, reserved: 0)
        }
    }

    public struct TreemapNode: Sendable {
        public let normalizedRegion: PlotRegion
        public let color: SIMD4<Float>
        public let children: [Self]

        public init(normalizedRegion: PlotRegion, color: SIMD4<Float>, children: [Self] = []) {
            self.normalizedRegion = normalizedRegion
            self.color = color
            self.children = children
        }

        fileprivate func vertices(curvature: SIMD4<Float>, height: Float, attenuation: Float, inset: Float, extent: SIMD2<Float>) -> [SIMD4<Float>] {
            let region = normalizedRegion
            let square = region.extent * region.extent
            let factors = -8 * height / square
            let midpoint = region.minimum + region.extent * 0.5
            let next = curvature + SIMD4(factors.x, factors.y, -factors.x * midpoint.x, -factors.y * midpoint.y)
            let gap = simd_min(SIMD2<Float>(repeating: inset) / extent, region.extent * 0.49)
            let origin = (region.minimum + gap) * extent
            let size = (region.extent - gap * 2) * extent
            let entries = [SIMD4(origin.x, origin.y, size.x, size.y), next, color]
            return entries + children.flatMap { child in child.vertices(curvature: next, height: height * attenuation, attenuation: attenuation, inset: inset, extent: extent) }
        }
    }

    // --- [SERIES]

    public static func line(
        _ samples: SeriesSamples, into target: any MTLTexture, values: ClosedRange<Float>, color: SIMD4<Float>, width: Float, fill: VisualizationRamp, range: Range<Int>? = nil, baseline: Float = 0,
        fillOpacity: Float = 1, load: MTLLoadAction = .load
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(width.isFinite && width > 0 && baseline.isFinite, .parameters)
        let extent = RasterVisualization.extent(target)
        let bounds = try RasterVisualization.scale(values)
        let uniforms = SeriesStyleRecord(viewport: SIMD4(extent.x, extent.y, bounds.x, bounds.y), style: SIMD4(width * 0.5, baseline, RasterVisualization.unit(fillOpacity), 0), line: color)
        return try samples.plot(range, into: target, load: load) { columns, count throws(RenderingError) in
            Pass(
                vertex: "viewport_fullscreen_vertex", fragment: "series_line", into: target, vertexCount: 3, primitive: .triangle, blend: .premultipliedAlpha, load: load,
                library: .bundle(EffectLibrary.bundle),
                fragmentBindings: Pass.bindings(buffers: [
                    .buffer(columns), .value(uniforms), .buffer(try target.device.buffer(copying: fill.stops.span, label: "SeriesRamp")), .value(SIMD2(count, fill.count))
                ]))
        }
    }

    public static func waveform(
        _ samples: SeriesSamples, into target: any MTLTexture, peak: Float, form: WaveformStyle, playhead: Float, played: SIMD4<Float>, remaining: SIMD4<Float>, range: Range<Int>? = nil,
        rmsContrast: Float = 0.35, load: MTLLoadAction = .load
    ) throws(RenderingError) -> [Pass] {
        let (width, gap, envelope): (Float, Float, Float) =
            switch form {
            case .bars(let width, let gap): (width, gap, 0)
            case .envelope: (1, 0, 1)
            }
        try RenderingError.require(peak.isFinite && peak > 0 && width.isFinite && width > 0 && gap.isFinite, .parameters)
        let bar = max(1, Double(width) + Double(max(0, gap)))
        let extent = RasterVisualization.extent(target)
        let uniforms = WaveformStyleRecord(
            viewport: SIMD4(extent.x, extent.y, peak, envelope), settings: SIMD4(RasterVisualization.unit(playhead), max(0, gap), width, RasterVisualization.unit(rmsContrast)), played: played,
            remaining: remaining)
        return try samples.plot(range, into: target, load: load, bucketWidth: bar, peak: peak) { columns, count in
            Pass(
                vertex: "viewport_fullscreen_vertex", fragment: "waveform_strip", into: target, vertexCount: 3, primitive: .triangle, blend: .premultipliedAlpha, load: load,
                library: .bundle(EffectLibrary.bundle), fragmentBindings: Pass.bindings(buffers: [.buffer(columns), .value(uniforms), .value(count)]))
        }
    }

    // --- [DISTRIBUTIONS]

    public static func density(
        _ points: any MTLBuffer, count: Int, into target: any MTLTexture, grid: DensityGrid, viewport: PlotRegion, ramp: VisualizationRamp, referenceCount: Float, scale: DensityScale = .logarithmic,
        cellGap: Float = 0, sizeByCount: Float = 0, cornerRoundness: Float? = nil
    ) throws(RenderingError) -> [Pass] {
        try target.validateWrite()
        try RenderingError.require(points.device === target.device, .sameDevice)
        try RenderingError.require(referenceCount.isFinite && referenceCount > 0, .parameters)
        let reduced = try grid.accumulate(points, count: count)
        let gap = max(0, cellGap)
        let sizing = RasterVisualization.unit(sizeByCount)
        let corner = cornerRoundness.map(RasterVisualization.unit) ?? (gap > 0 || sizing > 0 ? 0.14 : 0)
        let uniforms = DensityStyleRecord(grid: grid.packed, view: viewport.packed, style: SIMD4(referenceCount, gap, sizing, corner))
        let render = EffectLibrary.pass(
            "density_resolve", textures: [target],
            buffers: [
                .buffer(reduced.bins), .value(uniforms), .value(SIMD4(grid.dimensions.x, grid.dimensions.y, ramp.count, scale.rawValue)),
                .buffer(try target.device.buffer(copying: ramp.stops.span, label: "DensityRamp"))
            ])
        return reduced.passes + [render]
    }

    public static func scatter(
        _ marks: [ScatterMark], into target: any MTLTexture, grid: DensityGrid, viewport: PlotRegion, palette: VisualizationRamp, outline: SIMD4<Float> = .zero, outlineWidth: Float = 0,
        crowding: Float = 0.5, load: MTLLoadAction = .load
    ) throws(RenderingError) -> [Pass] {
        try target.validateWrite(usage: .renderTarget)
        try RenderingError.require(
            marks.allSatisfy { mark in mark.radius.isFinite && mark.radius >= 0 && mark.category < palette.count && mark.location.x.isFinite && mark.location.y.isFinite }, .parameters)
        return switch marks.isEmpty {
        case true: load == .load ? [] : [Pass.render(descriptor: .color(target, load: load), label: "Empty scatter", [])]
        case false:
            try { () throws(RenderingError) in
                let packed = marks.sorted { lhs, rhs in lhs.radius > rhs.radius }.map(\.packed)
                let buffer = try target.device.buffer(copying: packed.span, label: "ScatterMarks")
                let reduced = try grid.accumulate(buffer, count: packed.count, packedMarks: true)
                let extent = RasterVisualization.extent(target)
                let uniforms = ScatterStyleRecord(style: SIMD4(extent.x, extent.y, max(0, outlineWidth), max(0, crowding)), view: viewport.packed, grid: grid.packed, outline: outline)
                let render = Pass(
                    vertex: "scatter_vertex", fragment: "scatter_marks", into: target, vertexCount: 4, primitive: .triangleStrip, instances: packed.count, blend: .premultipliedAlpha, load: load,
                    library: .bundle(EffectLibrary.bundle),
                    vertexBindings: Pass.bindings(buffers: [
                        .buffer(buffer), .value(uniforms), .buffer(try target.device.buffer(copying: palette.stops.span, label: "ScatterPalette")), .buffer(reduced.bins), .value(grid.dimensions)
                    ]))
                return reduced.passes + [render]
            }()
        }
    }

    // --- [HIERARCHIES]

    public static func treemap(
        _ roots: [TreemapNode], into target: any MTLTexture, height: Float, attenuation: Float, light: SIMD3<Float>, ambient: Float = 0.3, inset: Float = 0, load: MTLLoadAction = .load,
        rasterization: Pass.Rasterization = .init()
    ) throws(RenderingError) -> Pass {
        try target.validateWrite(usage: .renderTarget)
        try RenderingError.require(height.isFinite && height >= 0 && simd_length_squared(light).isFinite && simd_length_squared(light) > 0, .parameters)
        let extent = RasterVisualization.extent(target)
        let vertices = roots.flatMap { node in node.vertices(curvature: .zero, height: height, attenuation: RasterVisualization.unit(attenuation), inset: max(0, inset), extent: extent) }
        return switch vertices.isEmpty {
        case true: Pass.render(descriptor: .color(target, load: load), label: "Empty treemap", [], rasterization: rasterization)
        case false:
            Pass(
                vertex: "treemap_vertex", fragment: "treemap_cushion", into: target, vertexCount: 4, primitive: .triangleStrip, instances: vertices.count / 3, blend: .premultipliedAlpha, load: load,
                library: .bundle(EffectLibrary.bundle), vertexBindings: Pass.bindings(buffers: [.buffer(try target.device.buffer(copying: vertices.span, label: "TreemapNodes")), .value(extent)]),
                fragmentBindings: [.buffer(0): .value(SIMD4(simd_precise_normalize(light), RasterVisualization.unit(ambient)))], rasterization: rasterization)
        }
    }
}

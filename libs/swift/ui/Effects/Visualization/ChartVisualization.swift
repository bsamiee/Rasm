public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct SeriesSamples: Sendable {
    public let buffer: any MTLBuffer
    public let offset: Int
    public let count: Int

    public init(buffer: any MTLBuffer, count: Int, offset: Int = 0) throws(DomainError<MetalPipelineReason>) {
        let stride = MemoryLayout<Float>.stride
        try VisualizationStorage.require(
            count > 0 && count <= Int(UInt32.max) - 32 && offset >= 0 && offset.isMultiple(of: stride) && offset <= buffer.length && count <= (buffer.length - offset) / stride,
            "A series needs a nonempty, aligned array of Float samples")
        self.buffer = buffer
        self.offset = offset
        self.count = count
    }

    public init(_ values: [Float], on device: any MTLDevice) throws(DomainError<MetalPipelineReason>) {
        try self.init(buffer: VisualizationStorage.shared(values, on: device, label: "SeriesInput"), count: values.count)
    }

    fileprivate func reduce(_ range: Range<Int>, columns: Int, block: Int = 0) throws(DomainError<MetalPipelineReason>) -> (pass: Pass, output: any MTLBuffer) {
        try VisualizationStorage.require(
            !range.isEmpty && range.lowerBound >= 0 && range.upperBound <= count && columns > 0 && columns <= Int(UInt32.max) / 2,
            "The reduction needs valid sample indices and a positive column count")
        let output = try VisualizationStorage.buffer(on: buffer.device, length: 2 * columns * MemoryLayout<SIMD4<Float>>.stride, label: "SeriesColumns")
        return (
            Pass(
                "chart_reduce",
                ["values": .buffer(buffer, offset: offset), "columns": .buffer(output), "size": .value(SIMD4(UInt32(range.count), UInt32(columns), UInt32(range.lowerBound), UInt32(block)))],
                grid: .threadgroups(VisualizationStorage.grid(columns), threadsPerThreadgroup: VisualizationStorage.grid(32))), output
        )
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

        fileprivate func accumulate(_ points: any MTLBuffer, count: Int) throws(DomainError<MetalPipelineReason>) -> (passes: [Pass], bins: any MTLBuffer) {
            let device = points.device
            let cells = UInt64(dimensions.x) * UInt64(dimensions.y)
            let stride = MemoryLayout<UInt32>.stride
            try VisualizationStorage.require(cells <= min(UInt64(device.maxBufferLength / stride), UInt64(UInt32.max)), "The bin grid exceeds the GPU address range")
            try VisualizationStorage.require(count >= 0 && count <= Int(UInt32.max) && count <= points.length / MemoryLayout<SIMD2<Float>>.stride, "Density input does not hold the stated point count")
            let buffer = try VisualizationStorage.buffer(on: device, length: Int(cells) * stride, label: "DensityBins")
            let clear = Pass("density_clear", ["bins": .buffer(buffer)], grid: .threads(VisualizationStorage.grid(Int(cells))))
            let deposit = Pass(
                "density_accumulate", ["points": .buffer(points), "bins": .buffer(buffer), "grid": .value(packed), "extent": .value(dimensions)], grid: .threads(VisualizationStorage.grid(count)))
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
        public enum Shape: UInt32, Sendable {
            case disk
            case square
            case triangle
            case diamond
        }

        public let location: SIMD2<Float>
        public let radius: Float
        public let category: UInt32
        public let shape: Shape
        public let opacity: Float

        public init(at location: SIMD2<Float>, radius: Float, category: UInt32, shape: Shape = .disk, opacity: Float = 1) {
            self.location = location
            self.radius = radius
            self.category = category
            self.shape = shape
            self.opacity = opacity
        }

        fileprivate var packed: [SIMD4<Float>] {
            [SIMD4(location.x, location.y, max(0, radius), Float(bitPattern: shape.rawValue)), SIMD4(Float(bitPattern: category), VisualizationStorage.unit(opacity), 0, 0)]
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
    ) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        try VisualizationStorage.check(target, reading: [], usage: .renderTarget)
        try VisualizationStorage.require(target.device === samples.buffer.device && width.isFinite && width > 0 && baseline.isFinite, "Line width, baseline or series device is invalid")
        let extent = VisualizationStorage.extent(target)
        let bounds = try VisualizationStorage.scale(values)
        let requested = range ?? 0..<samples.count
        try VisualizationStorage.require(!requested.isEmpty && requested.lowerBound >= 0 && requested.upperBound <= samples.count, "The line range exceeds the samples")
        let count = min(target.width, requested.count)
        let reduced = try samples.reduce(requested, columns: count)
        let uniforms = [SIMD4(extent.x, extent.y, bounds.x, bounds.y), SIMD4(width * 0.5, baseline, VisualizationStorage.unit(fillOpacity), 0), color]
        let draw = Pass(
            vertex: "chart_fullscreen", fragment: "series_line", into: target, vertexCount: 4, primitive: .triangleStrip, blend: .premultipliedAlpha, load: load,
            [
                "columns": .buffer(reduced.output), "config": .buffer(try VisualizationStorage.shared(uniforms, on: target.device, label: "SeriesStyle")),
                "ramp": .buffer(try VisualizationStorage.shared(fill.stops, on: target.device, label: "SeriesRamp")), "counts": .value(SIMD2(UInt32(count), fill.count))
            ])
        return [reduced.pass, draw]
    }

    public static func waveform(
        _ samples: SeriesSamples, into target: any MTLTexture, peak: Float, form: WaveformStyle, playhead: Float, played: SIMD4<Float>, remaining: SIMD4<Float>, range: Range<Int>? = nil,
        rmsContrast: Float = 0.35, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        try VisualizationStorage.check(target, reading: [], usage: .renderTarget)
        let (width, gap, envelope): (Float, Float, Float) =
            switch form {
            case .bars(let width, let gap): (width, max(0, gap), 0)
            case .envelope: (1, 0, 1)
            }
        try VisualizationStorage.require(target.device === samples.buffer.device && peak.isFinite && peak > 0 && width.isFinite && width > 0, "Waveform scale, width or sample device is invalid")
        let requested = range ?? 0..<samples.count
        try VisualizationStorage.require(!requested.isEmpty && requested.lowerBound >= 0 && requested.upperBound <= samples.count, "The waveform sample range exceeds the available audio")
        let bar = min(max(1, width + max(0, gap)), Float(target.width))
        let targetCount = max(1, Int(Float(target.width) / bar))
        let bucketMinimum = max(1, (max(0, requested.count) + targetCount - 1) / targetCount)
        let stride = 1 << (Int.bitWidth - (bucketMinimum - 1).leadingZeroBitCount)
        let aligned = (max(0, requested.lowerBound) / stride) * stride
        let extent = VisualizationStorage.extent(target)
        let uniforms = [SIMD4(extent.x, extent.y, peak, envelope), SIMD4(VisualizationStorage.unit(playhead), gap, width, VisualizationStorage.unit(rmsContrast)), played, remaining]
        try VisualizationStorage.require(stride <= Int(UInt32.max), "The waveform reduction level exceeds the GPU index range")
        let count = (requested.upperBound - aligned - 1) / stride + 1
        let reduced = try samples.reduce(aligned..<requested.upperBound, columns: count, block: stride)
        let draw = Pass(
            vertex: "chart_fullscreen", fragment: "waveform_strip", into: target, vertexCount: 4, primitive: .triangleStrip, blend: .premultipliedAlpha, load: load,
            ["columns": .buffer(reduced.output), "config": .buffer(try VisualizationStorage.shared(uniforms, on: target.device, label: "WaveformStyle")), "count": .value(UInt32(count))])
        return [reduced.pass, draw]
    }

    // --- [DISTRIBUTIONS]

    public static func density(
        _ points: any MTLBuffer, count: Int, into target: any MTLTexture, grid: DensityGrid, viewport: PlotRegion, ramp: VisualizationRamp, referenceCount: Float, scale: DensityScale = .logarithmic,
        cellGap: Float = 0, sizeByCount: Float = 0
    ) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        try VisualizationStorage.check(target, reading: [])
        try VisualizationStorage.require(points.device === target.device && referenceCount.isFinite && referenceCount > 0, "Invalid point device or density reference")
        let reduced = try grid.accumulate(points, count: count)
        let uniforms = [grid.packed, viewport.packed, SIMD4(referenceCount, max(0, cellGap), VisualizationStorage.unit(sizeByCount), 0)]
        let render = Pass(
            "density_resolve",
            [
                "output": .texture(target), "bins": .buffer(reduced.bins), "config": .buffer(try VisualizationStorage.shared(uniforms, on: target.device, label: "DensityStyle")),
                "counts": .value(SIMD4(grid.dimensions.x, grid.dimensions.y, ramp.count, scale.rawValue)),
                "ramp": .buffer(try VisualizationStorage.shared(ramp.stops, on: target.device, label: "DensityRamp"))
            ], grid: .threads(VisualizationStorage.grid(target)))
        return reduced.passes + [render]
    }

    public static func scatter(
        _ marks: [ScatterMark], into target: any MTLTexture, grid: DensityGrid, viewport: PlotRegion, palette: VisualizationRamp, outline: SIMD4<Float> = .zero, outlineWidth: Float = 0,
        crowding: Float = 0.5, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        try VisualizationStorage.check(target, reading: [], usage: .renderTarget)
        try VisualizationStorage.require(
            marks.allSatisfy { mark in mark.radius.isFinite && mark.radius >= 0 && mark.category < palette.count && mark.location.x.isFinite && mark.location.y.isFinite },
            "Scatter points must have finite coordinates and a category in the palette")
        let ordered = marks.enumerated().sorted { first, second in first.element.radius == second.element.radius ? first.offset < second.offset : first.element.radius > second.element.radius }.map(
            \.element)
        let positions = try VisualizationStorage.shared(ordered.map(\.location), on: target.device, label: "ScatterPositions")
        let reduced = try grid.accumulate(positions, count: ordered.count)
        let extent = VisualizationStorage.extent(target)
        let uniforms = [SIMD4(extent.x, extent.y, max(0, outlineWidth), max(0, crowding)), viewport.packed, grid.packed, outline]
        let render = Pass(
            vertex: "scatter_vertex", fragment: "scatter_marks", into: target, vertexCount: 4, primitive: .triangleStrip, instances: ordered.count, blend: .premultipliedAlpha, load: load,
            [
                "points": .buffer(try VisualizationStorage.shared(ordered.flatMap(\.packed), on: target.device, label: "ScatterMarks")),
                "config": .buffer(try VisualizationStorage.shared(uniforms, on: target.device, label: "ScatterStyle")),
                "palette": .buffer(try VisualizationStorage.shared(palette.stops, on: target.device, label: "ScatterPalette")), "bins": .buffer(reduced.bins), "extent": .value(grid.dimensions)
            ])
        return reduced.passes + [render]
    }

    // --- [HIERARCHIES]

    public static func treemap(
        _ roots: [TreemapNode], into target: any MTLTexture, height: Float, attenuation: Float, light: SIMD3<Float>, ambient: Float = 0.3, inset: Float = 0, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) -> Pass {
        try VisualizationStorage.check(target, reading: [], usage: .renderTarget)
        try VisualizationStorage.require(height.isFinite && height >= 0 && simd_length_squared(light).isFinite && simd_length_squared(light) > 0, "Invalid treemap relief or light")
        let extent = VisualizationStorage.extent(target)
        let vertices = roots.flatMap { node in node.vertices(curvature: .zero, height: height, attenuation: VisualizationStorage.unit(attenuation), inset: max(0, inset), extent: extent) }
        return Pass(
            vertex: "treemap_vertex", fragment: "treemap_cushion", into: target, vertexCount: 4, primitive: .triangleStrip, instances: vertices.count / 3, blend: .premultipliedAlpha, load: load,
            [
                "rectangles": .buffer(try VisualizationStorage.shared(vertices, on: target.device, label: "TreemapNodes")), "extent": .value(extent),
                "lighting": .value(SIMD4(simd_precise_normalize(light), VisualizationStorage.unit(ambient)))
            ])
    }
}

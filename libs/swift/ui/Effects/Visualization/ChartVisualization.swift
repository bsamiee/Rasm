public import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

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
        _ range: Range<Int>?, into target: any MTLTexture, load: MTLLoadAction, bucketWidth: Double? = nil, peak: Float = 0, _ draw: (Pass.Argument, UInt32) throws(RenderingError) -> Pass
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(target.device === buffer.device, .sameDevice)
        let requested = range ?? 0..<count
        try RenderingError.require(requested.lowerBound >= 0 && requested.upperBound <= count, .parameters)
        return switch requested.isEmpty {
        case true: load == .load ? [] : [Pass.render(into: target, load: load, label: "Empty series")]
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
                let plan = shader_series_reduction(samples: SIMD2(UInt32(requested.lowerBound), UInt32(requested.upperBound)), columns: UInt32(columns), bucket_size: bucketSize, peak: peak)
                let output = Pass.Argument.transient(Pass.Transient(bytes: columns * MemoryLayout<shader_series_column>.stride, label: "SeriesColumns"))
                let pass = EffectLibrary.pass("chart_reduce", buffers: [.buffer(buffer, offset: offset), output, .value(plan)], grid: .cooperative(RasterVisualization.grid(columns), simdgroups: 1))
                return [pass, try draw(output, plan.columns)]
            }()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ChartVisualization: Sendable {
    public enum WaveformStyle: Equatable, Sendable {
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
        public let shape: shader_scatter_shape
        public let opacity: Float
        public let corner: Float

        public init(at location: SIMD2<Float>, radius: Float, category: UInt32, shape: shader_scatter_shape = .disk, opacity: Float = 1, corner: Float = 0.12) {
            self.location = location
            self.radius = radius
            self.category = category
            self.shape = shape
            self.opacity = opacity
            self.corner = RasterVisualization.unit(corner)
        }

        fileprivate var packed: shader_scatter_mark {
            shader_scatter_mark(location: location, radius: radius, shape: shape, category: category, opacity: RasterVisualization.unit(opacity), corner: corner, reserved: 0)
        }
    }

    @MemberwiseInit(.public) public struct TreemapNode: Sendable {
        public let normalizedRegion: PlotRegion
        public let color: SIMD4<Float>
        public var children: [Self] = []

        fileprivate static func vertices(of roots: [Self], height: Float, attenuation: Float, inset: Float, extent: SIMD2<Float>) -> [shader_treemap_node] {
            let visible = { (nodes: [Self], curvature: SIMD4<Float>, height: Float) in
                nodes.reversed().filter { node in !node.normalizedRegion.isEmpty }.map { node in (node: node, curvature: curvature, height: height) }
            }
            return Array(
                sequence(state: visible(roots, .zero, height)) { pending in
                    pending.popLast().map { node, curvature, height in
                        let (vertex, next) = node.vertex(curvature: curvature, height: height, inset: inset, extent: extent)
                        pending.append(contentsOf: visible(node.children, next, height * attenuation))
                        return vertex
                    }
                })
        }

        private func vertex(curvature: SIMD4<Float>, height: Float, inset: Float, extent: SIMD2<Float>) -> (vertex: shader_treemap_node, curvature: SIMD4<Float>) {
            let region = normalizedRegion
            let factors = -8 * height / (region.extent * region.extent)
            let midpoint = region.minimum + region.extent * 0.5
            let next = curvature + SIMD4(factors.x, factors.y, -factors.x * midpoint.x, -factors.y * midpoint.y)
            let gap = simd_min(SIMD2<Float>(repeating: inset) / extent, region.extent * 0.49)
            let origin = (region.minimum + gap) * extent
            let size = (region.extent - gap * 2) * extent
            return (shader_treemap_node(color: color, origin: origin, size: size, curvature: next.lowHalf, slope: next.highHalf), next)
        }
    }

    public static func line(
        _ samples: SeriesSamples, into target: any MTLTexture, values: ClosedRange<Float>, color: SIMD4<Float>, width: Float, fill: VisualizationRamp, range: Range<Int>? = nil, baseline: Float = 0,
        fillOpacity: Float = 1, load: MTLLoadAction = .load
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(width.isFinite && width > 0 && baseline.isFinite, .parameters)
        let extent = RasterVisualization.extent(target)
        let bounds = try values.axis()
        var style = shader_series_style()
        (style.line, style.viewport, style.lowest, style.span) = (color, extent, bounds.x, bounds.y)
        (style.width, style.baseline, style.fill_opacity, style.colors) = (width, baseline, RasterVisualization.unit(fillOpacity), fill.count)
        let stated = style
        return try samples.plot(range, into: target, load: load) { columns, count throws(RenderingError) in
            let most = Float(shader_most_stroke_columns) / 2 - 1
            try RenderingError.require((width / 2 + 1) * Float(count) / extent.x + 1 <= most, .parameters)
            var uniforms = stated
            uniforms.columns = count
            let record = Pass.Argument.value(uniforms)
            return Pass.render(into: target, load: load) {
                .draw(
                    .functions(vertex: "viewport_fullscreen_vertex", fragment: "series_line", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                    .primitives(.triangle, vertexCount: 3), fragmentBindings: Pass.bindings(buffers: [columns, record, .array(fill.stops, accesses: [])]))
            }
        }
    }

    public static func waveform(
        _ samples: SeriesSamples, into target: any MTLTexture, peak: Float, form: WaveformStyle, playhead: Float, played: SIMD4<Float>, remaining: SIMD4<Float>, range: Range<Int>? = nil,
        rmsContrast: Float = 0.35, load: MTLLoadAction = .load
    ) throws(RenderingError) -> [Pass] {
        let (width, gap): (Float, Float) =
            switch form {
            case .bars(let width, let gap): (width, gap)
            case .envelope: (1, 0)
            }
        let isEnvelope = form == .envelope
        try RenderingError.require(peak.isFinite && peak > 0 && width.isFinite && width > 0 && gap.isFinite, .parameters)
        let bar = max(1, Double(width) + Double(max(0, gap)))
        let extent = RasterVisualization.extent(target)
        var style = shader_waveform_style()
        (style.played, style.remaining, style.viewport, style.peak) = (played, remaining, extent, peak)
        (style.playhead, style.width, style.gap) = (RasterVisualization.unit(playhead), isEnvelope ? 0 : width, max(0, gap))
        style.rms_contrast = RasterVisualization.unit(rmsContrast)
        let stated = style
        return try samples.plot(range, into: target, load: load, bucketWidth: bar, peak: peak) { columns, count in
            var uniforms = stated
            uniforms.columns = count
            let record = Pass.Argument.value(uniforms)
            return Pass.render(into: target, load: load) {
                .draw(
                    .functions(vertex: "viewport_fullscreen_vertex", fragment: "waveform_strip", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                    .primitives(.triangle, vertexCount: 3), fragmentBindings: Pass.bindings(buffers: [columns, record]))
            }
        }
    }

    public static func density(
        _ points: any MTLBuffer, count: Int, into target: any MTLTexture, grid: DensityGrid, viewport: PlotRegion, ramp: VisualizationRamp, referenceCount: Float, scale: DensityScale = .logarithmic,
        cellGap: Float = 0, sizeByCount: Float = 0, cornerRoundness: Float? = nil
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(points.device === target.device, .sameDevice)
        try RenderingError.require(referenceCount.isFinite && referenceCount > 0, .parameters)
        let reduced = try grid.accumulate(points, count: count)
        let gap = max(0, cellGap)
        let sizing = RasterVisualization.unit(sizeByCount)
        let corner = cornerRoundness.map(RasterVisualization.unit) ?? (gap > 0 || sizing > 0 ? 0.14 : 0)
        let uniforms = shader_density_style(
            grid: grid.uniforms, region: viewport.uniforms, reference: referenceCount, gap: gap, sizing: sizing, roundness: corner, logarithmic: scale == .logarithmic ? 1 : 0, colors: ramp.count)
        let render = EffectLibrary.pass("density_resolve", textures: [target], buffers: [reduced.bins, .value(uniforms), .array(ramp.stops, accesses: [])])
        return reduced.passes + [render]
    }

    public static func scatter(
        _ marks: [ScatterMark], into target: any MTLTexture, grid: DensityGrid, viewport: PlotRegion, palette: VisualizationRamp, outline: SIMD4<Float> = .zero, outlineWidth: Float = 0,
        crowding: Float = 0.5, load: MTLLoadAction = .load
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(
            marks.allSatisfy { mark in mark.radius.isFinite && mark.radius >= 0 && mark.category < palette.count && mark.location.x.isFinite && mark.location.y.isFinite }, .parameters)
        return switch marks.isEmpty {
        case true: load == .load ? [] : [Pass.render(into: target, load: load, label: "Empty scatter")]
        case false:
            try { () throws(RenderingError) in
                let packed = marks.sorted { lhs, rhs in lhs.radius > rhs.radius }.map(\.packed)
                let buffer = try target.device.buffer(copying: packed.span, label: "ScatterMarks")
                let reduced = try grid.accumulate(buffer, count: packed.count, packedMarks: true)
                let extent = RasterVisualization.extent(target)
                let areas = packed.map { mark in Double(min(4 * mark.radius * mark.radius, extent.x * extent.y)) }
                let covered: Double = areas.reduce(0) { total, area in total + area }
                try RenderingError.require(covered <= 64 * Double(extent.x * extent.y), .parameters)
                let uniforms = shader_scatter_style(outline: outline, grid: grid.uniforms, region: viewport.uniforms, viewport: extent, outline_width: max(0, outlineWidth), crowding: max(0, crowding))
                let render = Pass.render(into: target, load: load) {
                    .draw(
                        .functions(vertex: "scatter_vertex", fragment: "scatter_marks", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                        .primitives(.triangleStrip, vertexCount: 4, instances: packed.count),
                        vertexBindings: Pass.bindings(buffers: [.buffer(buffer), .value(uniforms), .array(palette.stops, accesses: []), reduced.bins]))
                }
                return reduced.passes + [render]
            }()
        }
    }

    public static func treemap(
        _ roots: [TreemapNode], into target: any MTLTexture, height: Float, attenuation: Float, light: SIMD3<Float>, ambient: Float = 0.3, inset: Float = 0, load: MTLLoadAction = .load,
        state: RenderState = .init()
    ) throws(RenderingError) -> Pass {
        try RenderingError.require(height.isFinite && height >= 0 && simd_length_squared(light).isFinite && simd_length_squared(light) > 0, .parameters)
        let extent = RasterVisualization.extent(target)
        let vertices = TreemapNode.vertices(of: roots, height: height, attenuation: RasterVisualization.unit(attenuation), inset: max(0, inset), extent: extent)
        return switch vertices.isEmpty {
        case true: Pass.render(into: target, load: load, label: "Empty treemap")
        case false:
            try { () throws(RenderingError) in
                let style = Pass.Argument.value(shader_treemap_style(light: simd_precise_normalize(light), viewport: extent, ambient: RasterVisualization.unit(ambient)))
                let nodes = Pass.Argument.buffer(try target.device.buffer(copying: vertices.span, label: "TreemapNodes"))
                return Pass.render(into: target, load: load) {
                    .draw(
                        .functions(vertex: "treemap_vertex", fragment: "treemap_cushion", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                        .primitives(.triangleStrip, vertexCount: 4, instances: vertices.count), vertexBindings: [.buffer(0): nodes], sharedBindings: [.buffer(1): style], state: state)
                }
            }()
        }
    }
}

extension PlotRegion { fileprivate var uniforms: shader_plot_region { shader_plot_region(minimum: packed.lowHalf, extent: packed.highHalf) } }

extension ChartVisualization.DensityGrid {
    fileprivate var uniforms: shader_density_grid { shader_density_grid(origin: origin, cells: dimensions, cell_size: cellSize, hexagonal: shape == .hexagonal ? 1 : 0) }

    fileprivate func accumulate(_ points: any MTLBuffer, count: Int, packedMarks: Bool = false) throws(RenderingError) -> (passes: [Pass], bins: Pass.Argument) {
        let cells = UInt64(dimensions.x) * UInt64(dimensions.y)
        let stride = packedMarks ? MemoryLayout<shader_scatter_mark>.stride : MemoryLayout<SIMD2<Float>>.stride
        try RenderingError.require(cells <= UInt32.max, .capacity(Int(clamping: cells), limit: Int(UInt32.max)))
        try RenderingError.require(count >= 0 && count <= Int(UInt32.max) && count <= points.length / stride, .parameters)
        let bins = Pass.Transient(bytes: Int(cells) * MemoryLayout<UInt32>.stride, label: "DensityBins")
        let clear = Pass.fill(bins, value: 0)
        let deposit = EffectLibrary.pass("density_accumulate", buffers: [.buffer(points), .transient(bins), .value(uniforms), .value(UInt32(stride))], grid: .threads(RasterVisualization.grid(count)))
        return (count == 0 ? [clear] : [clear, deposit], .transient(bins))
    }
}

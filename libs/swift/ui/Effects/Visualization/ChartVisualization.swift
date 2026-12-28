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
        switch (requested.count, load) {
        case (0, .load): return []
        case (0, _): return [Pass.render(into: target, load: load, label: "Empty series")]
        default:
            let (bucketSize, columns) =
                bucketWidth.map { width -> (UInt32, Int) in
                    func buckets(of size: UInt32) -> Int { (requested.upperBound - 1) / Int(size) - requested.lowerBound / Int(size) + 1 }
                    let limit = max(1, Int(Double(target.width) / width))
                    let shift = Int.bitWidth - ((requested.count - 1) / limit).leadingZeroBitCount
                    let size = (shift..<UInt32.bitWidth).lazy.map { UInt32(1) << $0 }.first { buckets(of: $0) <= limit } ?? .max
                    return (size, buckets(of: size))
                } ?? (0, min(target.width, requested.count))
            let plan = shader_series_reduction(samples: SIMD2(UInt32(requested.lowerBound), UInt32(requested.upperBound)), columns: UInt32(columns), bucket_size: bucketSize, peak: peak)
            let output = Pass.Argument.transient(Pass.Transient(bytes: columns * MemoryLayout<shader_series_column>.stride, label: "SeriesColumns"))
            let pass = EffectLibrary.pass("chart_reduce", buffers: [.buffer(buffer, offset: offset), output, .value(plan)], grid: .cooperative(RasterVisualization.grid(columns), simdgroups: 1))
            return [pass, try draw(output, plan.columns)]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum ChartVisualization: Sendable {
    public enum WaveformStyle: Equatable, Sendable {
        case bars(width: Float, gap: Float)
        case envelope
    }

    public static func line(
        _ samples: SeriesSamples, into target: any MTLTexture, values: ClosedRange<Float>, color: SIMD4<Float>, width: Float, fill: VisualizationRamp, range: Range<Int>? = nil, baseline: Float = 0,
        fillOpacity: Float = 1, load: MTLLoadAction = .load
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(width.isFinite && width > 0 && baseline.isFinite, .parameters)
        let extent = RasterVisualization.extent(target)
        let bounds = try values.axis()
        return try samples.plot(range, into: target, load: load) { columns, count throws(RenderingError) in
            let most = Float(shader_most_stroke_columns) / 2 - 1
            try RenderingError.require((width / 2 + 1) * Float(count) / extent.x + 1 <= most, .parameters)
            let style = shader_series_style(
                line: color, viewport: extent, lowest: bounds.x, span: bounds.y, width: width, baseline: baseline, fill_opacity: RasterVisualization.unit(fillOpacity), columns: count,
                colors: fill.count)
            return Pass.render(into: target, load: load) {
                .draw(
                    .functions(vertex: "viewport_fullscreen_vertex", fragment: "series_line", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                    .primitives(.triangle, vertexCount: 3), fragmentBindings: Pass.bindings(buffers: [columns, .value(style), .array(fill.stops, accesses: [])]))
            }
        }
    }

    public static func waveform(
        _ samples: SeriesSamples, into target: any MTLTexture, peak: Float, form: WaveformStyle, playhead: Float, played: SIMD4<Float>, remaining: SIMD4<Float>, range: Range<Int>? = nil,
        rmsContrast: Float = 0.35, load: MTLLoadAction = .load
    ) throws(RenderingError) -> [Pass] {
        try RenderingError.require(peak.isFinite && peak > 0, .parameters)
        let (width, gap): (Float, Float) =
            switch form {
            case .bars(let width, let gap) where width.isFinite && width > 0 && gap.isFinite: (width, max(0, gap))
            case .bars: throw RenderingError.unmet(.parameters)
            case .envelope: (0, 0)
            }
        let bar = max(1, Double(width) + Double(gap))
        let extent = RasterVisualization.extent(target)
        return try samples.plot(range, into: target, load: load, bucketWidth: bar, peak: peak) { columns, count in
            let style = shader_waveform_style(
                played: played, remaining: remaining, viewport: extent, peak: peak, playhead: RasterVisualization.unit(playhead), width: width, gap: gap,
                rms_contrast: RasterVisualization.unit(rmsContrast), columns: count)
            return Pass.render(into: target, load: load) {
                .draw(
                    .functions(vertex: "viewport_fullscreen_vertex", fragment: "waveform_strip", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                    .primitives(.triangle, vertexCount: 3), fragmentBindings: Pass.bindings(buffers: [columns, .value(style)]))
            }
        }
    }
}

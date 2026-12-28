internal import ChartsLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension chart_column {
    init(_ buffer: any MTLBuffer, offset: Int = 0, stride: Int = MemoryLayout<Float>.stride, scalar: chart_scalar = .float32) {
        self.init(values: buffer.gpuAddress + UInt64(offset), present: 0, origin: .init(), number: 0, stride: UInt32(stride), first: 0, capacity: 0, scalar: scalar, count: 0)
    }

    init(_ number: Float) { self.init(values: 0, present: 0, origin: .init(), number: number, stride: 0, first: 0, capacity: 0, scalar: .constant, count: 0) }
}

@unsafe struct ScaledPicture {
    let values: any MTLTexture
    let target: any MTLTexture
    var record: chart_scaled
    var covered: (any MTLTexture)?
    var labels: (any MTLTexture)?
    var tones: (any MTLTexture)?
    var tints: (any MTLTexture)?

    init(_ values: any MTLTexture, on scale: value_scale, into target: any MTLTexture) {
        unsafe (self.values, self.target) = (values, target)
        unsafe record = chart_scaled(scale, columns: UInt32(values.width), rows: UInt32(values.height), width: Float(target.width), height: Float(target.height))
    }

    func with(_ change: (inout Self) -> Void) -> Self {
        var changed = unsafe self
        unsafe change(&changed)
        return unsafe changed
    }

    func pass(_ ramp: VisualizationRamp) -> Pass { unsafe pass(ramp.knots) }

    func pass(_ colors: [field_knot], blend: field_blend = .linear) -> Pass {
        var drawn = unsafe record
        unsafe drawn.colors = field_response(knots: field_knot_rows(first: nil, count: UInt32(colors.count), reserved: 0), blend: blend, measure: .value)
        return unsafe EffectLibrary.pass("chart_scaled_colors", textures: [target, values, covered, labels, tones, tints], buffers: [.value(drawn), .array(colors, accesses: [])])
    }
}

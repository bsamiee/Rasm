public import Color
internal import Encoding
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_canvas { public static let pixels = Self(extent: .zero, time: 0, shutter: 0) }

extension FieldTypes { package static let keys = unsafe Self(count: 1) { unsafe imaging_key_type() } }

extension imaging_key: FieldRecord {}

// --- [KEYS]

extension Field {
    public static let canvas = Self.picture(.content)

    public func keyed(
        by measure: imaging_measure, within bounds: ClosedRange<Float> = -.infinity...(.infinity), softness: Float = 0, inStops: Bool = false, answer: imaging_key_answer = .window,
        alpha: shading_color_alpha = .premultiplied, light: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    ) -> Self {
        Self(
            imaging_key(
                source: 0, measure: measure, alpha: alpha, light: imaging_light_weights(light), stops: inStops ? 1 : 0, answer: answer, low: bounds.lowerBound, high: bounds.upperBound,
                softness: softness), .field(self, at: \.source))
    }

    public func keyed(
        near color: PerceptualColor, hue width: Float, chroma: Float = .infinity, lightness: Float = .infinity, softness: Float = 0.25, alpha: shading_color_alpha = .premultiplied
    ) throws(RenderingError) -> Self {
        let picked = color.oklab
        let (depth, across, up) = (Float(picked.x), Float(picked.y), Float(picked.z))
        let (hue, distance): (Float, Float) = (atan2(up, across) / (2 * .pi), hypot(across, up))
        let axes: [(measure: imaging_measure, center: Float, width: Float)] = [(.perceived_hue, hue, width), (.perceived_chroma, distance, chroma), (.perceived_lightness, depth, lightness)]
        try RenderingError.require(softness.isFinite && softness >= 0 && axes.allSatisfy { axis in axis.center.isFinite && axis.width >= 0 }, .parameters)
        return try axes.lazy.filter(\.width.isFinite).folded(from: Optional<Self>.none) { held, axis throws(RenderingError) in
            let half: Float = axis.width / 2
            let edge = softness * half
            try RenderingError.require(edge.isFinite, .parameters)
            let key = keyed(by: axis.measure, within: (axis.center - half)...(axis.center + half), softness: edge, alpha: alpha)
            return held?.combined(.product, with: key) ?? key
        } ?? .value(1)
    }
}

// --- [PLANS]

extension imaging_canvas {
    public func plan(
        selecting field: Field, of picture: (any MTLTexture)? = nil, into matte: any MTLTexture,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let (record, pictures) = try field.chain(on: self, over: matte, made: made)
        try RenderingError.require(!record.readsContent || picture != nil, .requiredInput)
        let reading = try imaging_selection_role.followed.resources(following: pictures, beside: [.picture: picture])
        return unsafe Pass.Plan(imaging_selection_plan, reading: reading, writing: [.matte: .texture(matte)], library: .imaging) { arena in
            unsafe imaging_selection(canvas: self, fields: arena.chain(record.chain))
        }
    }
}

extension Field {
    func chain(
        on canvas: imaging_canvas, over target: any MTLTexture, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (record: LoweredRecord, pictures: [any MTLTexture]) {
        try AuthoredRecord(UInt32.zero, [.field(self, at: \.self)]).chain(on: canvas, over: target, types: .keys, made: made)
    }
}

extension AuthoredRecord {
    func chain(
        on canvas: imaging_canvas, over target: any MTLTexture, types: FieldTypes = .shared, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (record: LoweredRecord, pictures: [any MTLTexture]) {
        let extent = canvas.extent.min() > 0 ? canvas.extent : SIMD2(Float(target.width), Float(target.height))
        let conditions = FieldConditions(extent: extent, time: Double(canvas.time), shutter: Double(canvas.shutter))
        let lowered = try lowered(under: conditions, types: types)
        let pictures = try lowered.pictures.map { picture throws(RenderingError) in
            try RenderingError.require(picture.region == nil, .region)
            return try picture.texture(on: target.device, made: made)
        }
        return (lowered, pictures)
    }
}

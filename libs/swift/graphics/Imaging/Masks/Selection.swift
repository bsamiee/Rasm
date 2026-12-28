public import Color
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [VALUES] --------------------------------------------------------------------------

extension imaging_canvas { public static let pixels = Self(extent: .zero, time: 0, shutter: 0) }

extension FieldTypes { package static let keys = unsafe Self(count: 1) { unsafe imaging_key_type() } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_key: FieldRecord {}

// --- [KEYS]

extension Field {
    public static let canvas = Self.picture(.content)

    public func keyed(
        by measure: imaging_measure, within bounds: ClosedRange<Float> = -.infinity...(.infinity), softness: Float = 0, inStops: Bool = false, answer: imaging_key_answer = .window,
        alpha: metal_pixel_alpha = .premultiplied, light: SIMD3<Float> = Gamut.sRGB.luminanceWeights
    ) -> Self {
        Self(
            imaging_key(
                source: 0, measure: measure, alpha: alpha, light: Light_weights(light), stops: inStops ? 1 : 0, answer: answer, low: bounds.lowerBound, high: bounds.upperBound, softness: softness),
            .field(self, at: \.source))
    }

    public func keyed(
        near light: SIMD3<Float>, hue width: Float, chroma: Float = .infinity, lightness: Float = .infinity, softness: Float = 0.25, alpha: metal_pixel_alpha = .premultiplied
    ) -> Self {
        let picked = PerceptualColor(gamut: .sRGB, linear: SIMD3<Double>(light)).oklab
        let (depth, across, up) = (Float(picked.x), Float(picked.y), Float(picked.z))
        let axes: [(measure: imaging_measure, center: Float, width: Float)] = [
            (.perceived_hue, atan2(up, across) / (2 * .pi), width), (.perceived_chroma, hypot(across, up), chroma), (.perceived_lightness, depth, lightness)
        ]
        let keys = axes.filter(\.width.isFinite).map { axis in
            keyed(by: axis.measure, within: axis.center - axis.width / 2...axis.center + axis.width / 2, softness: softness * axis.width / 2, alpha: alpha)
        }
        return keys.dropFirst().reduce(keys.first ?? .value(1)) { held, key in held.combined(.product, with: key) }
    }
}

// --- [PLANS]

extension Field {
    internal func chain(on canvas: imaging_canvas, over target: any MTLTexture, made: (any PictureSource) throws(RenderingError) -> any MTLTexture) throws(RenderingError) -> (
        record: LoweredRecord, pictures: [any MTLTexture]
    ) { try AuthoredRecord(UInt32.zero, [.field(self, at: \.self)]).chain(on: canvas, over: target, types: .keys, made: made) }
}

extension AuthoredRecord {
    internal func chain(
        on canvas: imaging_canvas, over target: any MTLTexture, types: FieldTypes = .shared, made: (any PictureSource) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> (record: LoweredRecord, pictures: [any MTLTexture]) {
        let extent = canvas.extent.min() > 0 ? canvas.extent : SIMD2(Float(target.width), Float(target.height))
        let conditions = FieldConditions(extent: extent, time: Double(canvas.time), shutter: Double(canvas.shutter))
        let lowered = try Result { () throws(FieldRefusal) in try self.lowered(under: conditions, types: types) }.mapError { refusal in RenderingError(refusal) }.get()
        let pictures = try lowered.pictures.map { picture throws(RenderingError) in
            try RenderingError.require(picture.region == nil, .region)
            return try picture.texture(on: target.device, made: made)
        }
        return (lowered, pictures)
    }
}

extension imaging_canvas {
    public func plan(
        selecting field: Field, of picture: (any MTLTexture)? = nil, into matte: any MTLTexture,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let (record, pictures) = try field.chain(on: self, over: matte, made: made)
        try RenderingError.require(!record.readsContent || picture != nil, .requiredInput)
        let followed = pictures.enumerated().compactMap { index, texture in
            imaging_selection_role(rawValue: imaging_selection_role.followed.rawValue + UInt32(index)).map { role in (role, Pass.Plan.Resource?.some(.texture(texture))) }
        }
        let reading = Dictionary(uniqueKeysWithValues: followed).merging([.picture: picture.map { .texture($0) }]) { _, canvas in canvas }
        return Pass.Plan(reading: reading, writing: [.matte: .texture(matte)], library: .imaging) { request, storage, size, refusal in
            unsafe record.chain.withUnsafeBytes { chain in
                unsafe withUnsafePointer(to: imaging_selection(canvas: self, fields: chain.baseAddress)) { selection in unsafe imaging_selection_plan(selection, request, storage, size, refusal) }
            }
        }
    }
}

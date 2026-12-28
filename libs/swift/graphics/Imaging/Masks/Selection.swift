public import Color
internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageSelection: Sendable {
    public struct Term: Sendable {
        public var record: Selection_term
        public var picture: (any MTLTexture)?

        public init(_ record: Selection_term, picture: (any MTLTexture)? = nil) { (self.record, self.picture) = (record, picture) }

        public init(
            _ measure: Selection_measure, answer: Selection_answer = .selection_answer_window, within bounds: ClosedRange<Float> = -.infinity...(.infinity), softness: Float = 0,
            of picture: (any MTLTexture)? = nil, axis: SIMD3<Float> = Gamut.sRGB.luminanceWeights
        ) {
            self.init(
                Selection_term(
                    key: Selection_key(
                        picture: .init(), measure: measure, answer: answer, low: bounds.lowerBound, high: bounds.upperBound, softness: softness, axis: .init(x: axis.x, y: axis.y, z: axis.z)),
                    join: .selection_join_intersect, from: 0, earlier: 0, share: 1, inverted: 0, place: .selection_place_canvas), picture: picture)
        }

        internal func validate(at index: Int) throws(RenderingError) {
            try RenderingError.require(
                !record.key.low.isNaN && !record.key.high.isNaN && record.key.softness.isFinite && record.key.softness >= 0 && (0...1).contains(record.share) && record.from <= index
                    && record.earlier <= index, .parameters)
        }
    }

    public var terms: [Term]

    public init(_ terms: [Term] = []) { self.terms = terms }

    public func passes(on source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let records = try records()
        let selection = ImageRecord(Selection(terms: UInt32(terms.count), reserved: (0, 0, 0)), prefixed: false, followedBy: records)
        try ImageGPU.match([source], target, sampling: selection.reads)
        return [ImageGPU.kernel("imaging_selection", into: target, reading: [source], buffers: [.buffer(try target.device.buffer(copying: selection.bytes.span))], indirectReads: selection.reads)]
    }

    internal func records() throws(RenderingError) -> [ImageRecord] {
        let limit = Int(Selection_limit.selection_limit_terms.rawValue)
        try RenderingError.require(terms.count <= limit, .capacity(terms.count, limit: limit))
        return try terms.enumerated().map { index, term throws(RenderingError) in
            try term.validate(at: index)
            return ImageRecord(term.record, attaching: [(\.key.picture, term.picture)])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ImageSelection.Term {

    // --- [MEASURES]

    public static func matte(_ picture: any MTLTexture) -> Self { Self(.selection_measure_value, answer: .selection_answer_value, of: picture) }

    public static func coverage(of picture: (any MTLTexture)? = nil) -> Self { Self(.selection_measure_coverage, answer: .selection_answer_value, of: picture) }

    public static func stops(_ bounds: ClosedRange<Float>, softness: Float = 0) -> Self { Self(.selection_measure_light, within: bounds, softness: softness) }

    public static func hue(around turn: Float, width: Float, softness: Float = 0, perceived: Bool = true) -> Self {
        Self(perceived ? .selection_measure_perceived_hue : .selection_measure_hue, within: turn - width / 2...turn + width / 2, softness: softness)
    }

    public static func color(near light: SIMD3<Float>, hue width: Float, chroma: Float = .infinity, lightness: Float = .infinity, softness: Float = 0.25) -> [Self] {
        let picked = PerceptualColor(gamut: .sRGB, linear: SIMD3<Double>(light)).oklab
        let (depth, across, up) = (Float(picked.x), Float(picked.y), Float(picked.z))
        let axes: [(measure: Selection_measure, center: Float, width: Float)] = [
            (.selection_measure_perceived_hue, atan2(up, across) / (2 * .pi), width), (.selection_measure_perceived_chroma, hypot(across, up), chroma), (.selection_measure_perceived_lightness, depth, lightness)
        ]
        return axes.filter { axis in axis.width.isFinite }.map { axis in Self(axis.measure, within: axis.center - axis.width / 2...axis.center + axis.width / 2, softness: softness * axis.width / 2) }
    }

    // --- [COMPOSITION]

    public func joined(by join: Selection_join, to term: Int = 0) -> Self {
        var next = self
        (next.record.join, next.record.from) = (join, UInt32(term))
        return next
    }

    public func share(_ share: Float) -> Self {
        var next = self
        next.record.share = share
        return next
    }

    public func over(_ place: Selection_place) -> Self {
        var next = self
        next.record.place = place
        return next
    }

    public static prefix func ! (term: Self) -> Self {
        var next = term
        next.record.inverted = term.record.inverted == 0 ? 1 : 0
        return next
    }

    public static func result(of term: Int) -> Self {
        var next = Self(.selection_measure_value, answer: .selection_answer_value)
        next.record.earlier = UInt32(term)
        return next
    }
}

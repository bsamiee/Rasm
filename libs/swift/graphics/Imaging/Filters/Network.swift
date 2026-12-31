public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageNetwork: Sendable {
    @MemberwiseInit(.public) public struct Layer: Sendable {
        public var shape: imaging_neural_layer
        public var weights: [Float]
    }

    public var layers: [Layer]
}

extension ImageNetwork {
    public func plan(from guides: [any MTLTexture], into targets: [any MTLTexture]) throws(RenderingError) -> Pass.Plan {
        try plan(reading: Self.roles(.guide, guides), writing: Self.roles(.target, targets), grade: nil)
    }

    public func plan(grading picture: any MTLTexture, from guides: [any MTLTexture], by grade: imaging_neural_grade, into graded: any MTLTexture) throws(RenderingError) -> Pass.Plan {
        try plan(reading: Self.roles(.guide, guides).merging([.picture: .texture(picture)]) { _, own in own }, writing: [.graded: .texture(graded)], grade: grade)
    }

    private static func roles(_ first: imaging_neural_role, _ textures: [any MTLTexture]) throws(RenderingError) -> [imaging_neural_role: Pass.Plan.Resource] {
        try first.resources(following: textures, limit: Int(imaging_neural_pictures))
    }

    private func requireStated(grading isGraded: Bool) throws(RenderingError) {
        let (pictures, before) = (Int(imaging_neural_pictures), [0] + layers.map { layer in Int(layer.shape.targets) })
        let most = UInt64.bitWidth - Int(imaging_neural_role.weights.rawValue)
        try RenderingError.require((1...most).contains(layers.count), .capacity(layers.count, limit: most))
        let refused = layers.indices.first { index in
            let (shape, weights, held) = (layers[index].shape, layers[index].weights, before[index])
            let (width, side, targets) = (Int(shape.width), Int(shape.side), Int(shape.targets))
            let isWeighing = shape.weighs != 0
            let isSized = [32, 64].contains(width) && !side.isMultiple(of: 2) && (isWeighing ? side * side <= width : side <= 9)
            let isCounted = (1...(isWeighing ? 1 : min(pictures, width / 4))).contains(targets) && ((held == 0 ? 1 : 0)...(pictures - held)).contains(Int(shape.guides))
            let pass = isSized && isCounted && shape.hidden < UInt32(imaging_neural_products) ? imaging_neural_pass_after(UInt32(held), shape) : nil
            return pass.map { pass in pass.inputs > UInt32(imaging_neural_inputs) || weights.count != Int(imaging_neural_weight_count(pass)) || !weights.allSatisfy(\.isFinite) } ?? true
        }
        try RenderingError.require(refused == nil, .unfit, at: "layers[\(refused ?? 0)]", stating: "The shape of this layer is no shape a network runs, or its weights do not fill it")
        let last = Int(layers[layers.count - 1].shape.targets)
        try RenderingError.require(!isGraded || last >= 4 && last.isMultiple(of: 2), .unfit, at: "layers", stating: "A grade reads an even number of at least 4 pictures from the last layer")
    }

    private func plan(
        reading: [imaging_neural_role: Pass.Plan.Resource], writing: [imaging_neural_role: Pass.Plan.Resource], grade: imaging_neural_grade?
    ) throws(RenderingError) -> Pass.Plan {
        try requireStated(grading: grade != nil)
        let (shapes, weights) = (layers.map(\.shape), layers.flatMap(\.weights))
        return Pass.Plan(reading: reading, writing: writing, library: .imaging) { request, storage, size, refusal in
            @unsafe func plan(_ layers: UnsafePointer<imaging_neural_layer>, _ values: UnsafePointer<Float>, _ grading: UnsafePointer<imaging_neural_grade>?) -> Int {
                var network = unsafe imaging_neural_network(layers: layers, layer_count: shapes.count, weights: values, weight_count: weights.count, grade: grading)
                return unsafe imaging_neural_plan(&network, request, storage, size, refusal)
            }
            return switch grade {
            case var grade?: unsafe plan(shapes, weights, &grade)
            case nil: unsafe plan(shapes, weights, nil)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_neural_layer {
    public static func products(
        of guides: Int, into targets: Int, width: Int = 32, hidden: Int, side: Int = 3, negativeSlope slope: Float = 0, spacing: Float = 1, narrowing: Float = 0, widening: Float = 0, kept: Float = 0
    ) -> Self {
        Self(
            guides: UInt32(clamping: guides), targets: UInt32(clamping: targets), weighs: 0, width: UInt32(clamping: width), hidden: UInt32(clamping: hidden), side: UInt32(clamping: side),
            slope: slope, spacing: spacing, narrowing: narrowing, widening: widening, kept: kept)
    }

    public var weighingNeighborhood: Self {
        var weighing = self
        (weighing.weighs, weighing.targets) = (1, 1)
        return weighing
    }
}

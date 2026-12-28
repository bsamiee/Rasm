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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_neural_layer {
    public static func products(
        of guides: Int, into targets: Int, width: Int = 32, hidden: Int, side: Int = 3, negativeSlope slope: Float = 0, spacing: Float = 1, narrowing: Float = 0, widening: Float = 0,
        kept: Float = 0
    ) -> Self {
        Self(
            guides: UInt32(clamping: guides), targets: UInt32(clamping: targets), weighs: 0, width: UInt32(clamping: width), hidden: UInt32(clamping: hidden), side: UInt32(clamping: side), slope: slope,
            spacing: spacing, narrowing: narrowing, widening: widening, kept: kept)
    }

    public var weighingNeighborhood: Self {
        var weighing = self
        (weighing.weighs, weighing.targets) = (1, 1)
        return weighing
    }
}

extension ImageNetwork {
    public func plan(from guides: [any MTLTexture], into targets: [any MTLTexture]) -> Pass.Plan { plan(reading: Self.roles(.guide, guides), writing: Self.roles(.target, targets), grade: nil) }

    public func plan(grading picture: any MTLTexture, from guides: [any MTLTexture], by grade: imaging_neural_grade, into graded: any MTLTexture) -> Pass.Plan {
        plan(reading: Self.roles(.guide, guides).merging([.picture: .texture(picture)]) { _, own in own }, writing: [.graded: .texture(graded)], grade: grade)
    }

    private static func roles(_ first: imaging_neural_role, _ textures: [any MTLTexture]) -> [imaging_neural_role: Pass.Plan.Resource] {
        let bound = textures.prefix(Int(imaging_neural_pictures)).enumerated().compactMap { index, texture in
            imaging_neural_role(rawValue: first.rawValue + UInt32(index)).map { role in (role, Pass.Plan.Resource.texture(texture)) }
        }
        return Dictionary(uniqueKeysWithValues: bound)
    }

    private func plan(reading: [imaging_neural_role: Pass.Plan.Resource], writing: [imaging_neural_role: Pass.Plan.Resource], grade: imaging_neural_grade?) -> Pass.Plan {
        let (shapes, weights, grades) = (layers.map(\.shape), layers.flatMap(\.weights), grade.map { [$0] } ?? [])
        return Pass.Plan(reading: reading.mapValues(Optional.some), writing: writing, library: .imaging) { request, storage, size, refusal in
            shapes.withUnsafeBufferPointer { shapes in
                weights.withUnsafeBufferPointer { weights in
                    grades.withUnsafeBufferPointer { grades in
                        let network = unsafe imaging_neural_network(
                            layers: shapes.baseAddress.unsafelyUnwrapped, layer_count: shapes.count, weights: weights.baseAddress.unsafelyUnwrapped, weight_count: weights.count,
                            grade: grades.isEmpty ? nil : grades.baseAddress)
                        return withUnsafePointer(to: network) { network in unsafe imaging_neural_plan(network, request, storage, size, refusal) }
                    }
                }
            }
        }
    }
}

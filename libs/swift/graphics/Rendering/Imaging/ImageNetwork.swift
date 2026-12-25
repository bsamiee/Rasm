internal import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageNetwork: Sendable {
    public enum Output: Sendable {
        case pictures(Int)
        case weighedNeighborhood
    }

    public struct Layer: Sendable {
        public var guides: Int
        public var output: Output
        public var width: Int
        public var hidden: Int
        public var weights: [Float]
        public var negativeSlope: Float = 0
        public var side: Int = 3
        public var spacing: Float = 1
        public var narrowing: Float = 0
        public var widening: Float = 0
        public var kept: Float = 0

        public init(guides: Int, output: Output, width: Int = 32, hidden: Int, weights: [Float]) {
            (self.guides, self.output, self.width, self.hidden, self.weights) = (guides, output, width, hidden, weights)
        }

        var targets: Int {
            switch output {
            case .pictures(let count): count
            case .weighedNeighborhood: 1
            }
        }

        var weighs: Bool {
            switch output {
            case .pictures: false
            case .weighedNeighborhood: true
            }
        }

        func record(after previous: Int) throws(RenderingError) -> NeuralPassParameters {
            let pictures = guides + previous
            let most = Int(neural_pictures)
            try RenderingError.require(
                (1...most).contains(pictures) && guides >= 0 && (1...min(most, width / 4)).contains(targets) && [32, 64].contains(width) && (0..<Int(neural_products)).contains(hidden)
                    && side % 2 == 1 && (1...9).contains(side) && (!weighs || side * side <= width) && [negativeSlope, spacing, narrowing, widening, kept].allSatisfy { $0.isFinite && $0 >= 0 }
                    && weights.allSatisfy(\.isFinite), .parameters)
            var record = NeuralPassParameters(
                network: .init(inputs: 0, width: UInt32(width), hidden: UInt32(hidden), slope: negativeSlope), pictures: UInt32(pictures), targets: UInt32(targets), side: UInt32(side),
                spacing: spacing, narrowing: narrowing, widening: widening, kept: kept)
            record.network.inputs = neural_input_count(record)
            try RenderingError.require(record.network.inputs <= UInt32(neural_inputs) && weights.count == Int(neural_weight_count(record.network)), .parameters)
            return record
        }
    }

    public struct Grade: Sendable {
        public var luminance: SIMD3<Float>
        public var range: ClosedRange<Float> = 0...1
        public var stops: ClosedRange<Float> = -8...8
        public var strength: Float = 1

        public init(luminance: SIMD3<Float>) { self.luminance = luminance }
    }

    public let layers: [Layer]
    private let records: [NeuralPassParameters]

    public init(layers: [Layer]) throws(RenderingError) {
        try RenderingError.require(!layers.isEmpty, .parameters)
        self.layers = layers
        records = try zip(layers, [0] + layers.map(\.targets)).map { layer, previous throws(RenderingError) in try layer.record(after: previous) }
    }

    // --- [PASSES]

    public func passes(from guides: [any MTLTexture], into targets: [any MTLTexture]) throws(RenderingError) -> [Pass] {
        try RenderingError.require(!targets.isEmpty && targets.count == layers.last?.targets && layers.allSatisfy { $0.guides <= guides.count }, .parameters)
        let (target, slots) = (targets[0], Int(neural_pictures))
        try ImageGPU.requireMatchingExtent(targets, target)
        _ = try targets.map { output throws(RenderingError) in try ImageGPU.requireDisjoint(guides, from: output) }
        let group = MTLSize(width: 8, height: 4, depth: 1)
        let grid = Pass.Grid.threadgroups(MTLSize(width: 1 + (target.width - 1) / group.width, height: 1 + (target.height - 1) / group.height, depth: 1), threadsPerThreadgroup: group)
        let held = try layers.dropLast().map { layer throws(RenderingError) in
            try (0..<layer.targets).map { _ throws(RenderingError) in try ImageGPU.surface(target, format: .rgba16Float) }
        }
        func filled(_ textures: [any MTLTexture]) -> Pass.Argument { .textures(textures + Array(repeating: nil, count: slots - textures.count)) }
        return try zip(zip(layers, records), zip([[]] + held, held + [targets])).map { stage, pictures throws(RenderingError) in
            let ((layer, record), (previous, written)) = (stage, pictures)
            let stored = try target.device.buffer(of: Float16.self, count: Int(neural_stored_count(record.network)), options: .storageModePrivate, label: "Network.Weights")
            let weights = try target.device.buffer(copying: layer.weights.span)
            return [
                Pass(
                    "neural_weights", bindings: Pass.bindings(buffers: [.buffer(weights), .buffer(stored), .value(record.network)]), library: .rendering,
                    grid: .threads(MTLSize(width: layer.weights.count, height: 1, depth: 1))),
                Pass(
                    "neural_pass",
                    bindings: [
                        .texture(0): filled(written), .texture(slots): filled(Array(guides.prefix(layer.guides)) + previous), .buffer(0): .value(record), .buffer(1): .buffer(stored),
                        .threadgroupMemory(0): .threadgroupMemory((Int(neural_scratch_bytes(record)) + 15) & ~15)
                    ], library: .rendering,
                    constants: [Int(neural_constant_width.rawValue): .uint32(record.network.width), Int(neural_constant_weighs.rawValue): .bool(layer.weighs)], grid: grid)
            ]
        }.flatMap(\.self)
    }

    public func graded(_ source: any MTLTexture, thumbnail: any MTLTexture, by grade: Grade, grid: SIMD2<Int> = SIMD2(16, 16), into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try RenderingError.require(
            grid.x > 0 && grid.y > 0 && (grade.range.upperBound - grade.range.lowerBound).isNormal && grade.stops.lowerBound.isFinite && grade.stops.upperBound.isFinite && (0...1).contains(grade.strength)
                && [grade.luminance.x, grade.luminance.y, grade.luminance.z].allSatisfy(\.isFinite) && layers.last.map { $0.targets >= 4 && $0.targets % 2 == 0 } ?? false, .parameters)
        let slices = layers.last?.targets ?? 0
        let layout = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: grid.x, height: grid.y, mipmapped: false)
        (layout.textureType, layout.arrayLength, layout.storageMode, layout.usage) = (.type2DArray, slices, .private, [.shaderRead, .shaderWrite])
        let lattice = try target.device.texture(layout)
        let views = (0..<slices).compactMap { lattice.makeTextureView(pixelFormat: .rgba16Float, textureType: .type2D, levels: 0..<1, slices: $0..<($0 + 1)) }
        let parameters = AffineGridParameters(
            luminance: .init(x: grade.luminance.x, y: grade.luminance.y, z: grade.luminance.z), range: .init(x: grade.range.lowerBound, y: grade.range.upperBound),
            stops: .init(x: grade.stops.lowerBound, y: grade.stops.upperBound), strength: grade.strength)
        return try passes(from: [thumbnail], into: views) + [ImageGPU.kernel("affine_grid", into: target, reading: [source, lattice], buffers: [.value(parameters)])]
    }
}

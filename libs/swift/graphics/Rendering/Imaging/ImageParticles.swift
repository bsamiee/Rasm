public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [MODELS] --------------------------------------------------------------------------

public struct ImageParticles: Sendable {
    public struct Lattice: Sendable {
        public var spacing: Float
        public var firstColumn: Int32
        public var count: SIMD2<UInt16>
        public var travel: SIMD4<Float>
        public var depthSlice: SIMD3<Float>

        public init(spacing: Float, firstColumn: Int32, count: SIMD2<UInt16>, travel: SIMD4<Float>, depthSlice: SIMD3<Float>) {
            self.spacing = spacing
            self.firstColumn = firstColumn
            self.count = count
            self.travel = travel
            self.depthSlice = depthSlice
        }

        fileprivate var width: Int { Int(count.x) * Int(count.y) }

        fileprivate var entries: [SIMD4<Float>] { [SIMD4(spacing, Float(firstColumn), Float(count.x), Float(count.y)), travel, SIMD4(depthSlice.x, depthSlice.y, depthSlice.z, 0)] }
    }

    private let lattice: ImageColorTable
    private let candidateCount: Int
    private let colors: ImageColorTable
    private let shutter: ImageColorTable
    private let quadrature: ImageColorTable

    public init(lattice: [Lattice], colors: ImageColorTable, shutter: ImageColorTable, quadrature: ImageColorTable) throws(RenderingError) {
        let limit = colors.texture.device.maximumTexture2DExtent
        let candidates = lattice.reduce(0) { count, cell in count + cell.width }
        try RenderingError.require(
            (1...limit).contains(candidates) && !lattice.isEmpty && lattice.allSatisfy { cell in cell.spacing.isFinite && cell.spacing > 0 && cell.width > 0 } && colors.texture.height == 1
                && shutter.texture.height == 1 && quadrature.texture.height == 1, .parameters)
        self.lattice = try ImageColorTable(lattice.flatMap(\.entries), on: colors.texture.device, rowWidth: 3 * lattice.count)
        candidateCount = candidates
        self.colors = colors
        self.shutter = shutter
        self.quadrature = quadrature
    }

    public func passes(_ parameters: ParticleLayer, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let count = Int(parameters.colorCount) + Int(parameters.coatingCount) + Int(parameters.glowCount)
        try RenderingError.require(
            parameters.band > 0 && parameters.depth > 0 && parameters.cells.disc.squeeze > 0 && parameters.colorCount > 0 && (parameters.covering == 0 || parameters.coatingCount > 0)
                && (parameters.incandescence == 0 || parameters.glowCount > 0) && count == colors.count, .parameters)
        let bands = 1 + (target.height - 1) / Int(parameters.band)
        let candidates = try ImageGPU.surface(target, width: candidateCount, height: bands)
        let stages = [
            ImageGPU.kernel(
                "dust_field", into: candidates, reading: [lattice.texture],
                buffers: [.value(DustField(particles: parameters, width: UInt32(target.width), height: UInt32(target.height))), ImageGPU.origin])
        ]
        let sorted = try Self.sorted(candidates)
        let draw = ImageGPU.kernel(
            "particle_layer", into: target, reading: [sorted.output, colors.texture, lattice.texture, shutter.texture, quadrature.texture], buffers: [.value(parameters), ImageGPU.origin])
        return stages + sorted.passes + [draw]
    }

    private static func sorted(_ source: any MTLTexture) throws(RenderingError) -> (output: any MTLTexture, passes: [Pass]) {
        let levels = Int.bitWidth - (source.width - 1).leadingZeroBitCount
        let size = 1 << levels
        switch levels {
        case 0: return (source, [])
        default:
            let pair = try [ImageGPU.surface(source, width: size), ImageGPU.surface(source, width: size)]
            let local = min(levels, 8)
            let network = ((local - 1)..<levels).flatMap { level in
                ((local - 1)...level).reversed().map { step in
                    level < local ? RowSortStage(block: 2, step: 1, last: 2 << UInt32(level)) : RowSortStage(block: 2 << UInt32(level), step: 1 << UInt32(step), last: 2 << UInt32(level))
                }
            }
            let grid = Pass.Grid.threads(MTLSize(width: size, height: source.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 1 << local, height: 1, depth: 1))
            let passes = network.enumerated().map { index, stage in
                let input = index == 0 ? source : pair[(index - 1) % 2]
                return ImageGPU.kernel("image_row_sort", into: pair[index % 2], reading: [input], buffers: [.value(stage)], grid: grid)
            }
            return (pair[(passes.count - 1) % 2], passes)
        }
    }
}

public import Encoding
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

    public init(lattice: [Lattice], colors: ImageColorTable, shutter: ImageColorTable, quadrature: ImageColorTable) throws(DomainError<MetalPipelineReason>) {
        let candidates = lattice.reduce(0) { count, cell in count + cell.width }
        try ImageGPU.require(
            (1...16_384).contains(candidates) && !lattice.isEmpty && lattice.allSatisfy { cell in cell.spacing.isFinite && cell.spacing > 0 && cell.width > 0 } && colors.texture.height == 1
                && shutter.texture.height == 1 && quadrature.texture.height == 1, "Image particles", "Provide nonempty lattices, surface colors, shutter samples, and aperture quadrature")
        self.lattice = try ImageColorTable(lattice.flatMap(\.entries), on: colors.texture.device, rowWidth: 3 * lattice.count)
        candidateCount = candidates
        self.colors = colors
        self.shutter = shutter
        self.quadrature = quadrature
    }

    public func passes(_ parameters: ParticleLayer, into target: any MTLTexture) throws(DomainError<MetalPipelineReason>) -> [Pass] {
        let count = Int(parameters.colorCount) + Int(parameters.coatingCount) + Int(parameters.glowCount)
        try ImageGPU.require(
            parameters.band > 0 && parameters.depth > 0 && parameters.cells.disc.squeeze > 0 && parameters.colorCount > 0 && (parameters.covering == 0 || parameters.coatingCount > 0)
                && (parameters.incandescence == 0 || parameters.glowCount > 0) && count == colors.count, "Image particles",
            "Color, coating, and glow sections must match the table, with positive depth, aperture squeeze, and band height")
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

    private static func sorted(_ source: any MTLTexture) throws(DomainError<MetalPipelineReason>) -> (output: any MTLTexture, passes: [Pass]) {
        let levels = Int.bitWidth - (source.width - 1).leadingZeroBitCount
        let size = 1 << levels
        switch levels {
        case 0: return (source, [])
        default:
            let pair = try [ImageGPU.surface(source, width: size), ImageGPU.surface(source, width: size)]
            let network = (0..<levels).flatMap { level in (0...level).reversed().map { SIMD2<UInt32>(1 << (level + 1), 1 << $0) } }
            let passes = network.enumerated().map { index, stage in
                let input = index == 0 ? source : pair[(index - 1) % 2]
                return ImageGPU.kernel("image_row_sort", into: pair[index % 2], reading: [input], buffers: [.value(stage)])
            }
            return (pair[(passes.count - 1) % 2], passes)
        }
    }
}

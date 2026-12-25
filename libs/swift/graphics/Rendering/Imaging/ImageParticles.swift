internal import Darwin
public import ImagingLayout
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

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

        public init?(covering extent: SIMD2<Int>, layer: ParticleLayer, spacing: Float, depth: ClosedRange<Float>) {
            let side = Double(min(extent.x, extent.y))
            let cell = Double(spacing)
            let low = Double(depth.lowerBound)
            let high = Double(depth.upperBound)
            let emitter = layer.emitter
            func around() -> (left: Double, columns: Double, rows: Double, phase: SIMD4<Float>, lead: Double) {
                let reach = Double(emitter.z)
                let x = floor((Double(emitter.x) - reach) / cell) - 1
                let y = floor((Double(emitter.y) - reach) / cell) - 1
                return (x, floor((Double(emitter.x) + reach) / cell) - x + 1, floor((Double(emitter.y) + reach) / cell) - y + 1, .zero, 0)
            }
            func across() -> (left: Double, columns: Double, rows: Double, phase: SIMD4<Float>, lead: Double) {
                let near = pow(Double(layer.depth), -low)
                let far = pow(Double(layer.depth), -high)
                let scale = max(near, far)
                let size = layer.elements.size
                let drop = Double(max(1, layer.dropRange))
                let core = Double(max(0, size.value, size.value * size.least)) * Double(layer.elements.sizeSpread.law == .fixed ? 1 : layer.elements.sizeSpread.most) * drop
                let defocus = Double(layer.defocus)
                let focal = Double(layer.focal)
                let radius = max(core * near + defocus * abs(near - focal), core * far + defocus * abs(far - focal))
                let pixel = 1 / side
                let edge = radius * Double(layer.disc.circumradius) + 0.5 * max(pixel, radius * Double(layer.softness))
                let halo = layer.incandescence > 0 && layer.radiance > 0 ? 2.55 * max(radius, 0.5 * pixel) : 0
                let wind = layer.eddy > 0 ? abs(Double(layer.turbulence)) * scale : 0
                let support = SIMD2(max(edge / Double(layer.disc.squeeze), halo, 0.5 * pixel) + wind, max(edge, halo, 0.5 * pixel) + wind)

                let velocity = SIMD2<Double>(layer.velocity)
                let gravity = Double(layer.gravity)
                let shutter = -Double(layer.shutter)
                let apex = gravity == 0 ? 0 : min(max(-velocity.y / gravity, shutter), 0)
                let end = shutter * velocity
                let lastY = end.y.addingProduct(0.5 * gravity, shutter * shutter)
                let apexY = apex * velocity.y.addingProduct(0.5 * gravity, apex)
                let before = scale * SIMD2(min(0, end.x), min(0, lastY, apexY))
                let after = scale * SIMD2(max(0, end.x), max(0, lastY, apexY))

                let speed = pow(Double(layer.depth), -0.5 * (low + high)) * velocity
                let time = Double(layer.elements.time)
                let offset = SIMD2<Double>(layer.elements.travel)
                let travel = offset + time * speed
                let shift = SIMD2(floor(travel.x / cell), floor(travel.y / cell))
                let residual = SIMD2(travel.x.addingProduct(-shift.x, cell), travel.y.addingProduct(-shift.y, cell))
                let span = Double(1 << (Float.significandBitCount + 1))
                let half = Double(extent.x) * 0.5 * pixel + support.x
                let left = floor((-half - residual.x - after.x) / cell) - 1
                let columns = floor((half - residual.x - before.x) / cell) - left + 1
                let rows = ceil((Double(layer.band) * pixel + after.y - before.y + 2 * support.y) / cell) + 2
                let phase = SIMD4(Float(shift.x.remainder(dividingBy: span)), Float(shift.y.remainder(dividingBy: span)), Float(residual.x), Float(residual.y))
                return (left, columns, rows, phase, support.y + residual.y + after.y)
            }
            let (left, columns, rows, phase, lead) = emitter.z > 0 ? around() : across()
            switch (Int32(exactly: left), UInt16(exactly: columns), UInt16(exactly: rows)) {
            case (let first?, let width?, let height?) where cell > 0 && side > 0 && width > 0 && height > 0 && Float(exactly: first) != nil:
                self.init(spacing: spacing, firstColumn: first, count: SIMD2(width, height), travel: phase, depthSlice: SIMD3(Float(lead), depth.lowerBound, Float(high - low)))
            default: return nil
            }
        }

        fileprivate var width: Int { Int(count.x) * Int(count.y) }

        fileprivate var entries: [SIMD4<Float>] { [SIMD4(spacing, Float(firstColumn), Float(count.x), Float(count.y)), travel, SIMD4(depthSlice.x, depthSlice.y, depthSlice.z, 0)] }
    }

    private let lattice: ImageColorTable
    private let candidateCount: Int
    private let colors: ImageColorTable
    private let shutter: ImageColorTable
    private let quadrature: ImageColorTable

    public init(covering extent: SIMD2<Int>, layer: ParticleLayer, colors: ImageColorTable, shutter: ImageColorTable, quadrature: ImageColorTable, depthVariation: Float = 0) throws(RenderingError) {
        let levels = Int(layer.elements.levels)
        let limit = colors.texture.device.maximumTexture2DExtent / 3
        let spread = max(0, depthVariation) / (2 * Float(levels))
        let moving = layer.velocity != .zero || layer.gravity != 0
        let strata = layer.emitter.z > 0 || !moving || spread == 0 || layer.depth == 1 ? 1 : 4
        let windows = try (0..<min(levels * strata, limit + 1)).map { index throws(RenderingError) in
            let (level, slice) = index.quotientAndRemainder(dividingBy: strata)
            let center = (Float(level) + 0.5) / Float(levels)
            let cell = layer.elements.spacing * powf(layer.depth, -center) * Float(strata).squareRoot()
            let depth = strata == 1 ? center : center + (2 * (Float(slice) + 0.5) / Float(strata) - 1) * spread
            let variation = strata == 1 ? spread : 0
            switch depth.isFinite && variation.isFinite ? Lattice(covering: extent, layer: layer, spacing: cell, depth: (depth - variation)...(depth + variation)) : nil {
            case let window?: return window
            case nil: throw .init(.unmet(.parameters))
            }
        }
        try self.init(lattice: windows, colors: colors, shutter: shutter, quadrature: quadrature)
    }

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

    public func passes(
        _ parameters: ParticleLayer, into target: any MTLTexture, depth: (any MTLTexture)? = nil, density: (any MTLTexture)? = nil, size: (any MTLTexture)? = nil, brightness: (any MTLTexture)? = nil
    ) throws(RenderingError) -> [Pass] {
        let count = Int(parameters.colorCount) + Int(parameters.coatingCount) + Int(parameters.glowCount)
        try RenderingError.require(
            parameters.band > 0 && parameters.depth.isFinite && parameters.depth >= 1 && parameters.focal.isFinite && parameters.focal > 0 && parameters.evolution.isFinite
                && parameters.disc.circumradius.isFinite && parameters.disc.circumradius > 0 && parameters.disc.squeeze.isFinite && parameters.disc.squeeze > 0 && parameters.colorCount > 0
                && parameters.shutter.isFinite && parameters.shutter >= 0 && parameters.softness.isFinite && parameters.softness >= 0 && (0...1).contains(parameters.fade) && parameters.fringe.isFinite
                && parameters.defocus.isFinite && parameters.defocus >= 0 && parameters.turbulence.isFinite && (parameters.turbulence == 0 || (parameters.eddy.isFinite && parameters.eddy > 0))
                && parameters.radiance.isFinite && parameters.radiance >= 0 && (0...1).contains(parameters.haze) && (0...1).contains(parameters.cooling) && (0...1).contains(parameters.incandescence)
                && parameters.twinkle.isFinite && parameters.twinkleRate.isFinite && parameters.gravity.isFinite && parameters.launch.isFinite
                && (depth == nil || (parameters.nearest.isFinite && parameters.nearest > 0)) && (parameters.covering == 0 || parameters.coatingCount > 0)
                && (parameters.incandescence == 0 || parameters.glowCount > 0) && count == colors.count && (0...1).contains(parameters.catEye) && parameters.dropRange.isFinite
                && parameters.dropRange >= 0 && parameters.rim.isFinite && parameters.rim >= 0
                && (parameters.emitter.z == 0 || (parameters.emitter.z > 0 && parameters.elements.lifetime.isFinite && parameters.elements.lifetime > 0)), .parameters)
        let textures = [depth, density, size, brightness].compactMap(\.self)
        try RenderingError.require(([lattice.texture, colors.texture, shutter.texture, quadrature.texture] + textures).allSatisfy { $0.device === target.device }, .sameDevice)
        try RenderingError.require(textures.allSatisfy { $0.textureType == .type2D }, .textureType(.type2D))
        try ImageGPU.requireDisjoint(textures, from: target)
        let bound = ImageGPU.attach(parameters, [(\.scene, depth), (\.elements.density.coverage, density), (\.elements.size.coverage, size), (\.elements.gain.coverage, brightness)])
        let bands = 1 + (target.height - 1) / Int(parameters.band)
        let field = try ImageGPU.surface(target, width: candidateCount, height: 5 * bands)
        let placed = ImageGPU.kernel(
            "dust_field", into: field, reading: [lattice.texture], buffers: [.value(DustField(particles: bound, width: UInt32(target.width), height: UInt32(target.height))), ImageGPU.origin],
            grid: .threads(MTLSize(width: candidateCount, height: bands, depth: 1)), indirectReads: textures)
        let sorted = try Self.sorted(field, rows: bands)
        let draw = ImageGPU.kernel(
            "particle_layer", into: target, reading: [sorted.output, colors.texture, field, shutter.texture, quadrature.texture], buffers: [.value(bound), ImageGPU.origin], indirectReads: textures)
        return [placed] + sorted.passes + [draw]
    }

    private static func sorted(_ source: any MTLTexture, rows: Int) throws(RenderingError) -> (output: any MTLTexture, passes: [Pass]) {
        let levels = Int.bitWidth - max(1, source.width - 1).leadingZeroBitCount
        let size = 1 << levels
        let local = min(levels, RowSortStage.threadCount.trailingZeroBitCount)
        let scratch = try (0..<(levels == local ? 1 : 2)).map { _ throws(RenderingError) in try ImageGPU.surface(source, width: size, height: rows) }
        let network = ((local - 1)..<levels).flatMap { level in
            ((local - 1)...level).reversed().map { step in
                let block: UInt32 = 2 << UInt32(level)
                return level < local ? RowSortStage(block: 2, step: 1, last: block) : RowSortStage(block: block, step: 1 << UInt32(step), last: block)
            }
        }
        let grid = Pass.Grid.threads(MTLSize(width: size, height: rows, depth: 1), threadsPerThreadgroup: MTLSize(width: 1 << local, height: 1, depth: 1))
        let passes = network.enumerated().map { index, stage in
            let input = index == 0 ? source : scratch[(index - 1) % scratch.count]
            return ImageGPU.kernel("image_row_sort", into: scratch[index % scratch.count], reading: [input], buffers: [.value(stage)], grid: grid)
        }
        return (scratch[(passes.count - 1) % scratch.count], passes)
    }
}

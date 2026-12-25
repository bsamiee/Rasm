internal import Algorithms
internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct GroundCover: Sendable {
    @MemberwiseInit(.public) public struct Gusts: Equatable, Sendable {
        public var wavelength: Float? = nil
        public var advection: SIMD2<Float>? = nil
        public var evolution: Float = 0
    }

    @MemberwiseInit(.public) public struct Species: Equatable, Sendable {
        public let height: ClosedRange<Float>
        public let halfWidth: Float
        public let flexibility: Float
        public let color: SIMD3<Float>
        public var weight: Float = 1
        public var rootColor: SIMD3<Float>? = nil
        public var tipColor: SIMD3<Float>? = nil
    }

    public var species: [Species]
    public var patches: SIMD2<UInt32>
    public var worldBoundsXZ: SIMD4<Float>
    public var lodDistance: Float
    public var wind: SIMD3<Float> = .zero
    public var gusts: Gusts = Gusts()
    public var cover: Coverage = .whole
    public var bladesPerPatch: Int = GroundCoverRecord.bladeCapacity
    public var seed: UInt32 = 0
    public var clumpSize: Float = 0.4
    public var clustering: Float = 1
    public var swayFloor: Float = 0.4
    public var farThinning: Float = 0.875
    public var distantWidth: Float = 2.2
    public var terrainAlignment: Float = 0
    public var taper: SIMD2<Float> = SIMD2(0.76, 0.4)
    public var depthCompare: MTLCompareFunction = .lessEqual

    public func pass(
        terrain: any MTLTexture, density: any MTLTexture, clipFromWorld: simd_float4x4, camera: SIMD3<Float>, time: Double, into destination: any MTLTexture, depth: any MTLTexture
    ) throws(RenderingError) -> Pass {
        let descriptor = MTL4RenderPassDescriptor.color(destination, load: .load)
        descriptor.depthAttachment.texture = depth
        descriptor.depthAttachment.loadAction = .load
        descriptor.depthAttachment.storeAction = .store
        let growth = try growth(clipFromWorld: clipFromWorld, camera: camera, time: time)
        let blades = Pass.RenderCommand.mesh(
            .mesh("ground_cover", fragment: "ground_cover_ink", library: .bundle(EffectLibrary.bundle)), .threadgroups(MTLSize(width: Int(patches.x), height: Int(patches.y), depth: 1)),
            meshThreads: MTLSize(width: bladesPerPatch, height: 1, depth: 1), meshBindings: Pass.bindings([terrain, density], buffers: [.value(growth.record), .array(growth.species)]),
            state: RenderState(depthStencil: try depthState(on: destination.device)))
        return .render(descriptor: descriptor, label: "Ground cover") { blades }
    }

    private func depthState(on device: any MTLDevice) throws(RenderingError) -> any MTLDepthStencilState {
        let descriptor = MTLDepthStencilDescriptor()
        descriptor.depthCompareFunction = depthCompare
        descriptor.isDepthWriteEnabled = true
        return switch device.makeDepthStencilState(descriptor: descriptor) {
        case let state?: state
        case nil: throw .unavailable(.depthStencilState)
        }
    }

    private func growth(clipFromWorld: simd_float4x4, camera: SIMD3<Float>, time: Double) throws(RenderingError) -> (record: GroundCoverRecord, species: [GroundCoverSpeciesRecord]) {
        let weighted = species.filter { $0.weight > 0 }
        let weights = Array(weighted.map { Double($0.weight) }.reductions(0, +).dropFirst())
        let wavelength = gusts.wavelength ?? max(clumpSize, species.lazy.map(\.height.upperBound).max() ?? 0)
        let moment = time.truncatingRemainder(dividingBy: 1_024)
        let origin = (gusts.advection ?? SIMD2(wind.x, wind.z)) * Float(moment)
        let phase = gusts.evolution * Float(moment)
        let finite = [
            worldBoundsXZ.x, worldBoundsXZ.y, worldBoundsXZ.z, worldBoundsXZ.w, camera.x, camera.y, camera.z, lodDistance, wind.x, wind.y, wind.z, Float(moment), clumpSize, wavelength, origin.x, origin.y,
            phase, distantWidth
        ].allSatisfy(\.isFinite)
        let positive = [worldBoundsXZ.z, worldBoundsXZ.w, lodDistance, wavelength, distantWidth].allSatisfy { $0 > 0 } && clumpSize >= 0
        let shares = [swayFloor, farThinning, terrainAlignment, clustering, taper.x].allSatisfy { 0...1 ~= $0 } && 0...taper.x ~= taper.y
        let isPlanted = !weighted.isEmpty && species.allSatisfy(\.isValid) && patches.x > 0 && patches.y > 0 && 1...GroundCoverRecord.bladeCapacity ~= bladesPerPatch && cover.picture == nil
        try RenderingError.require(finite && positive && shares && isPlanted, .parameters)
        let total = weights.last ?? 1
        let traits = zip(weighted, weights).map { item, cumulative in item.record(cumulativeWeight: Float(cumulative / total)) }
        let aspect = Double(worldBoundsXZ.w) * Double(patches.x) / (Double(worldBoundsXZ.z) * Double(patches.y))
        let rows = Int(min(Double(bladesPerPatch), max(1, (Double(bladesPerPatch) * aspect).squareRoot().rounded())))
        let record = GroundCoverRecord(
            cover: cover.record(at: moment), clip: clipFromWorld, bounds: worldBoundsXZ, viewer: SIMD4(camera, lodDistance), wind: wind, gustOrigin: origin, patches: patches,
            blades: UInt32(bladesPerPatch), species: UInt32(traits.count), rows: UInt32(rows), seed: seed, clump: clumpSize, sway: swayFloor, thinning: farThinning, gustWavelength: wavelength,
            gustPhase: phase, terrainAlignment: terrainAlignment, taper: taper, clustering: clustering, distantWidth: distantWidth)
        return (record, traits)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GroundCover.Species {
    fileprivate var isValid: Bool {
        let scalars = [height.lowerBound, height.upperBound, halfWidth, flexibility, weight]
        let colors = [color, rootColor ?? color, tipColor ?? color]
        return scalars.allSatisfy(\.isFinite) && height.lowerBound > 0 && halfWidth > 0 && weight >= 0 && colors.allSatisfy { color in color.x.isFinite && color.y.isFinite && color.z.isFinite }
    }

    fileprivate func record(cumulativeWeight: Float) -> GroundCoverSpeciesRecord {
        GroundCoverSpeciesRecord(
            height: SIMD2(height.lowerBound, height.upperBound), halfWidth: halfWidth, flexibility: flexibility, tint: SIMD4(color, 1), root: rootColor.map { SIMD4($0, 1) } ?? .zero,
            tip: tipColor.map { SIMD4($0, 1) } ?? .zero, cumulativeWeight: cumulativeWeight)
    }
}

internal import Algorithms
public import EffectsLayout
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
        public var shades: simd_float4x3 = simd_float4x3(SIMD3(0.32, 0.36, 0.28), SIMD3(0.64, 0.68, 0.58), SIMD3(0.94, 0.96, 0.84), SIMD3(1.18, 1.14, 0.78))
        public var colorVariation: Float = 0.16
        public var lean: ClosedRange<Float> = 0.104...0.26
        public var droop: Float = 0.32
        public var mostDroop: Float = 0.28

        fileprivate var ink: simd_float4x3 {
            let shaded = simd_float3x3(diagonal: color) * shades
            return simd_float4x3(rootColor ?? shaded.columns.0, shaded.columns.1, shaded.columns.2, tipColor ?? shaded.columns.3)
        }

        fileprivate func reach(in wind: Float, distantWidth: Float) -> Float { height.upperBound * (1 + (1 + droop) * (abs(flexibility) * wind + lean.upperBound)) + halfWidth * max(1, distantWidth) }
    }

    public var species: [Species]
    public var patches: SIMD2<UInt32>
    public var worldBoundsXZ: SIMD4<Float>
    public var lodDistance: Float
    public var wind: SIMD3<Float> = .zero
    public var gusts: Gusts = Gusts()
    public var cover: Coverage = .whole
    public var bladesPerPatch: Int = shader_ground_cover.groupCapacity
    public var seed: UInt32 = 0
    public var clumpSize: Float = 0.4
    public var clustering: Float = 1
    public var swayFloor: Float = 0.4
    public var farThinning: Float = 0.875
    public var distantWidth: Float = 2.2
    public var terrainAlignment: Float = 0
    public var taper: SIMD2<Float> = SIMD2(0.76, 0.4)
    public var depthCompare: MTLCompareFunction = .lessEqual

    public func passes(
        terrain: any MTLTexture, density: any MTLTexture, clipFromWorld: simd_float4x4, camera: SIMD3<Float>, time: Double, into destination: any MTLTexture, depth: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let state = RenderState(depthStencil: try depthState(on: destination.device))
        let growth = try growth(clipFromWorld: clipFromWorld, camera: camera, time: time)
        let pixels = destination.width * destination.height
        let most = Int(shader_ground_cover.mostMegafragments) << 20
        let overdraw = Int(growth.record.blades) / max(1, Int(growth.record.rows))
        try RenderingError.require(pixels * max(1, overdraw) <= most, .capacity(pixels * max(1, overdraw), limit: most))
        let shares = min(Int(patches.y), max(1, pixels * overdraw / Self.fragmentsPerPass))
        return (0..<shares).map { share in
            let first = Int(patches.y) * share / shares
            let count = Int(patches.y) * (share + 1) / shares - first
            var record = growth.record
            record.corner.y += record.area.y * Float(first) / Float(patches.y)
            record.area.y *= Float(count) / Float(patches.y)
            record.patches.y = UInt32(count)
            let descriptor = MTL4RenderPassDescriptor.color(destination, load: .load)
            descriptor.depthAttachment.texture = depth
            descriptor.depthAttachment.loadAction = .load
            descriptor.depthAttachment.storeAction = .store
            let batch = shader_ground_cover.groupCapacity
            let blades = Pass.RenderCommand.mesh(
                .mesh("ground_cover", object: "ground_cover_cull", fragment: "ground_cover_ink", library: .bundle(EffectLibrary.bundle)),
                .threads(MTLSize(width: Int(patches.x), height: count, depth: 1)), meshThreads: MTLSize(width: bladesPerPatch, height: 1, depth: 1),
                objectThreads: MTLSize(width: batch / 4, height: 4, depth: 1), sharedBindings: Pass.bindings([terrain, density], buffers: [.value(record), .array(growth.species)]), state: state)
            return .render(descriptor: descriptor, label: "Ground cover") { blades }
        }
    }

    private static let fragmentsPerPass = 1 << 26

    private func depthState(on device: any MTLDevice) throws(RenderingError) -> any MTLDepthStencilState {
        let descriptor = MTLDepthStencilDescriptor()
        descriptor.depthCompareFunction = depthCompare
        descriptor.isDepthWriteEnabled = true
        return switch device.makeDepthStencilState(descriptor: descriptor) {
        case let state?: state
        case nil: throw .unavailable(.depthStencilState)
        }
    }

    private func growth(clipFromWorld: simd_float4x4, camera: SIMD3<Float>, time: Double) throws(RenderingError) -> (record: shader_ground_cover, species: [shader_ground_species]) {
        let weighted = species.filter { $0.weight > 0 }
        let weights = Array(weighted.map { Double($0.weight) }.reductions(0, +).dropFirst())
        let wavelength = gusts.wavelength ?? max(clumpSize, species.lazy.map(\.height.upperBound).max() ?? 0)
        let moment = time.truncatingRemainder(dividingBy: 1_024)
        let origin = (gusts.advection ?? SIMD2(wind.x, wind.z)) * Float(moment)
        let phase = gusts.evolution * Float(moment)
        let finite = [
            worldBoundsXZ.x, worldBoundsXZ.y, worldBoundsXZ.z, worldBoundsXZ.w, camera.x, camera.y, camera.z, lodDistance, wind.x, wind.y, wind.z, Float(moment), clumpSize, wavelength, origin.x,
            origin.y, phase, distantWidth
        ].allSatisfy(\.isFinite)
        let positive = [worldBoundsXZ.z, worldBoundsXZ.w, lodDistance, wavelength, distantWidth].allSatisfy { $0 > 0 } && clumpSize >= 0
        let shares = [swayFloor, farThinning, terrainAlignment, clustering, taper.x].allSatisfy { 0...1 ~= $0 } && 0...taper.x ~= taper.y
        let isPlanted =
            !weighted.isEmpty && species.allSatisfy(\.isValid) && patches.x > 0 && patches.y > 0 && UInt64(patches.x) * UInt64(patches.y) <= UInt64(shader_ground_cover.mostPatches)
            && 1...shader_ground_cover.groupCapacity ~= bladesPerPatch && !cover.readsPicture
        try RenderingError.require(finite && positive && shares && isPlanted, .parameters)
        let total = weights.last ?? 1
        let traits = zip(weighted, weights).map { item, cumulative in item.record(cumulativeWeight: Float(cumulative / total)) }
        let aspect = Double(worldBoundsXZ.w) * Double(patches.x) / (Double(worldBoundsXZ.z) * Double(patches.y))
        let rows = Int(min(Double(bladesPerPatch), max(1, (Double(bladesPerPatch) * aspect).squareRoot().rounded())))
        let record = shader_ground_cover(
            cover: cover.record(at: moment), clip: clipFromWorld, corner: SIMD2(worldBoundsXZ.x, worldBoundsXZ.y), area: SIMD2(worldBoundsXZ.z, worldBoundsXZ.w),
            eye: .init(x: camera.x, y: camera.y, z: camera.z), detail_distance: lodDistance, wind: wind, gust_origin: origin, patches: patches, blades: UInt32(bladesPerPatch),
            species: UInt32(traits.count), rows: UInt32(rows), seed: seed, clump: clumpSize, sway: swayFloor, thinning: farThinning, gust_wavelength: wavelength, gust_phase: phase,
            terrain_alignment: terrainAlignment, taper: taper, clustering: clustering, distant_width: distantWidth,
            reach: weighted.lazy.map { plant in plant.reach(in: simd_length(wind), distantWidth: distantWidth) }.max() ?? 0)
        return (record, traits)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GroundCover.Species {
    fileprivate var isValid: Bool {
        let scalars = [height.lowerBound, height.upperBound, halfWidth, flexibility, weight, colorVariation, lean.upperBound, droop, mostDroop]
        let colors = [color, rootColor ?? color, tipColor ?? color]
        return scalars.allSatisfy(\.isFinite) && height.lowerBound > 0 && halfWidth > 0 && [weight, lean.lowerBound, droop, mostDroop].allSatisfy { $0 >= 0 } && 0...1 ~= colorVariation
            && colors.allSatisfy { color in color.x.isFinite && color.y.isFinite && color.z.isFinite }
    }

    fileprivate func record(cumulativeWeight: Float) -> shader_ground_species {
        shader_ground_species(
            tint: SIMD4(color, 1), ink: ink, height: SIMD2(height.lowerBound, height.upperBound), lean: SIMD2(lean.lowerBound, lean.upperBound), droop: droop, most_droop: mostDroop,
            half_width: halfWidth, flexibility: flexibility, tint_spread: colorVariation, cumulative_weight: cumulativeWeight)
    }
}

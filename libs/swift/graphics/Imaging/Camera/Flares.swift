internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ImageFlare: Equatable, Ranged, RecordGroup, Sendable {
    @Init(label: "_") public var flare: imaging_flare = .init()
    public var lamps: [imaging_lamp] = []
    public var elements: [imaging_flare_element] = []
    public var glass: imaging_lens_prescription = .init()
    public var ghosts: imaging_ghost_copies = .init()
    public var shafts: imaging_shafts = .init()
    public var threshold: Float = 0
    public var knee: Float = 0

    @unsafe public init(_ look: imaging_flare_scene) {
        unsafe self.init(look.flare)
        unsafe lamps = listed(look.lamps.first, look.lamps.count)
        let scale = unsafe look.size
        let count = unsafe look.elements.first == nil ? 0 : Int(look.elements.count)
        unsafe elements = UnsafeBufferPointer(start: look.elements.first, count: count).map { element in element.scaled(by: scale) }
        unsafe (glass, ghosts, shafts, threshold, knee) = (look.glass, look.ghosts, look.shafts, look.threshold, look.knee)
    }

    public var readsTextures: Bool { max(glass.count, ghosts.count) > 0 || max(shafts.light.x, shafts.light.y, shafts.light.z, shafts.shade) > 0 }

    public mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&flare)
        holder.hold(&lamps)
        holder.hold(&elements)
        holder.hold(&glass)
        holder.hold(&ghosts)
        holder.hold(&shafts)
    }

    public func plan(
        in scene: (any MTLTexture)? = nil, from coverage: (any MTLTexture)? = nil, casting source: (any MTLTexture)? = nil, behind depth: (any MTLTexture)? = nil,
        through opening: (any MTLTexture)? = nil, over before: (any MTLTexture)? = nil, scale: Float = 1, into light: any MTLTexture
    ) -> Pass.Plan {
        let read: [imaging_flare_role: (any MTLTexture)?] = [.scene: scene, .source: source, .depth: depth, .aperture: opening, .before: before, .coverage: coverage]
        return plan(reading: read.resources, scale: scale, writing: [.light: .texture(light)])
    }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_flare_role: Pass.Plan.Resource?], scale: Float = 1, halved halvings: Int = 0, from origin: shading_kernel_origin = .init(),
        in whole: shading_kernel_origin = .init(), writing: [imaging_flare_role: Pass.Plan.Resource] = [:], making: Set<imaging_flare_role> = []
    ) -> Pass.Plan {
        Pass.Plan(size: size, reading: reading, writing: writing, making: making, library: .imaging) { request, storage, bytes, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                elements.withUnsafeBufferPointer { elements in
                    var scene = unsafe imaging_flare_scene(
                        flare: flare, lamps: .init(first: lamps.baseAddress, count: UInt32(clamping: lamps.count), offset: 0),
                        elements: .init(first: elements.baseAddress, count: UInt32(clamping: elements.count), offset: 0), glass: glass, ghosts: ghosts, shafts: shafts, size: scale,
                        threshold: threshold, knee: knee, halvings: UInt32(clamping: halvings), origin: origin, whole: whole)
                    return unsafe imaging_flare_plan(&scene, request, storage, bytes, refusal)
                }
            }
        }
    }
}

extension ImageFlare {
    public static let classic = unsafe Self(.classic)
    public static let anamorphic = unsafe Self(.anamorphic)
    public static let phone = unsafe Self(.phone)
    public static let threeBlades = unsafe Self(.threeBlades)
    public static let mirrorRings = unsafe Self(.mirrorRings)
    public static let mirrorHexagons = unsafe Self(.mirrorHexagons)
    public static let roundGhosts = unsafe Self(.roundGhosts)
    public static let doubleGauss = unsafe Self(.doubleGauss)
    public static let triplet = unsafe Self(.triplet)
    public static let anamorphicLens = unsafe Self(.anamorphicLens)
    public static let beams = unsafe Self(.beams)
    public static let images = unsafe Self(.images)
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_flare_element {
    public init(_ shape: imaging_flare_shape, size: Float, light: SIMD3<Float> = .one) {
        self.init()
        (self.shape, self.size, self.light) = (shape, size, .init(light))
        (copies, first, last, spacing, answer) = (1, 1, 1, 1, .steady)
    }

    public init(_ shape: imaging_flare_shape, size: Float, light: SIMD3<Float> = .one, colors: [SIMD3<Float>]) throws(RenderingError) {
        self.init(shape, size: size, light: light)
        color_count = try unsafe RecordLayout.copying(colors.map { packed_float3($0) }.span, into: &self.colors)
    }
}

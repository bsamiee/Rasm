public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageFlare: Equatable, Sendable {
    public var flare: imaging_flare
    public var lamps: [imaging_lamp] = []
    public var elements: [imaging_flare_element] = []
    public var glass = Lens_prescription()
    public var ghosts = imaging_ghost_copies()
    public var shafts = imaging_shafts()
    public var threshold: Float = 0
    public var knee: Float = 0

    public init(_ flare: imaging_flare = .init()) { self.flare = flare }

    @safe public init(_ look: imaging_flare_scene) {
        unsafe self.init(look.flare)
        unsafe elements = Array(UnsafeBufferPointer(start: look.elements.first, count: Int(look.elements.count)))
        unsafe (glass, ghosts, shafts, threshold, knee) = (look.glass, look.ghosts, look.shafts, look.threshold, look.knee)
    }

    public var refusals: [RenderingError.Refusal] { flare.refusals + glass.refusals + ghosts.refusals + shafts.refusals + lamps.flatMap(\.refusals) + elements.flatMap(\.refusals) }

    public var held: Self {
        var held = self
        (held.flare, held.glass, held.ghosts, held.shafts) = (flare.held, glass.held, ghosts.held, shafts.held)
        (held.lamps, held.elements) = (lamps.map(\.held), elements.map(\.held))
        return held
    }

    public var readsTextures: Bool { glass.count > 0 || ghosts.count > 0 || max(shafts.light.x, shafts.light.y, shafts.light.z, shafts.shade) > 0 }

    public static func == (left: Self, right: Self) -> Bool {
        let rows = left.lamps.elementsEqual(right.lamps, by: identical) && left.elements.elementsEqual(right.elements, by: identical)
        return rows && (left.threshold, left.knee) == (right.threshold, right.knee) && identical(left.flare, right.flare) && identical(left.glass, right.glass) && identical(left.ghosts, right.ghosts)
            && identical(left.shafts, right.shafts)
    }

    public func plan(
        in scene: (any MTLTexture)? = nil, from coverage: (any MTLTexture)? = nil, casting source: (any MTLTexture)? = nil, behind depth: (any MTLTexture)? = nil,
        through opening: (any MTLTexture)? = nil, over before: (any MTLTexture)? = nil, halved halvings: Int = 0, from origin: metal_grid_origin = .init(), in whole: metal_grid_origin = .init(),
        into light: any MTLTexture
    ) -> Pass.Plan {
        let reading: [imaging_flare_role: Pass.Plan.Resource?] = [
            .scene: scene.map { .texture($0) }, .source: source.map { .texture($0) }, .depth: depth.map { .texture($0) }, .aperture: opening.map { .texture($0) }, .before: before.map { .texture($0) },
            .coverage: coverage.map { .texture($0) }
        ]
        return Pass.Plan(reading: reading, writing: [.light: .texture(light)], library: .imaging) { request, storage, size, refusal in
            unsafe lamps.withUnsafeBufferPointer { lamps in
                unsafe elements.withUnsafeBufferPointer { elements in
                    let scene = unsafe imaging_flare_scene(
                        flare: flare, lamps: .init(first: lamps.baseAddress, count: UInt32(clamping: lamps.count), offset: 0),
                        elements: .init(first: elements.baseAddress, count: UInt32(clamping: elements.count), offset: 0), glass: glass, ghosts: ghosts, shafts: shafts, size: 1, threshold: threshold,
                        knee: knee, halvings: UInt32(clamping: halvings), origin: origin, whole: whole)
                    return unsafe withUnsafePointer(to: scene) { scene in unsafe imaging_flare_plan(scene, request, storage, size, refusal) }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    public static let beams = unsafe Self(.beams)
    public static let images = unsafe Self(.images)
}

extension imaging_flare_element {
    public init(_ shape: imaging_flare_shape, size: Float, light: SIMD3<Float> = .one, colors: [SIMD3<Float>] = []) {
        self.init()
        (self.shape, self.size, self.light) = (shape, size, .init(light))
        (copies, first, last, spacing, answer) = (1, 1, 1, 1, .steady)
        color_count = UInt32(min(colors.count, Int(imaging_flare_color_limit)))
        withUnsafeMutableBytes(of: &self.colors) { held in
            colors.map { color in packed_float3(color) }.withUnsafeBytes { stated in unsafe held.copyMemory(from: UnsafeRawBufferPointer(rebasing: stated.prefix(held.count))) }
        }
    }
}

internal import Encoding
public import ImagingLayout
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable public struct ImageFlare: Equatable, Ranged, RecordGroup, Sendable {
    public var flare: imaging_flare = .init()
    public var lamps: [imaging_lamp] = []
    public var elements: [imaging_flare_element] = []
    public var glass = imaging_lens_prescription()
    public var ghosts = imaging_ghost_copies()
    public var shafts = imaging_shafts()
    public var threshold: Float = 0
    public var knee: Float = 0

    public init(_ flare: imaging_flare = .init()) { self.flare = flare }

    @safe public init(_ look: imaging_flare_scene) {
        @unsafe func rows<Row>(_ first: UnsafePointer<Row>?, _ count: UInt32) -> [Row] { unsafe Array(UnsafeBufferPointer(start: first, count: first == nil ? 0 : Int(count))) }
        unsafe self.init(look.flare)
        unsafe lamps = rows(look.lamps.first, look.lamps.count)
        let scale = unsafe look.size
        unsafe elements = rows(look.elements.first, look.elements.count).map { element in element.scaled(by: scale) }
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

    public static func == (left: Self, right: Self) -> Bool {
        let rows = left.lamps.elementsEqual(right.lamps, by: identical) && left.elements.elementsEqual(right.elements, by: identical)
        return rows && (left.threshold, left.knee) == (right.threshold, right.knee) && identical(left.flare, right.flare) && identical(left.glass, right.glass) && identical(left.ghosts, right.ghosts)
            && identical(left.shafts, right.shafts)
    }

    public func plan(
        in scene: (any MTLTexture)? = nil, from coverage: (any MTLTexture)? = nil, casting source: (any MTLTexture)? = nil, behind depth: (any MTLTexture)? = nil,
        through opening: (any MTLTexture)? = nil, over before: (any MTLTexture)? = nil, into light: any MTLTexture
    ) -> Pass.Plan {
        let read: [imaging_flare_role: (any MTLTexture)?] = [.scene: scene, .source: source, .depth: depth, .aperture: opening, .before: before, .coverage: coverage]
        return plan(reading: read.mapValues { held in held.map { texture in .texture(texture) } }, writing: [.light: .texture(light)])
    }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_flare_role: Pass.Plan.Resource?], halved halvings: Int = 0, from origin: shading_kernel_origin = .init(), in whole: shading_kernel_origin = .init(),
        writing: [imaging_flare_role: Pass.Plan.Resource] = [:], making: Set<imaging_flare_role> = []
    ) -> Pass.Plan {
        Pass.Plan(size: size, reading: reading, writing: writing, making: making, library: .imaging) { request, storage, size, refusal in
            lamps.withUnsafeBufferPointer { lamps in
                elements.withUnsafeBufferPointer { elements in
                    let scene = unsafe imaging_flare_scene(
                        flare: flare, lamps: .init(first: lamps.baseAddress, count: UInt32(clamping: lamps.count), offset: 0),
                        elements: .init(first: elements.baseAddress, count: UInt32(clamping: elements.count), offset: 0), glass: glass, ghosts: ghosts, shafts: shafts, size: 1, threshold: threshold,
                        knee: knee, halvings: UInt32(clamping: halvings), origin: origin, whole: whole)
                    return withUnsafePointer(to: scene) { scene in unsafe imaging_flare_plan(scene, request, storage, size, refusal) }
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
    public init(_ shape: imaging_flare_shape, size: Float, light: SIMD3<Float> = .one, colors: [SIMD3<Float>] = []) {
        self.init()
        (self.shape, self.size, self.light) = (shape, size, .init(light))
        (copies, first, last, spacing, answer) = (1, 1, 1, 1, .steady)
        color_count = UInt32(min(colors.count, Int(imaging_flare_color_limit)))
        withUnsafeMutableBytes(of: &self.colors) { held in
            colors.map { color in packed_float3(color) }.withUnsafeBytes { stated in unsafe held.copyMemory(from: UnsafeRawBufferPointer(rebasing: stated.prefix(held.count))) }
        }
    }

    package func scaled(by unit: Float) -> Self {
        var scaled = self
        (scaled.size, scaled.width, scaled.softness, scaled.pitch) = (unit * size, unit * width, unit * softness, unit * pitch)
        scaled.offset *= unit
        return scaled
    }
}

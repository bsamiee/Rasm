internal import Algorithms
public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageFlare: Equatable, Sendable {
    fileprivate struct Parts: Sendable {
        var glass = Lens_prescription()
        var ghosts = imaging_ghost_copies()
        var shafts = imaging_shafts()
    }

    public var flare: imaging_flare
    public var lamps: [imaging_lamp] = []
    public var elements: [imaging_flare_element] = []
    public var colors: [imaging_flare_color] = []
    public var glass: Lens_prescription? = nil
    public var ghosts: imaging_ghost_copies? = nil
    public var shafts: imaging_shafts? = nil

    public init(_ flare: imaging_flare = .init()) { self.flare = flare }

    @safe public init(_ look: imaging_flare_scene) {
        unsafe self.init(look.flare)
        unsafe elements = Array(UnsafeBufferPointer(start: look.elements.first, count: Int(look.elements.count)))
        unsafe colors = Array(UnsafeBufferPointer(start: look.colors.first, count: Int(look.colors.count)))
        unsafe (glass, ghosts, shafts) = (look.glass?.pointee, look.ghosts?.pointee, look.shafts?.pointee)
    }

    public static func == (left: Self, right: Self) -> Bool {
        let rows = left.lamps.elementsEqual(right.lamps, by: identical) && left.elements.elementsEqual(right.elements, by: identical) && left.colors.elementsEqual(right.colors, by: identical)
        let glass = [left.glass].compacted().elementsEqual([right.glass].compacted(), by: identical)
        let ghosts = [left.ghosts].compacted().elementsEqual([right.ghosts].compacted(), by: identical)
        let shafts = [left.shafts].compacted().elementsEqual([right.shafts].compacted(), by: identical)
        return identical(left.flare, right.flare) && rows && glass && ghosts && shafts
    }

    public func plan(
        in scene: (any MTLTexture)? = nil, casting source: (any MTLTexture)? = nil, behind depth: (any MTLTexture)? = nil, through opening: (any MTLTexture)? = nil,
        over before: (any MTLTexture)? = nil, into light: any MTLTexture
    ) -> Pass.Plan {
        let reading: [imaging_flare_role: Pass.Plan.Resource?] = [
            .scene: scene.map { .texture($0) }, .source: source.map { .texture($0) }, .depth: depth.map { .texture($0) }, .aperture: opening.map { .texture($0) },
            .before: before.map { .texture($0) }
        ]
        let parts = Parts(glass: glass ?? .init(), ghosts: ghosts ?? .init(), shafts: shafts ?? .init())
        return Pass.Plan(reading: reading, writing: [.light: .texture(light)], library: .imaging) { request, storage, size, refusal in
            unsafe lamps.withUnsafeBufferPointer { lamps in
                unsafe elements.withUnsafeBufferPointer { elements in
                    unsafe colors.withUnsafeBufferPointer { colors in
                        unsafe withUnsafePointer(to: parts) { parts in
                            let scene = unsafe imaging_flare_scene(
                                flare: flare, lamps: .init(first: lamps.baseAddress, count: UInt32(clamping: lamps.count), offset: 0),
                                elements: .init(first: elements.baseAddress, count: UInt32(clamping: elements.count), offset: 0),
                                colors: .init(first: colors.baseAddress, count: UInt32(clamping: colors.count), offset: 0), glass: glass.flatMap { _ in unsafe parts.pointer(to: \.glass) },
                                ghosts: ghosts.flatMap { _ in unsafe parts.pointer(to: \.ghosts) }, shafts: shafts.flatMap { _ in unsafe parts.pointer(to: \.shafts) })
                            return unsafe withUnsafePointer(to: scene) { scene in unsafe imaging_flare_plan(scene, request, storage, size, refusal) }
                        }
                    }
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
}

extension imaging_flare_element {
    public init(_ shape: imaging_flare_shape, size: Float, light: SIMD3<Float> = .one, colors: Range<Int> = 0..<0) {
        self.init()
        (self.shape, self.size, self.light) = (shape, size, .init(light))
        (copies, first, last, spacing) = (1, 1, 1, 1)
        self.colors = imaging_flare_ramp(first: UInt32(colors.lowerBound), count: UInt32(colors.count), offset: 0)
    }
}

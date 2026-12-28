public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageFlare: Sendable {
    fileprivate struct Parts: Sendable {
        var glass = Lens_prescription()
        var ghosts = imaging_ghost_copies()
        var shafts = imaging_shafts()
    }

    public var flare: imaging_flare
    public var lamps: [imaging_lamp] = []
    public var elements: [imaging_flare_element] = []
    public var colors: [SIMD4<Float>] = []
    public var glass: Lens_prescription? = nil
    public var ghosts: imaging_ghost_copies? = nil
    public var shafts: imaging_shafts? = nil

    public init(_ flare: imaging_flare = .init()) { self.flare = flare }

    public func plan(
        in scene: (any MTLTexture)? = nil, casting source: (any MTLTexture)? = nil, behind depth: (any MTLTexture)? = nil, through opening: (any MTLTexture)? = nil,
        over before: (any MTLTexture)? = nil, into light: any MTLTexture
    ) -> Pass.Plan {
        let reading: [imaging_flare_role: Pass.Plan.Resource?] = [
            .scene: scene.map { .texture($0) }, .source: source.map { .texture($0) }, .depth: depth.map { .texture($0) }, .aperture: opening.map { .texture($0) },
            .before: before.map { .texture($0) }
        ]
        let parts = Parts(glass: glass ?? .init(), ghosts: ghosts ?? .init(), shafts: shafts ?? .init())
        var flare = flare
        flare.elements = UInt32(clamping: elements.count)
        return Pass.Plan(reading: reading, writing: [.light: .texture(light)], library: .imaging) { [flare, self] request, storage, size, refusal in
            unsafe lamps.withUnsafeBufferPointer { lamps in
                unsafe elements.withUnsafeBufferPointer { elements in
                    unsafe colors.withUnsafeBufferPointer { colors in
                        unsafe withUnsafePointer(to: parts) { parts in
                            let scene = unsafe imaging_flare_scene(
                                flare: flare, lamps: lamps.baseAddress, elements: elements.baseAddress, colors: colors.baseAddress, glass: glass.flatMap { _ in unsafe parts.pointer(to: \.glass) },
                                ghosts: ghosts.flatMap { _ in unsafe parts.pointer(to: \.ghosts) }, shafts: shafts.flatMap { _ in unsafe parts.pointer(to: \.shafts) },
                                lamp_count: UInt32(clamping: lamps.count), color_count: UInt32(clamping: colors.count))
                            return unsafe withUnsafePointer(to: scene) { scene in unsafe imaging_flare_plan(scene, request, storage, size, refusal) }
                        }
                    }
                }
            }
        }
    }
}

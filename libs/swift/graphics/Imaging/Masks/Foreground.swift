public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ForegroundWindows: Sendable {
    private struct Frame: Sendable {
        var time: Double?
        var current = 0
        var gathered = false
    }

    private let frame = Mutex(Frame())
    private let light: any MTLTexture
    private let mask: any MTLTexture
    private let front: any MTLTexture
    private let back: any MTLTexture
    private let coverage: [any MTLTexture]
    private let size: SIMD2<Int>
    private let halvings: Int

    public init(size: SIMD2<Int>, halved halvings: Int, keepingCoverage: Bool, make: (SIMD2<Int>, MTLPixelFormat) throws(RenderingError) -> any MTLTexture) throws(RenderingError) {
        try RenderingError.require(size.min() > 0 && (1..<Int.bitWidth - 1).contains(halvings), .parameters)
        (self.size, self.halvings) = (size, halvings)
        let small = (size &+ ((1 << halvings) - 1)) &>> SIMD2(repeating: halvings)
        light = try make(small, .rgba32Float)
        mask = try make(small, .r16Float)
        front = try make(small, .rgba32Float)
        back = try make(small, .rgba32Float)
        coverage = try keepingCoverage ? [make(size, .r16Float), make(size, .r16Float)] : []
    }

    public func gather(
        _ foreground: imaging_foreground, of picture: any MTLTexture, matte: any MTLTexture, over window: PictureWindows.Window, at time: Double = 0,
        moved motion: (picture: any MTLTexture, field: shading_motion_field)? = nil, into graph: inout PassGraph
    ) throws(RenderingError) {
        let held = frame.withLock(\.self)
        let elapsed = held.time.map { time - $0 } ?? 0
        var settings = foreground
        (settings.whole, settings.origin, settings.halvings) = (shading_kernel_origin(size), window.origin, UInt32(halvings))
        (settings.interval, settings.motion) = (Float(max(elapsed, 0)), motion?.field ?? .init())
        let before: Pass.Plan.Resource? = coverage.isEmpty || elapsed <= 0 ? nil : .texture(coverage[held.current])
        let read: [imaging_foreground_role: Pass.Plan.Resource?] = [.picture: .texture(picture), .matte: .texture(matte), .previous: before, .motion: motion.map { .texture($0.picture) }]
        let small = window.halved(halvings)
        let gathered = try graph.encode(settings.plan(size: window.size, reading: read, making: coverage.isEmpty ? [.light, .mask] : [.light, .mask, .coverage]))
        func copy(_ role: imaging_foreground_role, over part: PictureWindows.Window, to target: any MTLTexture) throws(RenderingError) {
            switch gathered[role]?.texture {
            case let texture?: try graph.encode(.copy(from: texture, region: part.shown, to: target, at: part.place))
            case nil: throw .unmet(.requiredInput)
            }
        }
        try copy(.light, over: small, to: light)
        try copy(.mask, over: small, to: mask)
        switch coverage.isEmpty {
        case true: ()
        case false: try copy(.coverage, over: window, to: coverage[1 - held.current])
        }
        graph.onSubmission(of: self) { [self] in frame.withLock { $0.gathered = true } }
    }

    private static func descriptor(for picture: any MTLTexture) -> MTLTextureDescriptor {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: picture.width, height: picture.height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .shaderRead
        return descriptor
    }

    public func draw(
        _ foreground: imaging_foreground, of picture: any MTLTexture, matte: any MTLTexture, before scene: (any MTLTexture)?, from origin: shading_kernel_origin, at time: Double = 0,
        to output: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let held = frame.withLock(\.self)
        var settings = foreground
        (settings.whole, settings.halvings) = (shading_kernel_origin(size), UInt32(halvings))
        let current = held.gathered ? 1 - held.current : held.current
        switch held.gathered {
        case false: ()
        case true:
            settings.origin = .init()
            try graph.encode(settings.plan(size: size, reading: [.light: .texture(light), .mask: .texture(mask)], writing: [.front: .texture(front), .back: .texture(back)]))
            graph.onSubmission(of: self) { [self] in frame.withLock { $0 = Frame(time: time, current: current) } }
        }
        settings.origin = origin
        let covered = try coverage.isEmpty ? nil : graph.texture(Self.descriptor(for: picture))
        switch covered {
        case nil: ()
        case let covered?:
            let area = MTLRegionMake2D(Int(origin.x), Int(origin.y), picture.width, picture.height)
            try graph.encode(.copy(from: coverage[current], region: area, to: covered))
        }
        let read: [imaging_foreground_role: Pass.Plan.Resource?] = [
            .picture: .texture(picture), .matte: .texture(matte), .scene: scene.map { .texture($0) }, .front: .texture(front), .back: .texture(back), .coverage: covered.map { .texture($0) }
        ]
        let role: imaging_foreground_role = scene == nil ? .cutout : .composed
        try graph.encode(settings.plan(size: SIMD2(picture.width, picture.height), reading: read, writing: [role: .texture(output)]))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_foreground {
    public func reach(size: SIMD2<Int>, halved halvings: Int, gathering: Bool, beforeScene: Bool, keepingCoverage: Bool) throws(RenderingError) -> PictureWindows.Reach {
        var settings = self
        (settings.whole, settings.halvings) = (shading_kernel_origin(size), UInt32(clamping: halvings))
        let parts: [imaging_foreground_role] = [.picture, .matte]
        let held: [imaging_foreground_role] = [.front, .back] + (keepingCoverage ? [.coverage] : []) + (beforeScene ? [.scene] : [])
        let made: Set<imaging_foreground_role> = gathering ? [.light, .mask] : [beforeScene ? .composed : .cutout]
        return try settings.plan(size: size, reading: .expected(gathering || halvings == 0 ? parts + (beforeScene && !gathering ? [.scene] : []) : parts + held), making: made).reach
    }

    public func plan(
        of picture: any MTLTexture, matte: any MTLTexture, before scene: (any MTLTexture)? = nil, relit parts: (cutout: any MTLTexture, backdrop: any MTLTexture)? = nil,
        moved motion: (picture: any MTLTexture, field: shading_motion_field)? = nil, interval: Float = 0, into results: [imaging_foreground_role: any MTLTexture], on stream: Pass.Plan.Stream? = nil,
        step: Int? = nil
    ) -> Pass.Plan {
        let reading: [imaging_foreground_role: (any MTLTexture)?] = [.picture: picture, .matte: matte, .scene: scene, .cutout: parts?.cutout, .backdrop: parts?.backdrop, .motion: motion?.picture]
        var record = self
        (record.motion, record.interval) = (motion?.field ?? shading_motion_field(), interval)
        return record.plan(size: SIMD2(picture.width, picture.height), reading: reading.mapValues { texture in texture.map { .texture($0) } },
            writing: results.mapValues { texture in .texture(texture) }, on: stream, step: step)
    }

    public func plan(
        size: SIMD2<Int>, reading: [imaging_foreground_role: Pass.Plan.Resource?], writing: [imaging_foreground_role: Pass.Plan.Resource] = [:],
        making: Set<imaging_foreground_role> = [], on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan {
        Pass.Plan(unsafe imaging_foreground_plan, self, size: size, reading: reading, writing: writing, making: making, stream: stream, step: step, library: .imaging)
    }
}

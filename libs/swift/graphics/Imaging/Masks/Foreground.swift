public import ImagingLayout
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ForegroundWindows: Sendable {
    private struct Frame: Sendable {
        var time: Double?
        var coverage: (previous: any MTLTexture, next: any MTLTexture)?
        var revision: UInt64?
        var gathering: Double?
    }

    fileprivate static let mostHalvings = Int.bitWidth - 1 - Int(shading_grid_longest_side).leadingZeroBitCount
    private static let color = MTLPixelFormat.rgba32Float
    private static let matte = MTLPixelFormat.r16Float

    static var bytesPerPixel: Int { 3 * color.layout.block.bytes + matte.layout.block.bytes }

    private let frame: Mutex<Frame>
    private let light: any MTLTexture
    private let mask: any MTLTexture
    private let front: any MTLTexture
    private let back: any MTLTexture
    private let size: SIMD2<Int>
    private let halvings: Int

    public init(size: SIMD2<Int>, halved halvings: Int, keepingCoverage: Bool, make: (SIMD2<Int>, MTLPixelFormat) throws(RenderingError) -> any MTLTexture) throws(RenderingError) {
        try RenderingError.require(size.min() > 0 && (1...Self.mostHalvings).contains(halvings), .parameters)
        (self.size, self.halvings) = (size, halvings)
        let small = (size &+ ((1 << halvings) - 1)) &>> SIMD2(repeating: halvings)
        light = try make(small, Self.color)
        mask = try make(small, Self.matte)
        front = try make(small, Self.color)
        back = try make(small, Self.color)
        frame = try Mutex(Frame(coverage: keepingCoverage ? (make(size, Self.matte), make(size, Self.matte)) : nil))
    }

    public func gather(
        _ foreground: imaging_foreground, of picture: any MTLTexture, matte: any MTLTexture, over window: PictureWindows.Window, at time: Double = 0,
        moved motion: (picture: any MTLTexture, field: shading_motion_field)? = nil, into graph: inout PassGraph
    ) throws(RenderingError) {
        let held = frame.withLock(\.self)
        try RenderingError.require(!graph.isPrepared(self) && time.isFinite, .parameters)
        let revision = graph.historyRevision
        let elapsed = held.revision == revision ? held.time.map { previous in time - previous } ?? 0 : 0
        var settings = foreground
        (settings.whole, settings.origin, settings.halvings) = (shading_kernel_origin(size), window.origin, UInt32(halvings))
        (settings.interval, settings.motion) = (Float(max(elapsed, 0)), motion?.field ?? .init())
        let small = window.halved(halvings)
        let copies: [(imaging_foreground_role, PictureWindows.Window, any MTLTexture)] =
            [(.light, small, light), (.mask, small, mask)] + (held.coverage.map { pair in [(.coverage, window, pair.next)] } ?? [])
        let gathered = try graph.encode(
            Pass.Plan(
                unsafe imaging_foreground_plan, settings, size: window.size,
                sampling: [imaging_foreground_role.picture: picture, .matte: matte, .previous: elapsed > 0 ? held.coverage?.previous : nil, .motion: motion?.picture], writing: [:],
                making: Set(copies.map(\.0))))
        try graph.encode(
            copies.map { role, part, target throws(RenderingError) -> Pass in
                switch gathered[role]?.texture {
                case let texture?: .copy(from: texture, region: part.shown, to: target, at: part.place)
                case nil: throw .unmet(.requiredInput)
                }
            })
        graph.onSubmission(of: light) { [self] in
            frame.withLock { frame in frame = Frame(time: held.revision == revision ? held.time : nil, coverage: held.coverage, revision: revision, gathering: time) }
        }
    }

    public func draw(
        _ foreground: imaging_foreground, of picture: any MTLTexture, matte: any MTLTexture, before scene: (any MTLTexture)?, from origin: shading_kernel_origin, at time: Double = 0,
        to output: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let held = frame.withLock(\.self)
        var settings = foreground
        (settings.whole, settings.halvings) = (shading_kernel_origin(size), UInt32(halvings))
        try RenderingError.require(!graph.isPrepared(light) && held.revision == graph.historyRevision && (held.gathering ?? held.time) == time, .requiredInput)
        let pending = held.gathering.map { time in Frame(time: time, coverage: held.coverage.map { pair in (pair.next, pair.previous) }, revision: held.revision) }
        let current =
            try pending.map { next throws(RenderingError) in
                settings.origin = .init()
                try graph.prepare(self, onSubmission: { [self] in frame.withLock { frame in frame = next } }) { graph throws(RenderingError) -> Void in
                    try graph.encode(
                        Pass.Plan(unsafe imaging_foreground_plan, settings, size: size, sampling: [imaging_foreground_role.light: light, .mask: mask], writing: [.front: front, .back: back]))
                }
                return next
            } ?? held
        settings.origin = origin
        let role: imaging_foreground_role = scene == nil ? .cutout : .composed
        try graph.encode(
            Pass.Plan(
                unsafe imaging_foreground_plan, settings, size: picture.extent,
                sampling: [imaging_foreground_role.picture: picture, .matte: matte, .scene: scene, .front: front, .back: back, .coverage: current.coverage?.previous], writing: [role: output]))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_foreground {
    public func reach(size: SIMD2<Int>, halved halvings: Int, gathering: Bool, beforeScene: Bool, keepingCoverage: Bool) throws(RenderingError) -> PictureWindows.Reach {
        var settings = self
        try RenderingError.require((0...ForegroundWindows.mostHalvings).contains(halvings), .parameters)
        (settings.whole, settings.halvings) = (shading_kernel_origin(size), UInt32(halvings))
        let resumed: [imaging_foreground_role] = !gathering && settings.halvings > 0 ? [.front, .back] + (keepingCoverage ? [.coverage] : []) : []
        let reading: [imaging_foreground_role] = [.picture, .matte] + (!gathering && beforeScene ? [.scene] : []) + resumed
        return try settings.plan(size: size, reading: .expected(reading), making: gathering ? [.light, .mask] : [beforeScene ? .composed : .cutout]).reach
    }

    public func plan(
        of picture: any MTLTexture, matte: any MTLTexture, before scene: (any MTLTexture)? = nil, relit parts: (cutout: any MTLTexture, backdrop: any MTLTexture)? = nil,
        moved motion: (picture: any MTLTexture, field: shading_motion_field)? = nil, interval: Float = 0, into results: [imaging_foreground_role: any MTLTexture], on stream: Pass.Plan.Stream? = nil,
        step: Int? = nil
    ) -> Pass.Plan {
        var record = self
        (record.motion, record.interval) = (motion?.field ?? shading_motion_field(), interval)
        return Pass.Plan(
            unsafe imaging_foreground_plan, record, size: picture.extent,
            sampling: [imaging_foreground_role.picture: picture, .matte: matte, .scene: scene, .cutout: parts?.cutout, .backdrop: parts?.backdrop, .motion: motion?.picture], writing: results,
            stream: stream, step: step)
    }

    public func plan(
        size: SIMD2<Int>, reading: [imaging_foreground_role: Pass.Plan.Resource?], writing: [imaging_foreground_role: Pass.Plan.Resource] = [:], making: Set<imaging_foreground_role> = [],
        on stream: Pass.Plan.Stream? = nil, step: Int? = nil
    ) -> Pass.Plan { Pass.Plan(unsafe imaging_foreground_plan, self, size: size, reading: reading, writing: writing, making: making, stream: stream, step: step, library: .imaging) }
}

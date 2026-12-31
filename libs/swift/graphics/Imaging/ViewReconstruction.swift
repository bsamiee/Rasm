internal import Algorithms
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import ReconstructionLayout
public import Rendering
public import ShadingLayout
internal import Synchronization
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RenderedFrame: Sendable {
    public var color: any MTLTexture
    public var depth: any MTLTexture
    public var motion: any MTLTexture
    @Init(label: "from") public var camera: Camera
    @Init(label: "at") public var time: Double
    public var jitter: SIMD2<Float> = .zero
    public var motionScale: SIMD2<Float> = SIMD2(repeating: 1)

    fileprivate var flatView: shading_camera_view {
        get throws(RenderingError) {
            var view = try camera.flatView(of: motion)
            view.jitter = jitter
            return view
        }
    }
}

public final class TemporalUpscaler: Sendable {
    public enum Exposure: Sendable {
        case automatic
        case texture(any MTLTexture)

        fileprivate var texture: (any MTLTexture)? {
            switch self {
            case .automatic: nil
            case .texture(let texture): texture
            }
        }
    }

    @MemberwiseInit(.public) public struct Frame: Sendable {
        @Init(label: "_") public let rendered: RenderedFrame
        @Init(label: "into") public let output: any MTLTexture
        public var previousTime: Double? = nil
        public var motionIncludesJitter: Bool = false
        public var reactiveMask: (any MTLTexture)? = nil
        public var exposure: Exposure? = nil
        public var preExposure: Float = 1
        public var inputRegion: MTLRegion? = nil
    }

    fileprivate let stream = FrameStream()

    public init() {}

    public func reset() { stream.reset(.enlargement) }
}

extension TemporalUpscaler {
    public func passes(_ frame: Frame, after previous: Camera? = nil, identifiers: (any MTLTexture)? = nil, moved objects: [reconstruction_object_motion] = []) throws(RenderingError) -> [Pass] {
        let rendered = frame.rendered
        try RenderingError.require(!frame.motionIncludesJitter && rendered.motionScale == .one, .parameters)
        let view = try reconstruction_frame_motion(rendered.camera, after: previous, covering: rendered.motion, jitter: rendered.jitter)
        let results: [reconstruction_history_role: (any MTLTexture)?] = [.motion: rendered.motion, .reactive: frame.reactiveMask]
        let moved = try reconstruction_frame_history.live.plan(seeing: view, reading: [.depth: rendered.depth, .identifiers: identifiers], moved: objects, writing: results.compactMapValues(\.self))
        return [.plan(moved), .upscale(frame, using: self)]
    }
}

public final class TemporalDenoiser: Sendable {
    @MemberwiseInit(.public) public struct Frame: Sendable {
        @Init(label: "_") public let rendered: RenderedFrame
        public let diffuseAlbedo: any MTLTexture
        public let specularAlbedo: any MTLTexture
        public let normal: any MTLTexture
        public let roughness: any MTLTexture
        @Init(label: "into") public let output: any MTLTexture
        public var previousTime: Double? = nil
        public var specularHitDistance: (any MTLTexture)? = nil
        public var denoiseStrengthMask: (any MTLTexture)? = nil
        public var transparencyOverlay: (any MTLTexture)? = nil
        public var reactiveMask: (any MTLTexture)? = nil
        public var exposure: TemporalUpscaler.Exposure? = nil
        public var preExposure: Float = 1
    }

    fileprivate let stream = FrameStream()

    public init() {}

    public func reset() { stream.reset(.enlargement) }
}

public final class FrameInterpolator: Sendable {
    public enum Scaler: Sendable {
        case upscaler(TemporalUpscaler)
        case denoiser(TemporalDenoiser)

        fileprivate var stream: FrameStream {
            switch self {
            case .upscaler(let upscaler): upscaler.stream
            case .denoiser(let denoiser): denoiser.stream
            }
        }
    }

    @MemberwiseInit(.public) public struct Frame: Sendable {
        @Init(label: "_") public let rendered: RenderedFrame
        @Init(label: "after") public let previousTime: Double
        @Init(label: "into") public let output: any MTLTexture
        public var previousColor: (any MTLTexture)? = nil
        public var overlay: (any MTLTexture)? = nil
        public var overlayIncludesColor: Bool = false
        public var distortion: (any MTLTexture)? = nil
        public var inputRegion: MTLRegion? = nil
    }

    fileprivate let stream: FrameStream

    public init(following scaler: Scaler? = nil) { stream = scaler?.stream ?? FrameStream() }

    public func reset() { stream.reset(.interval) }
}

private final class FrameStream: Sendable {
    enum Role: Hashable {
        case enlargement
        case interval
    }

    private final class Recording: Sendable {
        let queue: any MTL4CommandQueue

        init(on queue: any MTL4CommandQueue) { self.queue = queue }
    }

    private struct Progress {
        weak var recording: Recording?
        weak var follower: AnyObject?
        var last: (time: Double, revision: UInt64)?
    }

    private struct State {
        var scaler: FrameScaler?
        weak var queue: (any MTL4CommandQueue)?
        var roles: [Role: Progress] = [:]
    }

    private let state = Mutex(State())

    func reset(_ role: Role) {
        state.withLock { state in
            let kept = role == .enlargement ? [:] : state.roles.filter { other, _ in other != role }
            state = kept.isEmpty ? State() : State(scaler: state.scaler, queue: state.queue, roles: kept)
        }
    }

    func step(
        _ role: Role, of follower: some AnyObject & Sendable, at time: Double, after previousTime: Double?, through graph: inout PassGraph,
        _ encode: (FrameScaler, Bool, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        let (revision, recording) = (graph.historyRevision, Recording(on: graph.commandQueue))
        defer { extendLifetime(recording) }
        let (held, follows) = try state.withLock { state throws(RenderingError) in
            let queue = recording.queue
            let live = state.roles.values.compactMap(\.recording?.queue) + [state.queue].compactMap(\.self)
            try RenderingError.require(state.roles[role]?.recording == nil, .exclusiveFrame)
            try RenderingError.require(live.allSatisfy { other in other === queue }, .sameQueue)
            let held = state.scaler.flatMap { scaler in scaler.device === queue.device ? scaler : nil }
            state = state.scaler != nil && held == nil ? State() : state
            let progress = state.roles[role]
            state.roles[role, default: Progress()].recording = recording
            return (held, state.queue === queue && progress?.follower === follower && progress?.last.map { last in last.time == previousTime && last.revision == revision } == true)
        }
        let scaler: FrameScaler
        switch held {
        case let held?: scaler = held
        case nil:
            let made = try FrameScaler(on: recording.queue.device)
            scaler = try state.withLock { state throws(RenderingError) in
                try RenderingError.require(state.roles[role]?.recording === recording, .cancelled)
                let installed = state.scaler ?? made
                state.scaler = installed
                return installed
            }
        }
        try encode(scaler, !follows, &graph)
        settle(role, recording, on: scaler, Progress(recording: recording, follower: follower))
        graph.onSubmission(of: follower) { [self] in settle(role, recording, on: scaler, Progress(follower: follower, last: (time, revision)), submitted: recording.queue) }
    }

    private func settle(_ role: Role, _ recording: Recording, on scaler: FrameScaler, _ progress: Progress, submitted queue: (any MTL4CommandQueue)? = nil) {
        state.withLock { state in
            let isCurrent = state.scaler === scaler && state.roles[role]?.recording === recording
            state = isCurrent ? State(scaler: scaler, queue: queue ?? state.queue, roles: state.roles.merging([role: progress]) { _, next in next }) : state
        }
    }
}

@safe private final class FrameScaler: Sendable {
    let device: any MTLDevice
    private let handle: reconstruction_scaler

    init(on device: any MTLDevice) throws(RenderingError) {
        unsafe handle = try RenderingError.made(.device) { made throws(RenderingError) in try unsafe RenderingError.settling { error in unsafe reconstruction_scaler_create(device, made, error) } }
        self.device = device
    }

    deinit { unsafe reconstruction_scaler_destroy(handle) }

    @unsafe func encode(
        _ color: any MTLTexture, into output: any MTLTexture, through graph: inout PassGraph, restarts: Bool = false, motion: (any MTLTexture)? = nil, depth: (any MTLTexture)? = nil,
        exposure: TemporalUpscaler.Exposure? = nil, reactive: (any MTLTexture)? = nil, guides: UnsafePointer<reconstruction_guides>? = nil, interval: UnsafePointer<reconstruction_interval>? = nil,
        reading extra: [(any MTLTexture)?] = [], view: shading_camera_view = shading_camera_view(), motionScale: SIMD2<Float> = .one, content: reconstruction_region = reconstruction_region(),
        preExposure: Float = 1, mode: reconstruction_color_mode = .linear, motionIncludesJitter: Bool = false
    ) throws(RenderingError) {
        let textures: [(any MTLTexture)?] = [color, depth, motion, reactive, exposure?.texture] + extra
        let reads = textures.lazy.compactMap(\.self).map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) }
        let vectors = shading_motion_field(across: SIMD2(motionScale.x, 0), down: SIMD2(0, motionScale.y), span: -1, moment: 0, confident: 0, fit: .stretched)
        var frame = unsafe reconstruction_frame(
            color: unretained(color), output: unretained(output), motion: motion.map(unretained), depth: depth.map(unretained), exposure: exposure?.texture.map(unretained),
            reactive: reactive.map(unretained), guides: guides, interval: interval, fence: nil, view: view, vectors: vectors, content: content, pre_exposure: preExposure, color_mode: mode,
            motion_jittered: motionIncludesJitter ? 1 : 0, reset: restarts ? 1 : 0, exposed: exposure == nil ? 1 : 0)
        try withUnsafePointer(to: frame) { frame throws(RenderingError) in try unsafe RenderingError.settling { error in unsafe reconstruction_scaler_prepare(handle, frame, .metal4, error) } }
        let encoded = try graph.frameworkPass(usages: reads + [PassResourceUsage(resource: output, access: .write(stages: .dispatch))]) { commands, fence throws(RenderingError) in
            unsafe frame.fence = Unmanaged.passUnretained(fence)
            var resources: UnsafeMutableRawPointer?
            try withUnsafePointer(to: frame) { frame throws(RenderingError) in
                try unsafe RenderingError.settling { error in unsafe reconstruction_scaler_encode(handle, frame, commands, &resources, error) }
            }
            nonisolated(unsafe) let held = unsafe resources.map { resources in unsafe Unmanaged<AnyObject>.fromOpaque(resources).takeRetainedValue() }
            return EncodedResources(unsafe held)
        }
        graph.retain(object: self)
        graph.retain(object: encoded)
    }
}

private final class EncodedResources: Sendable {
    private let held: Mutex<AnyObject?>

    init(_ held: consuming sending AnyObject?) { self.held = Mutex(held) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NATIVE_RECORDS]

@unsafe private func unretained(_ texture: any MTLTexture) -> Unmanaged<any MTLTexture> { unsafe .passUnretained(texture) }

extension reconstruction_region {
    fileprivate init(_ region: MTLRegion) throws(RenderingError) {
        let (origin, size) = (SIMD2(region.origin.x, region.origin.y), SIMD2(region.size.width, region.size.height))
        let most = SIMD2(repeating: Int(UInt32.max))
        let isHeld = all(origin .>= .zero) && all(origin .<= most) && all(size .> .zero) && all(size .<= most)
        try RenderingError.require(region.origin.z == 0 && region.size.depth == 1 && isHeld, .region)
        self.init(x: UInt32(origin.x), y: UInt32(origin.y), width: UInt32(size.x), height: UInt32(size.y))
    }
}

// --- [ENCODING]

extension PassGraph {
    public mutating func encode(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) throws(RenderingError) {
        let rendered = frame.rendered
        let view = try rendered.camera.view(width: rendered.motion.width, height: rendered.motion.height, jitter: rendered.jitter)
        let content = try frame.inputRegion.map { region throws(RenderingError) in try reconstruction_region(region) } ?? reconstruction_region()
        try upscaler.stream.step(.enlargement, of: upscaler, at: rendered.time, after: frame.previousTime, through: &self) { scaler, restarts, graph throws(RenderingError) in
            try unsafe scaler.encode(
                rendered.color, into: frame.output, through: &graph, restarts: restarts, motion: rendered.motion, depth: rendered.depth, exposure: frame.exposure, reactive: frame.reactiveMask,
                view: view, motionScale: rendered.motionScale, content: content, preExposure: frame.preExposure, motionIncludesJitter: frame.motionIncludesJitter)
        }
    }

    public mutating func encode(_ frame: TemporalDenoiser.Frame, using denoiser: TemporalDenoiser) throws(RenderingError) {
        let rendered = frame.rendered
        let view = try rendered.flatView
        try denoiser.stream.step(.enlargement, of: denoiser, at: rendered.time, after: frame.previousTime, through: &self) { scaler, restarts, graph throws(RenderingError) in
            let guides = unsafe reconstruction_guides(
                diffuse_albedo: unretained(frame.diffuseAlbedo), specular_albedo: unretained(frame.specularAlbedo), normal: unretained(frame.normal), roughness: unretained(frame.roughness),
                reflections: frame.specularHitDistance.map(unretained), strength: frame.denoiseStrengthMask.map(unretained), overlay: frame.transparencyOverlay.map(unretained))
            try withUnsafePointer(to: guides) { guides throws(RenderingError) in
                try unsafe scaler.encode(
                    rendered.color, into: frame.output, through: &graph, restarts: restarts, motion: rendered.motion, depth: rendered.depth, exposure: frame.exposure, reactive: frame.reactiveMask,
                    guides: guides,
                    reading: [frame.diffuseAlbedo, frame.specularAlbedo, frame.normal, frame.roughness, frame.specularHitDistance, frame.denoiseStrengthMask, frame.transparencyOverlay], view: view,
                    motionScale: rendered.motionScale, preExposure: frame.preExposure)
            }
        }
    }

    public mutating func encode(_ frame: FrameInterpolator.Frame, using interpolator: FrameInterpolator) throws(RenderingError) {
        let rendered = frame.rendered
        let view = try rendered.flatView
        let content = try frame.inputRegion.map { region throws(RenderingError) in try reconstruction_region(region) } ?? reconstruction_region()
        let seconds = Float(rendered.time - frame.previousTime)
        try RenderingError.require(seconds.isFinite && seconds > 0, .parameters)
        try interpolator.stream.step(.interval, of: interpolator, at: rendered.time, after: frame.previousTime, through: &self) { scaler, restarts, graph throws(RenderingError) in
            let interval = unsafe reconstruction_interval(
                previous: frame.previousColor.map(unretained), overlay: frame.overlay.map(unretained), distortion: frame.distortion.map(unretained), seconds: seconds,
                overlay_composited: frame.overlayIncludesColor ? 1 : 0)
            try withUnsafePointer(to: interval) { interval throws(RenderingError) in
                try unsafe scaler.encode(
                    rendered.color, into: frame.output, through: &graph, restarts: restarts, motion: rendered.motion, depth: rendered.depth, interval: interval,
                    reading: [frame.previousColor, frame.overlay, frame.distortion], view: view, motionScale: rendered.motionScale, content: content)
            }
        }
    }
}

extension Pass {
    public static func upscale(_ source: any MTLTexture, to target: any MTLTexture, mode: reconstruction_color_mode = .linear) -> Self {
        .recorded("MetalFX spatial", filling: target) { graph throws(RenderingError) in
            let device = graph.commandQueue.device
            let scaler = try graph.shared { () throws(RenderingError) in try FrameScaler(on: device) }
            try unsafe scaler.encode(source, into: target, through: &graph, mode: mode)
        }
    }

    public static func upscale(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) -> Self {
        .recorded("MetalFX temporal", filling: frame.output) { graph throws(RenderingError) in try graph.encode(frame, using: upscaler) }
    }

    public static func denoise(_ frame: TemporalDenoiser.Frame, using denoiser: TemporalDenoiser) -> Self {
        .recorded("MetalFX denoiser", filling: frame.output) { graph throws(RenderingError) in try graph.encode(frame, using: denoiser) }
    }

    public static func interpolate(_ frame: FrameInterpolator.Frame, using interpolator: FrameInterpolator) -> Self {
        .recorded("MetalFX interpolation", filling: frame.output) { graph throws(RenderingError) in try graph.encode(frame, using: interpolator) }
    }
}

// --- [MOTION]

extension Camera { public static func jitter(sample: UInt32) -> SIMD2<Float> { reconstruction_jitter(sample) } }

extension reconstruction_object_motion {
    public init(_ numbers: Range<UInt32>, previousFromCurrent transform: simd_float4x4, reactivity: Float = 0) {
        self.init(previous_from_current: packed_float4x4(rows: transform.columns), first: numbers.lowerBound, count: UInt32(numbers.count), reactivity: reactivity)
    }

    fileprivate var isStated: Bool {
        let (x, y, z, w) = previous_from_current.rows
        return [x, y, z, w].allSatisfy(\.isFinite) && (0...1).contains(reactivity)
    }
}

extension reconstruction_frame_motion {
    public init(_ camera: Camera, after previous: Camera? = nil, covering target: any MTLTexture, jitter: SIMD2<Float> = .zero) throws(RenderingError) {
        try self.init(camera, after: previous, over: target.extent, jitter: jitter)
    }

    public init(_ camera: Camera, after previous: Camera? = nil, over size: SIMD2<Int>, jitter: SIMD2<Float> = .zero) throws(RenderingError) {
        let earlier =
            previous.map { held -> Camera in
                let isShared = held.origin == camera.origin
                return isShared ? held : held.measured(from: camera.origin)
            } ?? camera
        self.init(current: try camera.view(width: size.x, height: size.y, jitter: jitter), previous: try earlier.view(width: size.x, height: size.y).camera, objects: 0)
    }

    public func part(from origin: shading_kernel_origin, size: SIMD2<Int>) -> Self {
        let (area, width, height) = (SIMD4(Float(origin.x), Float(origin.y), Float(size.x), Float(size.y)), UInt32(clamping: size.x), UInt32(clamping: size.y))
        let earlier = shading_camera_view(camera: previous, depth: current.depth, jitter: .zero)
        return Self(current: shading_camera_part(current, area, width, height), previous: shading_camera_part(earlier, area, width, height).camera, objects: objects)
    }
}

// --- [GATHERING]

extension reconstruction_frame_history {
    public func plan(
        seeing view: reconstruction_frame_motion, reading pictures: [reconstruction_history_role: (any MTLTexture)?], moved objects: [reconstruction_object_motion] = [],
        writing results: [reconstruction_history_role: any MTLTexture] = [:], making made: Set<reconstruction_history_role> = [], seconds: Float? = nil, following stream: Pass.Plan.Stream? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let count = try RenderingError.require(UInt32(exactly: objects.count), or: .unmet(.parameters))
        let rows = objects.sorted { first, second in first.first < second.first }
        func end(_ row: reconstruction_object_motion) -> UInt64 { UInt64(row.first) + UInt64(row.count) }
        try RenderingError.require(rows.allSatisfy { row in row.count > 0 && end(row) <= UInt64(UInt32.max) + 1 }, .parameters)
        try RenderingError.require(rows.adjacentPairs().allSatisfy { row, next in end(row) <= UInt64(next.first) }, .parameters)
        try RenderingError.require(rows.allSatisfy(\.isStated), .parameters)
        var reading = pictures.resources
        try RenderingError.require(reading[.objects] == nil && (rows.isEmpty || reading[.identifiers] != nil), .requiredInput)
        reading[.objects] = rows.isEmpty ? nil : .array(rows)
        var frame = self
        frame.accumulation.interval = seconds ?? accumulation.interval
        frame.view = reconstruction_frame_motion(current: view.current, previous: view.previous, objects: count)
        return Pass.Plan(unsafe reconstruction_history_plan, frame, reading: reading, writing: results.resources, making: made, stream: stream, library: .imaging)
    }
}

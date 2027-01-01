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

    fileprivate let stream: FrameStream

    public init(requiresSynchronousInitialization: Bool = true) { stream = FrameStream(synchronous: requiresSynchronousInitialization) }

    public func prepare(_ frame: Frame) throws(RenderingError) { try stream.prepare(.temporal(frame), on: frame.output.device) }

    public func reset() { stream.reset(.enlargement) }
}

extension TemporalUpscaler {
    public func passes(_ frame: Frame, after previous: Camera? = nil, identifiers: (any MTLTexture)? = nil, moved objects: [reconstruction_object_motion] = []) throws(RenderingError) -> [Pass] {
        let rendered = frame.rendered
        try RenderingError.require(!frame.motionIncludesJitter && rendered.motionScale == .one, .parameters)
        try RenderingError.requireMatchingExtent([rendered.depth], rendered.motion)
        let view: reconstruction_frame_motion
        switch frame.inputRegion {
        case nil: view = try reconstruction_frame_motion(rendered.camera, after: previous, covering: rendered.motion, jitter: rendered.jitter)
        case let region?:
            let part = try reconstruction_region(region)
            let size = SIMD2(Int(part.width), Int(part.height))
            let active = try reconstruction_frame_motion(rendered.camera, after: previous, over: size, jitter: rendered.jitter)
            let extent = rendered.motion.extent
            let area = SIMD4(-Float(part.x), -Float(part.y), Float(extent.x), Float(extent.y))
            view = active.part(area, size: extent)
        }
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

    fileprivate let stream: FrameStream

    public init(requiresSynchronousInitialization: Bool = true) { stream = FrameStream(synchronous: requiresSynchronousInitialization) }

    public func prepare(_ frame: Frame) throws(RenderingError) { try stream.prepare(.denoised(frame), on: frame.output.device) }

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

    public init(following scaler: Scaler? = nil) { stream = scaler?.stream ?? FrameStream(synchronous: false) }

    public func prepare(_ frame: Frame) throws(RenderingError) { try stream.prepare(.interval(frame), on: frame.output.device) }

    public func reset() { stream.reset(.interval) }
}

private final class FrameStream: Sendable {
    enum Role: Hashable {
        case enlargement
        case interval
    }

    private final class Recording: Sendable {
        let commands: ObjectIdentifier

        init(_ buffer: any MTL4CommandBuffer) { commands = ObjectIdentifier(buffer) }
    }

    private struct Progress: Sendable {
        weak var recording: Recording?
        weak var follower: (any AnyObject & Sendable)?
        var last: (time: Double, revision: UInt64, configuration: FrameInput.Configuration?)?
    }

    private struct State {
        var scaler: FrameScaler?
        weak var queue: (any MTL4CommandQueue)?
        var roles: [Role: Progress] = [:]
        var prepared: FrameInput.Configuration?

        mutating func finish(_ recording: Recording, as role: Role, for follower: AnyObject, with progress: Progress?) {
            roles[role] =
                switch roles[role] {
                case let pending? where pending.recording === recording: pending.follower === follower ? progress : nil
                case let current: current
                }
        }
    }

    private let state = Mutex(State())
    private let synchronous: Bool

    init(synchronous: Bool) { self.synchronous = synchronous }

    func prepare(_ input: FrameInput, on device: any MTLDevice) throws(RenderingError) {
        let scaler: FrameScaler =
            switch state.withLock(\.scaler) {
            case let known?: known
            case nil: try install(FrameScaler(on: device))
            }
        try RenderingError.require(scaler.device === device, .sameDevice)
        try input.prepare(on: scaler)
        let configuration = synchronous ? input.configuration : nil
        state.withLock { state in state.prepared = state.scaler === scaler && configuration != nil ? configuration : state.prepared }
    }

    private func install(_ made: FrameScaler, for recording: Recording? = nil) throws(RenderingError) -> FrameScaler {
        try state.withLock { state throws(RenderingError) in
            try RenderingError.require(recording.map { pending in state.roles.values.contains { $0.recording === pending } } ?? true, .cancelled)
            let scaler = state.scaler ?? made
            try RenderingError.require(scaler.device === made.device, .sameDevice)
            state.scaler = scaler
            return scaler
        }
    }

    func reset(_ role: Role) {
        let retired = state.withLock { state -> FrameScaler? in
            let shared = role == .interval && (state.roles[.enlargement] != nil || state.roles[.interval] == nil)
            state.roles[role] = state.roles[role]?.recording.map { Progress(recording: $0) }
            return shared ? nil : exchange(&state, with: State()).scaler
        }
        extendLifetime(retired)
    }

    func step(_ input: FrameInput, as role: Role, of follower: some AnyObject & Sendable, at time: Double, after previousTime: Double?, through graph: inout PassGraph) throws(RenderingError) {
        let (revision, queue, recording) = (graph.historyRevision, graph.commandQueue, Recording(graph.commandBuffer))
        let configuration = synchronous ? input.configuration : nil
        let (held, prior, preparation, retired) = try state.withLock { state throws(RenderingError) in
            try RenderingError.require(state.roles[role]?.recording == nil, .exclusiveFrame)
            let changesQueue = state.queue !== queue && !state.roles.isEmpty
            try RenderingError.require(!changesQueue || state.roles.values.allSatisfy { $0.recording == nil }, .sameQueue)
            try RenderingError.require(state.roles.values.allSatisfy { progress in progress.recording.map { $0.commands == recording.commands } ?? true }, .exclusiveFrame)
            let changesDevice = state.scaler.map { $0.device !== queue.device } ?? false
            let retired = changesQueue || changesDevice ? exchange(&state, with: State()).scaler : nil
            state.queue = queue
            let prior = state.roles.updateValue(Progress(recording: recording, follower: follower), forKey: role)
            let preparation = configuration == prior?.last?.configuration || configuration == state.prepared ? nil : input
            state.prepared = role == .enlargement ? nil : state.prepared
            return (state.scaler, prior, preparation, retired)
        }
        extendLifetime(retired)
        let scaler: FrameScaler =
            switch held {
            case let held?: held
            case nil: try install(FrameScaler(on: queue.device), for: recording)
            }
        let follows = prior?.follower === follower && prior?.last?.time == previousTime && prior?.last?.revision == revision
        do throws(RenderingError) {
            try preparation?.prepare(on: scaler)
            try scaler.encode(input, through: &graph, restarts: !follows)
        } catch {
            state.withLock { $0.finish(recording, as: role, for: follower, with: prior) }
            throw error
        }
        graph.onSubmission(of: follower) { [self] in
            let submitted = Progress(follower: follower, last: (time, revision, configuration))
            state.withLock { $0.finish(recording, as: role, for: follower, with: submitted) }
        }
    }
}

private enum FrameInput: Sendable {
    case spatial(any MTLTexture, any MTLTexture, reconstruction_color_mode, MTLRegion?)
    case temporal(TemporalUpscaler.Frame)
    case denoised(TemporalDenoiser.Frame)
    case interval(FrameInterpolator.Frame)

    struct Configuration: Equatable, Sendable {
        enum Effect: Equatable, Sendable {
            case temporal(jittered: Bool, dynamic: Bool)
            case denoised(MTLPixelFormat, MTLPixelFormat, MTLPixelFormat, MTLPixelFormat, MTLPixelFormat?, MTLPixelFormat?, MTLPixelFormat?)
        }

        let effect: Effect
        let input: SIMD2<Int>
        let output: SIMD2<Int>
        let motion: SIMD2<Int>
        let color: MTLPixelFormat
        let depth: MTLPixelFormat
        let vectors: MTLPixelFormat
        let result: MTLPixelFormat
        let reactive: MTLPixelFormat?
        let exposure: MTLPixelFormat?
        let automaticExposure: Bool

        init(_ frame: RenderedFrame, into target: any MTLTexture, reactive: (any MTLTexture)?, exposure: TemporalUpscaler.Exposure?, effect: Effect) {
            (input, output, motion) = (frame.color.extent, target.extent, frame.motion.extent)
            (color, depth, vectors, result) = (frame.color.pixelFormat, frame.depth.pixelFormat, frame.motion.pixelFormat, target.pixelFormat)
            self.reactive = reactive?.pixelFormat
            self.exposure = exposure?.texture?.pixelFormat
            automaticExposure = exposure != nil && exposure?.texture == nil
            self.effect = effect
        }
    }

    var configuration: Configuration? {
        switch self {
        case .spatial, .interval: nil
        case .temporal(let frame):
            Configuration(
                frame.rendered, into: frame.output, reactive: frame.reactiveMask, exposure: frame.exposure, effect: .temporal(jittered: frame.motionIncludesJitter, dynamic: frame.inputRegion != nil))
        case .denoised(let frame):
            Configuration(
                frame.rendered, into: frame.output, reactive: frame.reactiveMask, exposure: frame.exposure,
                effect: .denoised(
                    frame.diffuseAlbedo.pixelFormat, frame.specularAlbedo.pixelFormat, frame.normal.pixelFormat, frame.roughness.pixelFormat, frame.specularHitDistance?.pixelFormat,
                    frame.denoiseStrengthMask?.pixelFormat, frame.transparencyOverlay?.pixelFormat))
        }
    }

    func prepare(on scaler: FrameScaler) throws(RenderingError) {
        defer { extendLifetime(scaler) }
        try unsafe withFrame(restarts: nil) { frame, _ throws(RenderingError) in
            try unsafe RenderingError.settling { error in unsafe reconstruction_scaler_prepare(scaler.handle, frame, .metal4, error) }
        }
    }

    @unsafe func withFrame<Value>(restarts: Bool?, _ run: (UnsafeMutablePointer<reconstruction_frame>, [PassResourceUsage]) throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        defer { extendLifetime(self) }
        var usages: [PassResourceUsage]? = restarts == nil ? nil : []
        @unsafe func read(_ texture: any MTLTexture) -> Unmanaged<any MTLTexture> {
            usages?.append(PassResourceUsage(resource: texture, access: .read(stages: .dispatch)))
            return unsafe .passUnretained(texture)
        }
        @unsafe func use(
            _ color: any MTLTexture, into output: any MTLTexture, mode: reconstruction_color_mode = .linear, rendered: RenderedFrame? = nil, input: MTLRegion? = nil,
            exposure: TemporalUpscaler.Exposure? = nil, reactive: (any MTLTexture)? = nil, preExposure: Float = 1, motionIncludesJitter: Bool = false,
            guides: UnsafePointer<reconstruction_guides>? = nil, interval: UnsafePointer<reconstruction_interval>? = nil
        ) throws(RenderingError) -> Value {
            let content = try reconstruction_region(input)
            let view: shading_camera_view =
                switch (restarts, rendered) {
                case (.some, let drawn?): try drawn.camera.view(width: input?.size.width ?? drawn.depth.width, height: input?.size.height ?? drawn.depth.height, jitter: drawn.jitter)
                default: shading_camera_view()
                }
            let scale = rendered?.motionScale ?? .one
            let vectors = shading_motion_field(across: SIMD2(scale.x, 0), down: SIMD2(0, scale.y), span: -1, moment: 0, confident: 0, fit: .stretched)
            var frame = unsafe reconstruction_frame(
                color: read(color), output: .passUnretained(output), motion: rendered.map { unsafe read($0.motion) }, depth: rendered.map { unsafe read($0.depth) },
                exposure: exposure?.texture.map(read), reactive: reactive.map(read), guides: guides, interval: interval, fence: nil, view: view, vectors: vectors, content: content,
                pre_exposure: preExposure, color_mode: mode, motion_jittered: motionIncludesJitter ? 1 : 0, reset: restarts == true ? 1 : 0, exposed: exposure == nil ? 1 : 0)
            usages?.append(PassResourceUsage(resource: output, access: .write(stages: .dispatch)))
            return try withUnsafeMutablePointer(to: &frame) { pointer throws(RenderingError) in try unsafe run(pointer, usages ?? []) }
        }
        switch self {
        case .spatial(let source, let output, let mode, let region): return try unsafe use(source, into: output, mode: mode, input: region)
        case .temporal(let frame):
            return try unsafe use(
                frame.rendered.color, into: frame.output, rendered: frame.rendered, input: frame.inputRegion, exposure: frame.exposure, reactive: frame.reactiveMask, preExposure: frame.preExposure,
                motionIncludesJitter: frame.motionIncludesJitter)
        case .denoised(let frame):
            let guides = unsafe reconstruction_guides(
                diffuse_albedo: read(frame.diffuseAlbedo), specular_albedo: read(frame.specularAlbedo), normal: read(frame.normal), roughness: read(frame.roughness),
                reflections: frame.specularHitDistance.map(read), strength: frame.denoiseStrengthMask.map(read), overlay: frame.transparencyOverlay.map(read))
            return try withUnsafePointer(to: guides) { guides throws(RenderingError) in
                try unsafe use(
                    frame.rendered.color, into: frame.output, rendered: frame.rendered, exposure: frame.exposure, reactive: frame.reactiveMask, preExposure: frame.preExposure, guides: guides)
            }
        case .interval(let frame):
            let seconds = Float(frame.rendered.time - frame.previousTime)
            try RenderingError.require(restarts == nil || seconds.isFinite && seconds > 0, .parameters)
            let interval = unsafe reconstruction_interval(
                previous: frame.previousColor.map(read), overlay: frame.overlay.map(read), distortion: frame.distortion.map(read), seconds: seconds,
                overlay_composited: frame.overlayIncludesColor ? 1 : 0)
            return try withUnsafePointer(to: interval) { interval throws(RenderingError) in
                try unsafe use(frame.rendered.color, into: frame.output, rendered: frame.rendered, input: frame.inputRegion, interval: interval)
            }
        }
    }
}

@safe private final class FrameScaler: Sendable {
    let device: any MTLDevice
    let handle: reconstruction_scaler

    init(on device: any MTLDevice) throws(RenderingError) {
        unsafe handle = try RenderingError.made(.device) { made throws(RenderingError) in try unsafe RenderingError.settling { error in unsafe reconstruction_scaler_create(device, made, error) } }
        self.device = device
    }

    deinit { unsafe reconstruction_scaler_destroy(handle) }

    func encode(_ input: FrameInput, through graph: inout PassGraph, restarts: Bool = false) throws(RenderingError) {
        defer { extendLifetime(self) }
        let encoded = try unsafe input.withFrame(restarts: restarts) { frame, usages throws(RenderingError) in
            try graph.frameworkPass(usages: usages) { commands, fence throws(RenderingError) in
                unsafe frame.pointee.fence = Unmanaged.passUnretained(fence)
                return try unsafe EncodedResources { resources throws(RenderingError) in
                    try unsafe RenderingError.settling { error in unsafe reconstruction_scaler_encode(handle, frame, commands, resources, error) }
                }
            }
        }
        graph.retain(object: encoded)
    }
}

private final class EncodedResources: Sendable {
    private let held: Disconnected<AnyObject>

    @unsafe init(_ encode: (UnsafeMutablePointer<UnsafeMutableRawPointer?>) throws(RenderingError) -> Void) throws(RenderingError) {
        var resources = unsafe Disconnected<UnsafeMutableRawPointer?>(nil)
        try unsafe resources.withValue { slot throws(RenderingError) in try unsafe encode(&slot) }
        let pointer = try unsafe RenderingError.require(resources.consume(), or: .unavailable(.residencySet))
        held = unsafe Disconnected(Unmanaged<AnyObject>.fromOpaque(pointer).takeRetainedValue())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NATIVE_RECORDS]

extension MTLDevice {
    public var reconstructionSupport: reconstruction_support { reconstruction_support_read(self) }

    public func renderSize(for output: SIMD2<Int>, enlargement: Float) throws(RenderingError) -> SIMD2<Int> {
        try RenderingError.require(output.min() > 0 && output.max() <= Int(UInt32.max) && enlargement.isFinite && enlargement > 0, .parameters)
        let size = reconstruction_render_size(self, reconstruction_size(width: UInt32(output.x), height: UInt32(output.y)), enlargement)
        return SIMD2(Int(size.width), Int(size.height))
    }
}

extension reconstruction_effect_support {
    public func supports(_ commands: reconstruction_commands) -> Bool {
        switch commands {
        case .metal3: metal3 != 0
        case .metal4: metal4 != 0
        }
    }
}

extension reconstruction_region {
    fileprivate init(_ region: MTLRegion?) throws(RenderingError) {
        self =
            try region.map { region throws(RenderingError) in
                let (origin, size) = (SIMD2(region.origin.x, region.origin.y), SIMD2(region.size.width, region.size.height))
                try RenderingError.require(region.origin.z == 0 && region.size.depth == 1 && origin.min() >= 0 && size.min() > 0 && max(origin.max(), size.max()) <= Int(UInt32.max), .region)
                return Self(x: UInt32(origin.x), y: UInt32(origin.y), width: UInt32(size.x), height: UInt32(size.y))
            } ?? Self()
    }
}

// --- [ENCODING]

extension PassGraph {
    fileprivate var spatialScaler: FrameScaler {
        get throws(RenderingError) {
            let device = commandQueue.device
            return try shared { () throws(RenderingError) in try FrameScaler(on: device) }
        }
    }

    public func prepareUpscale(_ source: any MTLTexture, to target: any MTLTexture, mode: reconstruction_color_mode = .linear, inputRegion: MTLRegion? = nil) throws(RenderingError) {
        try FrameInput.spatial(source, target, mode, inputRegion).prepare(on: spatialScaler)
    }

    public mutating func encode(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) throws(RenderingError) {
        try upscaler.stream.step(.temporal(frame), as: .enlargement, of: upscaler, at: frame.rendered.time, after: frame.previousTime, through: &self)
    }

    public mutating func encode(_ frame: TemporalDenoiser.Frame, using denoiser: TemporalDenoiser) throws(RenderingError) {
        try denoiser.stream.step(.denoised(frame), as: .enlargement, of: denoiser, at: frame.rendered.time, after: frame.previousTime, through: &self)
    }

    public mutating func encode(_ frame: FrameInterpolator.Frame, using interpolator: FrameInterpolator) throws(RenderingError) {
        try interpolator.stream.step(.interval(frame), as: .interval, of: interpolator, at: frame.rendered.time, after: frame.previousTime, through: &self)
    }
}

extension Pass {
    public static func upscale(_ source: any MTLTexture, to target: any MTLTexture, mode: reconstruction_color_mode = .linear, inputRegion: MTLRegion? = nil) -> Self {
        .recorded("MetalFX spatial", filling: target) { graph throws(RenderingError) in
            let scaler = try graph.spatialScaler
            try scaler.encode(.spatial(source, target, mode, inputRegion), through: &graph)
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
        return count > 0 && x.isFinite && y.isFinite && z.isFinite && w.isFinite && (0...1).contains(reactivity)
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

    public func part(from origin: shading_kernel_origin, size: SIMD2<Int>) -> Self { part(SIMD4(Float(origin.x), Float(origin.y), Float(size.x), Float(size.y)), size: size) }

    fileprivate func part(_ area: SIMD4<Float>, size: SIMD2<Int>) -> Self {
        let (width, height) = (UInt32(clamping: size.x), UInt32(clamping: size.y))
        let earlier = shading_camera_view(camera: previous, depth: current.depth, jitter: .zero)
        return Self(current: shading_camera_part(current, area, width, height), previous: shading_camera_part(earlier, area, width, height).camera, objects: objects)
    }
}

// --- [GATHERING]

extension reconstruction_refinement {
    public init(in region: MTLRegion? = nil, jitter: SIMD2<Float>, frame: UInt32, samples: Float, settled: Float) throws(RenderingError) {
        self.init(part: try reconstruction_region(region), jitter: jitter, frame: frame, samples: samples, settled: settled)
    }

    public func plan(moving: any MTLTexture, light: (any MTLTexture)? = nil, into picture: any MTLTexture, following stream: Pass.Plan.Stream? = nil) -> Pass.Plan {
        Pass.Plan(unsafe reconstruction_refinement_plan, self, sampling: [reconstruction_refinement_role.moving: moving, .light: light], writing: [.picture: picture], stream: stream)
    }
}

extension reconstruction_frame_history {
    public func plan(
        seeing view: reconstruction_frame_motion, reading pictures: [reconstruction_history_role: (any MTLTexture)?], moved objects: [reconstruction_object_motion] = [],
        writing results: [reconstruction_history_role: any MTLTexture] = [:], making made: Set<reconstruction_history_role> = [], seconds: Float? = nil, following stream: Pass.Plan.Stream? = nil
    ) throws(RenderingError) -> Pass.Plan {
        let count = try RenderingError.require(UInt32(exactly: objects.count), or: .unmet(.parameters))
        let rows = objects.sorted { first, second in first.first < second.first }
        func end(_ row: reconstruction_object_motion) -> UInt64 { UInt64(row.first) + UInt64(row.count) }
        try RenderingError.require(rows.allSatisfy(\.isStated) && rows.last.map { end($0) <= UInt64(UInt32.max) + 1 } != false, .parameters)
        try RenderingError.require(rows.adjacentPairs().allSatisfy { row, next in end(row) <= UInt64(next.first) }, .parameters)
        var reading = pictures.resources
        try RenderingError.require(reading[.objects] == nil && (rows.isEmpty || reading[.identifiers] != nil), .requiredInput)
        reading[.objects] = rows.isEmpty ? nil : .array(rows)
        var frame = self
        frame.accumulation.interval = seconds ?? accumulation.interval
        frame.view = view
        frame.view.objects = count
        return Pass.Plan(unsafe reconstruction_history_plan, frame, reading: reading, writing: results.resources, making: made, stream: stream, library: .imaging)
    }
}

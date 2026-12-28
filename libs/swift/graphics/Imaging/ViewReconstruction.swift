internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import ReconstructionLayout
public import Rendering
public import ShadingLayout
internal import Synchronization
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

private final class EncodedResources: Sendable {
    private let held: Mutex<AnyObject?>

    init(_ held: consuming sending AnyObject?) { self.held = Mutex(held) }
}

@safe private final class FrameScaler: Sendable {
    let device: any MTLDevice
    private let handle: reconstruction_scaler

    init(on device: any MTLDevice) throws(RenderingError) {
        unsafe handle = try RenderingError.made(.device) { made throws(RenderingError) in
            try unsafe RenderingError.settling { error in unsafe reconstruction_scaler_create(device, made, error) }
        }
        self.device = device
    }

    deinit { unsafe reconstruction_scaler_destroy(handle) }

    @safe func encode(
        reading textures: [(any MTLTexture)?], into output: any MTLTexture, through graph: inout PassGraph,
        _ lower: (any MTLFence, (reconstruction_frame) throws(RenderingError) -> Void) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        let reads = textures.compactMap(\.self).map { texture in PassResourceUsage(resource: texture, access: .read(stages: .dispatch)) }
        let encoded = try graph.frameworkPass(usages: reads + [PassResourceUsage(resource: output, access: .write(stages: .dispatch))]) { commands, fence throws(RenderingError) in
            var resources: UnsafeMutableRawPointer?
            try unsafe lower(fence) { frame throws(RenderingError) in
                try withUnsafePointer(to: frame) { frame throws(RenderingError) in
                    try unsafe RenderingError.settling { error in unsafe reconstruction_scaler_encode(handle, frame, commands, &resources, error) }
                }
            }
            nonisolated(unsafe) let held = unsafe resources.map { resources in unsafe Unmanaged<AnyObject>.fromOpaque(resources).takeRetainedValue() }
            return EncodedResources(unsafe held)
        }
        graph.retain(object: encoded)
    }
}

private final class FrameStream: Sendable {
    private final class Recording: Sendable {}

    private struct State {
        var scaler: FrameScaler?
        weak var queue: (any MTL4CommandQueue)?
        weak var recording: Recording?
        var last: (time: Double, revision: UInt64)?
    }

    private let followed: FrameStream?
    private let state = Mutex(State())

    init(following followed: FrameStream? = nil) { self.followed = followed }

    func reset() {
        state.withLock { state in
            state.queue = nil
            state.recording = nil
            state.last = nil
        }
    }

    private func scaler(on device: any MTLDevice) throws(RenderingError) -> FrameScaler {
        switch followed {
        case let followed?: return try followed.scaler(on: device)
        case nil:
            return try state.withLock { state throws(RenderingError) in
                switch state.scaler {
                case let scaler? where scaler.device === device: return scaler
                case .some, nil:
                    let scaler = try FrameScaler(on: device)
                    state.scaler = scaler
                    return scaler
                }
            }
        }
    }

    func step(at time: Double, after previousTime: Double?, through graph: inout PassGraph, _ encode: (FrameScaler, Bool, inout PassGraph) throws(RenderingError) -> Void) throws(RenderingError) {
        let (queue, revision, recording) = (graph.commandQueue, graph.historyRevision, Recording())
        let scaler = try self.scaler(on: queue.device)
        let follows = try state.withLock { state throws(RenderingError) in
            try RenderingError.require(state.recording == nil, .exclusiveFrame)
            try RenderingError.require(state.queue.map { held in held === queue } ?? true, .sameQueue)
            state.recording = recording
            return state.last.map { last in last.time == previousTime && last.revision == revision } ?? false
        }
        try encode(scaler, !follows, &graph)
        state.withLock { state in state.last = nil }
        graph.onSubmission(of: self) { [self] in
            state.withLock { state in
                switch state.recording {
                case let held? where held === recording:
                    state.queue = queue
                    state.last = (time, revision)
                    state.recording = nil
                default: ()
                }
            }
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
        public let color: any MTLTexture
        public let depth: any MTLTexture
        public let motion: any MTLTexture
        @Init(label: "into") public let output: any MTLTexture
        @Init(label: "at") public let time: Double
        public var previousTime: Double? = nil
        public var jitter: SIMD2<Float> = .zero
        public var motionScale: SIMD2<Float> = SIMD2(repeating: 1)
        public var motionIncludesJitter: Bool = false
        public var depthReversed: Bool = false
        public var reactiveMask: (any MTLTexture)? = nil
        public var exposure: Exposure? = nil
        public var preExposure: Float = 1
        public var inputRegion: MTLRegion? = nil
    }

    fileprivate let stream = FrameStream()

    public init() {}

    public func reset() { stream.reset() }
}

public final class TemporalDenoiser: Sendable {
    @MemberwiseInit(.public) public struct Frame: Sendable {
        public let color: any MTLTexture
        public let depth: any MTLTexture
        public let motion: any MTLTexture
        public let diffuseAlbedo: any MTLTexture
        public let specularAlbedo: any MTLTexture
        public let normal: any MTLTexture
        public let roughness: any MTLTexture
        @Init(label: "into") public let output: any MTLTexture
        @Init(label: "at") public let time: Double
        public let worldToView: simd_float4x4
        public let viewToClip: simd_float4x4
        public var previousTime: Double? = nil
        public var jitter: SIMD2<Float> = .zero
        public var motionScale: SIMD2<Float> = SIMD2(repeating: 1)
        public var specularHitDistance: (any MTLTexture)? = nil
        public var denoiseStrengthMask: (any MTLTexture)? = nil
        public var transparencyOverlay: (any MTLTexture)? = nil
        public var reactiveMask: (any MTLTexture)? = nil
        public var exposure: TemporalUpscaler.Exposure? = nil
        public var preExposure: Float = 1
    }

    fileprivate let stream = FrameStream()

    public init() {}

    public func reset() { stream.reset() }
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
        public let color: any MTLTexture
        public let depth: any MTLTexture
        public let motion: any MTLTexture
        @Init(label: "into") public let output: any MTLTexture
        @Init(label: "between") public let previousTime: Double
        @Init(label: "and") public let time: Double
        public let worldToView: simd_float4x4
        public let viewToClip: simd_float4x4
        public var previousColor: (any MTLTexture)? = nil
        public var jitter: SIMD2<Float> = .zero
        public var motionScale: SIMD2<Float> = SIMD2(repeating: 1)
        public var overlay: (any MTLTexture)? = nil
        public var overlayIncludesColor: Bool = false
        public var distortion: (any MTLTexture)? = nil
        public var inputRegion: MTLRegion? = nil
    }

    fileprivate let stream: FrameStream

    public init(following scaler: Scaler? = nil) { stream = FrameStream(following: scaler?.stream) }

    public func reset() { stream.reset() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [NATIVE_RECORDS]

@unsafe private func unretained(_ texture: any MTLTexture) -> Unmanaged<any MTLTexture> { unsafe .passUnretained(texture) }

extension reconstruction_region {
    fileprivate init(_ region: MTLRegion) throws(RenderingError) {
        let (origin, size) = (SIMD2(region.origin.x, region.origin.y), SIMD2(region.size.width, region.size.height))
        try RenderingError.require(region.origin.z == 0 && region.size.depth == 1 && all(origin .>= .zero) && all(size .> .zero), .region)
        let (corner, extent) = (SIMD2<UInt32>(clamping: origin), SIMD2<UInt32>(clamping: size))
        self.init(x: corner.x, y: corner.y, width: extent.x, height: extent.y)
    }
}

extension shading_camera_view {
    fileprivate init(_ worldToView: simd_float4x4, _ viewToClip: simd_float4x4, jitter: SIMD2<Float>) {
        self = shading_camera_view_of(packed_float4x4(rows: worldToView.columns), packed_float4x4(rows: viewToClip.columns))
        self.jitter = jitter
    }
}

extension reconstruction_frame {
    @unsafe fileprivate init(
        _ color: any MTLTexture, into output: any MTLTexture, fence: any MTLFence, restarts: Bool = false, motion: (any MTLTexture)? = nil, depth: (any MTLTexture)? = nil,
        exposure: TemporalUpscaler.Exposure? = nil, reactive: (any MTLTexture)? = nil, guides: UnsafePointer<reconstruction_guides>? = nil, interval: UnsafePointer<reconstruction_interval>? = nil,
        view: shading_camera_view = shading_camera_view(), motionScale: SIMD2<Float> = .one, content: reconstruction_region = reconstruction_region(), preExposure: Float = 1,
        mode: reconstruction_color_mode = .linear, motionIncludesJitter: Bool = false
    ) {
        let vectors = shading_motion_field(across: SIMD2(motionScale.x, 0), down: SIMD2(0, motionScale.y), span: -1, moment: 0, confident: 0, fit: .stretched)
        unsafe self.init(
            color: unretained(color), output: unretained(output), motion: motion.map(unretained), depth: depth.map(unretained), exposure: exposure?.texture.map(unretained),
            reactive: reactive.map(unretained), guides: guides, interval: interval, fence: Unmanaged.passUnretained(fence), view: view, vectors: vectors, content: content, pre_exposure: preExposure,
            color_mode: mode, motion_jittered: motionIncludesJitter ? 1 : 0, reset: restarts ? 1 : 0, exposed: exposure == nil ? 1 : 0)
    }
}

// --- [ENCODING]

extension PassGraph {
    public mutating func encode(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) throws(RenderingError) {
        let depth = shading_camera_depth(scale: frame.depthReversed ? 1 : -1, offset: 0, empty: 0, reciprocal: 1)
        let view = shading_camera_view(camera: shading_camera_pose(), depth: depth, jitter: frame.jitter)
        let content = try frame.inputRegion.map { region throws(RenderingError) in try reconstruction_region(region) } ?? reconstruction_region()
        let reads: [(any MTLTexture)?] = [frame.color, frame.depth, frame.motion, frame.reactiveMask, frame.exposure?.texture]
        try upscaler.stream.step(at: frame.time, after: frame.previousTime, through: &self) { scaler, restarts, graph throws(RenderingError) in
            try scaler.encode(reading: reads, into: frame.output, through: &graph) { fence, encode throws(RenderingError) in
                try unsafe encode(
                    reconstruction_frame(
                        frame.color, into: frame.output, fence: fence, restarts: restarts, motion: frame.motion, depth: frame.depth, exposure: frame.exposure, reactive: frame.reactiveMask, view: view,
                        motionScale: frame.motionScale, content: content, preExposure: frame.preExposure, motionIncludesJitter: frame.motionIncludesJitter))
            }
        }
    }

    public mutating func encode(_ frame: TemporalDenoiser.Frame, using denoiser: TemporalDenoiser) throws(RenderingError) {
        let view = shading_camera_view(frame.worldToView, frame.viewToClip, jitter: frame.jitter)
        let reads: [(any MTLTexture)?] = [
            frame.color, frame.depth, frame.motion, frame.diffuseAlbedo, frame.specularAlbedo, frame.normal, frame.roughness, frame.specularHitDistance, frame.denoiseStrengthMask,
            frame.transparencyOverlay, frame.reactiveMask, frame.exposure?.texture
        ]
        try denoiser.stream.step(at: frame.time, after: frame.previousTime, through: &self) { scaler, restarts, graph throws(RenderingError) in
            try scaler.encode(reading: reads, into: frame.output, through: &graph) { fence, encode throws(RenderingError) in
                let guides = unsafe reconstruction_guides(
                    diffuse_albedo: unretained(frame.diffuseAlbedo), specular_albedo: unretained(frame.specularAlbedo), normal: unretained(frame.normal), roughness: unretained(frame.roughness),
                    reflections: frame.specularHitDistance.map(unretained), strength: frame.denoiseStrengthMask.map(unretained), overlay: frame.transparencyOverlay.map(unretained))
                try withUnsafePointer(to: guides) { guides throws(RenderingError) in
                    try unsafe encode(
                        reconstruction_frame(
                            frame.color, into: frame.output, fence: fence, restarts: restarts, motion: frame.motion, depth: frame.depth, exposure: frame.exposure, reactive: frame.reactiveMask,
                            guides: guides, view: view, motionScale: frame.motionScale, preExposure: frame.preExposure))
                }
            }
        }
    }

    public mutating func encode(_ frame: FrameInterpolator.Frame, using interpolator: FrameInterpolator) throws(RenderingError) {
        let view = shading_camera_view(frame.worldToView, frame.viewToClip, jitter: frame.jitter)
        let content = try frame.inputRegion.map { region throws(RenderingError) in try reconstruction_region(region) } ?? reconstruction_region()
        let reads: [(any MTLTexture)?] = [frame.color, frame.depth, frame.motion, frame.previousColor, frame.overlay, frame.distortion]
        try interpolator.stream.step(at: frame.time, after: frame.previousTime, through: &self) { scaler, restarts, graph throws(RenderingError) in
            try scaler.encode(reading: reads, into: frame.output, through: &graph) { fence, encode throws(RenderingError) in
                let interval = unsafe reconstruction_interval(
                    previous: frame.previousColor.map(unretained), overlay: frame.overlay.map(unretained), distortion: frame.distortion.map(unretained),
                    seconds: Float(frame.time - frame.previousTime), overlay_composited: frame.overlayIncludesColor ? 1 : 0)
                try withUnsafePointer(to: interval) { interval throws(RenderingError) in
                    try unsafe encode(
                        reconstruction_frame(
                            frame.color, into: frame.output, fence: fence, restarts: restarts, motion: frame.motion, depth: frame.depth, interval: interval, view: view, motionScale: frame.motionScale,
                            content: content))
                }
            }
        }
    }
}

extension Pass {
    public static func upscale(_ source: any MTLTexture, to target: any MTLTexture, mode: reconstruction_color_mode = .linear) -> Self {
        .recorded("MetalFX spatial", filling: target) { graph throws(RenderingError) in
            let device = graph.commandQueue.device
            let scaler = try graph.shared { () throws(RenderingError) in try FrameScaler(on: device) }
            try scaler.encode(reading: [source], into: target, through: &graph) { fence, encode throws(RenderingError) in
                try unsafe encode(reconstruction_frame(source, into: target, fence: fence, mode: mode))
            }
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
        let columns = transform.columns
        self.init(previous_from_current: packed_float4x4(rows: (columns.0, columns.1, columns.2, columns.3)), first: numbers.lowerBound, count: UInt32(numbers.count), reactivity: reactivity)
    }
}

extension reconstruction_frame_motion {
    public init(_ camera: Camera, after previous: Camera? = nil, covering target: any MTLTexture, jitter: SIMD2<Float> = .zero) throws(RenderingError) {
        try self.init(camera, after: previous, over: SIMD2(target.width, target.height), jitter: jitter)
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

// --- [UPSCALING]

extension TemporalUpscaler {
    public func passes(_ frame: Frame, from camera: Camera, after previous: Camera? = nil, identifiers: (any MTLTexture)? = nil, moved objects: [reconstruction_object_motion] = []) throws(RenderingError) -> [Pass] {
        let (isReversed, isWhole) = (camera.order == .reversed, frame.motionScale == .one)
        try RenderingError.require(!frame.motionIncludesJitter && isWhole && frame.depthReversed == isReversed, .parameters)
        let view = try reconstruction_frame_motion(camera, after: previous, covering: frame.motion, jitter: frame.jitter)
        let results: [reconstruction_history_role: (any MTLTexture)?] = [.motion: frame.motion, .reactive: frame.reactiveMask]
        let moved = reconstruction_frame_history.live.plan(seeing: view, reading: [.depth: frame.depth, .identifiers: identifiers], moved: objects, writing: results.compactMapValues(\.self))
        return [.plan(moved), .upscale(frame, using: self)]
    }
}

// --- [GATHERING]

extension reconstruction_frame_history {
    public func plan(
        seeing view: reconstruction_frame_motion, reading pictures: [reconstruction_history_role: (any MTLTexture)?], moved objects: [reconstruction_object_motion] = [], writing results: [reconstruction_history_role: any MTLTexture] = [:],
        making made: Set<reconstruction_history_role> = [], seconds: Float? = nil, following stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let rows = objects.sorted { first, second in first.first < second.first }
        let moved: [reconstruction_history_role: Pass.Plan.Resource?] = rows.isEmpty ? [:] : [.objects: .array(rows)]
        let reading = pictures.mapValues { picture in picture.map { texture in Pass.Plan.Resource.texture(texture) } }.merging(moved) { _, rows in rows }
        var frame = self
        frame.accumulation.interval = seconds ?? accumulation.interval
        frame.view = reconstruction_frame_motion(current: view.current, previous: view.previous, objects: UInt32(clamping: rows.count))
        return Pass.Plan(unsafe reconstruction_history_plan, frame, reading: reading, writing: results.mapValues { texture in .texture(texture) }, making: made, stream: stream, library: .imaging)
    }
}

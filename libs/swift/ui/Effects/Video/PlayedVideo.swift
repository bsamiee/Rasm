public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PlayedVideo: ComputeEffect {
    private struct Settings: Equatable, Sendable {
        let record: imaging_video
        let roles: Set<imaging_video_role>

        static func == (left: Self, right: Self) -> Bool { left.roles == right.roles && identical(left.record, right.record) }
    }

    private static let driving: [imaging_video_role] = [.first_drive, .second_drive, .third_drive, .fourth_drive]

    public var path: Video_path = .vhs
    public var display: imaging_display = .television_27Inch
    public var view: Display_view? = nil
    public var yearsPerPicture: Float = 0
    public var later: (any MTLTexture)? = nil
    public var drives: [Field] = []
    public var tile: (any MTLTexture)? = nil
    public var wall: (any MTLTexture)? = nil
    public var clock: SimulationClock? = nil
    public var changes: (@Sendable (inout PlayedVideo, Double) -> Void)? = nil

    public var drivers: EffectDriver { .clock }

    public var withoutFlashes: Self {
        with { video in
            video.changes = { [changes] video, time in
                changes?(&video, time)
                video.view?.shutter = 0
            }
        }
    }

    private var frames: SimulationClock {
        let raster = path.standard.raster
        return clock ?? SimulationClock(stepsPerSecond: raster.lines > 0 ? 1 / (Double(raster.line) * Double(raster.lines)) : 60_000 / 1001)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (light, encoding) = try textures.working(in: shading_color_encoding(primaries: .rec709, transfer: .linear), of: frame, into: &graph)
        try RenderingError.require(drives.count <= Self.driving.count, .capacity(drives.count, limit: Self.driving.count))
        let changed = { @Sendable (time: Double) -> PlayedVideo in with { [changes] video in changes?(&video, time) } }
        let stated = { @Sendable (drives: [any MTLTexture], step: SimulationStep, picture: any MTLTexture, stream: Pass.Plan.Stream?) -> Pass.Plan in
            let time = frame.context.looped(step.time)
            return changed(time).plan(of: light, drivenBy: drives, at: time, step, into: picture, on: stream)
        }
        let (standingIn, isChanging) = (drives.map { _ in light }, changes != nil)
        let answered = Mutex<(settings: Settings, past: Pass.Plan.Past)?>(nil)
        let past = { @Sendable (step: SimulationStep) -> Pass.Plan.Past? in
            let video = changed(frame.context.looped(step.time))
            let settings = Settings(record: video.record(over: light, at: 0, step), roles: Set(video.reading(light, drivenBy: standingIn).keys))
            let held = answered.withLock { answered in answered.flatMap { answered in answered.settings == settings ? answered.past : nil } }
            let asked = held ?? (try? stated(standingIn, step, light, nil).past)
            asked.map { past in answered.withLock { answered in answered = (settings, past) } }
            return asked.map { past in Pass.Plan.Past(pictures: past.pictures, carried: isChanging ? past.carried : 0) }
        }
        let shown = try textures.streamed(Self.self, for: light.pixelFormat, like: light, by: frames, reading: drives, decidedBy: past, in: frame, into: &graph) { step, picture, stream, drives, _ in
            stated(drives, step, picture, stream)
        }
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func record(over light: any MTLTexture, at time: Double, _ step: SimulationStep) -> imaging_video {
        var played = imaging_video()
        (played.path, played.display) = (path, imaging_display_fitted(display, Float(light.width), Float(light.height)))
        (played.view, played.seconds, played.interval, played.wear) = (view ?? Display_view(), time, Float(step.seconds), yearsPerPicture)
        return played
    }

    private func reading(_ light: any MTLTexture, drivenBy drives: [any MTLTexture]) -> [imaging_video_role: any MTLTexture] {
        let own: [imaging_video_role: (any MTLTexture)?] = [path.standard.raster.lines > 0 ? .picture : .shown: light, .later: later, .tile: tile, .wall: wall]
        return own.compactMapValues(\.self).merging(zip(Self.driving, drives)) { own, _ in own }
    }

    private func plan(
        of light: any MTLTexture, drivenBy drives: [any MTLTexture], at time: Double, _ step: SimulationStep, into picture: any MTLTexture, on stream: Pass.Plan.Stream?
    ) -> Pass.Plan {
        unsafe Pass.Plan(
            imaging_video_plan, record(over: light, at: time, step), size: SIMD2(light.width, light.height), reading: reading(light, drivenBy: drives).mapValues { .texture($0) },
            writing: [.seen: .texture(picture)], stream: stream, step: step.index, library: .imaging)
    }
}

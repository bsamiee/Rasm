internal import Containers
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PlayedVideo: ComputeEffect {
    private struct Settings: Equatable, Sendable {
        let record: imaging_video
        let roles: Set<imaging_video_role>

        static func == (left: Self, right: Self) -> Bool { left.roles == right.roles && identical(left.record, right.record) }
    }

    private static let driving: [imaging_video_role] = [.first_drive, .second_drive, .third_drive, .fourth_drive]

    public var path: imaging_video_path = .vhs
    public var display: imaging_display = .television_27Inch
    public var view: imaging_display_viewing? = nil
    public var yearsPerPicture: Float = 0
    public var later: FieldPicture? = nil
    public var drives: [Field] = []
    public var tile: FieldPicture? = nil
    public var wall: FieldPicture? = nil
    public var clock: SimulationClock? = nil
    public var changes: EffectChanges<PlayedVideo>? = nil

    public var drivers: EffectDriver { EffectDriver(drives.map(\.drivers) + [.clock, [later, tile, wall].compactMap(\.self).drivers]) }

    public var withoutFlashes: Self {
        with { video in
            video.changes = EffectChanges { [changes] video, time in
                changes?(&video, at: time)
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
        let changed = { @Sendable (time: Double) -> PlayedVideo in with { [changes] video in changes?(&video, at: time) } }
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_video_role: any MTLTexture] {
            let video = changed(frame.context.looped(frame.context.time))
            let drawn = try video.drives.map { field throws(RenderingError) in try graph.picture(of: field, over: textures, format: .rgba16Float, in: frame) }
            let beside: [imaging_video_role: (any MTLTexture)?] = [
                .later: try graph.texture(laying: video.later, as: encoding, over: textures, in: frame),
                .tile: try textures.leveled(graph.texture(of: video.tile, as: encoding, over: textures, in: frame), into: &graph),
                .wall: try graph.texture(laying: video.wall, as: encoding, atAnySize: true, over: textures, in: frame)
            ]
            return beside.compactMapValues(\.self).merging(zip(Self.driving, drawn)) { own, _ in own }
        }
        let stated = { @Sendable (read: [imaging_video_role: any MTLTexture]?, step: SimulationStep, picture: any MTLTexture, stream: Pass.Plan.Stream?) -> Pass.Plan in
            let time = frame.context.looped(step.time)
            let video = changed(time)
            return video.plan(of: light, beside: read ?? Dictionary(uniqueKeysWithValues: video.roles.map { role in (role, light) }), at: time, step, into: picture, on: stream)
        }
        let isChanging = changes != nil
        let answered = Mutex<(settings: Settings, past: Pass.Plan.Past)?>(nil)
        let past = { @Sendable (step: SimulationStep) -> Pass.Plan.Past? in
            let video = changed(frame.context.looped(step.time))
            let settings = Settings(record: video.record(over: light, at: 0, step), roles: video.roles)
            let held = answered.withLock { answered in answered.flatMap { answered in answered.settings == settings ? answered.past : nil } }
            let asked = held ?? (try? stated(nil, step, light, nil).past)
            asked.map { past in answered.withLock { answered in answered = (settings, past) } }
            return asked.map { past in Pass.Plan.Past(pictures: past.pictures, carried: isChanging ? past.carried : 0) }
        }
        let shown = try textures.streamed(Self.self, for: .init(light.pixelFormat), like: light, by: frames, reading: read(in:_:), decidedBy: past, in: frame, into: &graph) {
            step, picture, stream, read, _ in stated(read, step, picture, stream)
        }
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func record(over light: any MTLTexture, at time: Double, _ step: SimulationStep) -> imaging_video {
        var played = imaging_video()
        (played.path, played.display) = (path, imaging_display_fitted(display, Float(light.width), Float(light.height)))
        (played.view, played.seconds, played.interval, played.wear) = (view ?? imaging_display_viewing(), time, Float(step.seconds), yearsPerPicture)
        return played
    }

    private var roles: Set<imaging_video_role> {
        let own: [imaging_video_role: FieldPicture?] = [.later: later, .tile: tile, .wall: wall]
        return Set(own.compactMapValues(\.self).keys).union(Self.driving.prefix(drives.count))
    }

    private func plan(
        of light: any MTLTexture, beside pictures: [imaging_video_role: any MTLTexture], at time: Double, _ step: SimulationStep, into picture: any MTLTexture, on stream: Pass.Plan.Stream?
    ) -> Pass.Plan {
        let reading = pictures.merging([path.standard.raster.lines > 0 ? .picture : .shown: light]) { _, light in light }
        return Pass.Plan(
            unsafe imaging_video_plan, record(over: light, at: time, step), size: SIMD2(light.width, light.height), reading: reading.mapValues { .texture($0) }, writing: [.seen: .texture(picture)],
            stream: stream, step: step.index, library: .imaging)
    }
}

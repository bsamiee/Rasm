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
    private enum CodingKeys: CodingKey { case path, display, view, yearsPerPicture, later, drives, tile, wall, clock }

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

    private var pictures: [FieldPicture] { [later, tile, wall].compactMap(\.self) }
    public var drivers: EffectDriver { drives.drivers.union([.clock, pictures.drivers]) }
    public var authoredColors: [EffectColor] { drives.authoredColors + pictures.authoredColors }

    public var withoutFlashes: Self {
        let recipe = changes.map { changes in
            EffectChanges<Self> { video, time in
                changes(&video, at: time)
                video = video.steadied
            }
        }
        return steadied.with { video in video.changes = recipe }
    }

    private var steadied: Self { with { video in video.view = (view ?? imaging_display_view(display)).unshuttered } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let video = moved(at: frame.context.time, in: frame.context)
        let crowded = RenderingError.Refusal.count(video.drives.count, within: 0...Self.driving.count, at: "drives")
        let parts: [[RenderingError.Refusal]] = [[crowded].compactMap(\.self), video.path.refusals, video.display.refusals, video.view?.refusals ?? []]
        return Array(parts.joined())
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (light, encoding) = try textures.working(in: shading_color_encoding(primaries: .rec709, transfer: .linear), of: frame, into: &graph)
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_video_role: any MTLTexture] {
            let video = moved(at: frame.context.time, in: frame.context)
            let driven = try video.driven().mapValues { field throws(RenderingError) in try graph.picture(of: field, over: textures, format: .rgba16Float, in: frame) }
            let beside: [imaging_video_role: (any MTLTexture)?] = [
                .later: try graph.texture(laying: video.later, as: encoding, over: textures, in: frame),
                .tile: try graph.leveled(graph.texture(of: video.tile, as: encoding, over: textures, in: frame)),
                .wall: try graph.texture(laying: video.wall, as: encoding, atAnySize: true, over: textures, in: frame)
            ]
            return beside.compactMapValues(\.self).merging(driven) { own, _ in own }
        }
        let stated = { @Sendable (read: [imaging_video_role: any MTLTexture]?, step: SimulationStep, picture: any MTLTexture, stream: Pass.Plan.Stream?) throws(RenderingError) -> Pass.Plan in
            let video = moved(at: step.time, in: frame.context)
            let standing = Dictionary(uniqueKeysWithValues: try video.roles().map { role in (role, light) })
            return video.plan(of: light, beside: read ?? standing, at: frame.context.looped(step.time), step, into: picture, on: stream)
        }
        let answered = Mutex<(settings: Settings, past: Pass.Plan.Past)?>(nil)
        let past = { @Sendable [isChanging = changes != nil] (step: SimulationStep) throws(RenderingError) -> Pass.Plan.Past in
            let video = moved(at: step.time, in: frame.context)
            let settings = Settings(record: video.record(over: light, at: 0, step), roles: try video.roles())
            let held = answered.withLock { answered in answered.flatMap { answered in answered.settings == settings ? answered.past : nil } }
            let asked =
                switch held {
                case let held?: held
                case nil: try stated(nil, step, light, nil).past
                }
            answered.withLock { answered in answered = (settings, asked) }
            return Pass.Plan.Past(pictures: asked.pictures, carried: isChanging ? asked.carried : 0)
        }
        let shown = try textures.streamed(Self.self, for: .init(light.pixelFormat), like: light, by: frames(in: frame), reading: read(in:_:), decidedBy: past, in: frame, into: &graph) {
            step, picture, stream, read, _ throws(RenderingError) in try stated(read, step, picture, stream)
        }
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func moved(at time: Double, in context: EffectContext) -> Self { with { [changes] video in changes?(&video, at: context.looped(time)) } }

    private func frames(in frame: EffectFrame) throws(RenderingError) -> SimulationClock {
        let raster = path.standard.raster
        let period = raster.lines > 0 ? Double(raster.line) * Double(raster.lines) : frame.context.frameTiming?.nominalInterval ?? (1 / SimulationClock().stepsPerSecond)
        try RenderingError.require(clock != nil || period.isFinite && period > 0, .unfit, at: "path.standard.raster", stating: "Lines of a raster take a finite time above 0")
        return clock ?? SimulationClock(stepsPerSecond: 1 / period)
    }

    private func record(over light: any MTLTexture, at time: Double, _ step: SimulationStep) -> imaging_video {
        var played = imaging_video()
        (played.path, played.display) = (path, imaging_display_fitted(display, Float(light.width), Float(light.height)))
        (played.view, played.seconds, played.interval, played.wear) = (view ?? imaging_display_viewing(), time, Float(step.seconds), yearsPerPicture)
        return played
    }

    private func driven() throws(RenderingError) -> [imaging_video_role: Field] {
        try RenderingError.require(count: drives.count, within: 0...Self.driving.count, at: "drives")
        return Dictionary(uniqueKeysWithValues: zip(Self.driving, drives))
    }

    private func roles() throws(RenderingError) -> Set<imaging_video_role> {
        let own: [imaging_video_role: FieldPicture?] = [.later: later, .tile: tile, .wall: wall]
        return try Set(own.compactMapValues(\.self).keys).union(driven().keys)
    }

    private func plan(
        of light: any MTLTexture, beside pictures: [imaging_video_role: any MTLTexture], at time: Double, _ step: SimulationStep, into picture: any MTLTexture, on stream: Pass.Plan.Stream?
    ) -> Pass.Plan {
        let reading = pictures.merging([path.standard.raster.lines > 0 ? .picture : .shown: light]) { _, light in light }
        return Pass.Plan(
            unsafe imaging_video_plan, record(over: light, at: time, step), size: SIMD2(light.width, light.height), reading: .pictures(reading), writing: [.seen: .texture(picture)], stream: stream,
            step: step.index, library: .imaging)
    }
}

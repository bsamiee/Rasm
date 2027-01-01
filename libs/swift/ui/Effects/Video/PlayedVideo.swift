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

    private var steadied: Self { with { video in video.view = display.viewed(from: view).unshuttered } }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let video = with { video in changes?(&video, at: frame.context.looped(frame.context.time)) }
        let crowded = RenderingError.Refusal.count(video.drives.count, within: imaging_video.driveCount, at: "drives")
        return [crowded].compactMap(\.self) + video.path.refusals + video.display.refusals + video.display.viewed(from: video.view).refusals
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let clock = try frames(in: frame)
        let sample = changes?.recording(self, in: frame.context, by: clock)
        let (light, encoding) = try textures.working(in: shading_color_encoding(primaries: .rec709, transfer: .linear), of: frame, into: &graph)
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_video_role: Pass.Plan.Resource] {
            let video = sample?(frame.context.time) ?? self
            try RenderingError.require(count: video.drives.count, within: imaging_video.driveCount, at: "drives")
            return try imaging_video.inputs(
                drives: video.drives.map { field throws(RenderingError) in try graph.picture(of: field, over: textures, format: .rgba16Float, in: frame) },
                later: graph.texture(laying: video.later, as: encoding, over: textures, in: frame), tile: graph.leveled(graph.texture(of: video.tile, as: encoding, over: textures, in: frame)),
                wall: graph.texture(laying: video.wall, as: encoding, atAnySize: true, over: textures, in: frame))
        }
        let answered = Mutex<(record: imaging_video, inputs: (Int, Bool, Bool, Bool), past: Pass.Plan.Past)?>(nil)
        let past = { @Sendable (step: SimulationStep) throws(RenderingError) -> Pass.Plan.Past in
            let video = sample?(step.time) ?? self
            let record = video.record(over: light, at: 0, step)
            let inputs = (video.drives.count, video.later != nil, video.tile != nil, video.wall != nil)
            let cached = answered.withLock { held in held.flatMap { entry in entry.inputs == inputs && identical(entry.record, record) ? entry.past : nil } }
            switch cached {
            case let past?: return past
            case nil:
                var shown = record
                shown.seconds = frame.context.looped(step.time)
                let asked = try shown.plan(of: light, reading: video.inputs(over: light), into: light, step: step.index).past
                let past = Pass.Plan.Past(pictures: asked.pictures, carried: sample == nil ? 0 : asked.carried)
                answered.withLock { held in held = (record, inputs, past) }
                return past
            }
        }
        let shown = try textures.streamed(Self.self, for: .init(light.pixelFormat), like: light, by: clock, reading: read(in:_:), decidedBy: past, in: frame, into: &graph) {
            step, picture, stream, read, _ throws(RenderingError) in
            let video = sample?(step.time) ?? self
            let record = video.record(over: light, at: frame.context.looped(step.time), step)
            let inputs =
                switch read {
                case let inputs?: inputs
                case nil: try video.inputs(over: light)
                }
            return record.plan(of: light, reading: inputs, into: picture, on: stream, step: step.index)
        }
        try textures.present(shown.picture, as: encoding, in: frame, into: &graph)
    }

    private func frames(in frame: EffectFrame) throws(RenderingError) -> SimulationClock {
        let raster = path.standard.raster
        let period = raster.lines > 0 ? Double(raster.line) * Double(raster.lines) : frame.context.frameTiming?.nominalInterval ?? (1 / SimulationClock().stepsPerSecond)
        try RenderingError.require(period.isFinite && period > 0, .unfit, at: "path.standard.raster", stating: "Lines of a raster take a finite time above 0")
        return clock ?? SimulationClock(stepsPerSecond: 1 / period)
    }

    private func record(over light: any MTLTexture, at time: Double, _ step: SimulationStep) -> imaging_video {
        imaging_video(
            path: path, display: imaging_display_fitted(display, Float(light.width), Float(light.height)), view: display.viewed(from: view), seconds: time, interval: Float(step.seconds),
            wear: yearsPerPicture)
    }

    private func inputs(over light: any MTLTexture) throws(RenderingError) -> [imaging_video_role: Pass.Plan.Resource] {
        try RenderingError.require(count: drives.count, within: imaging_video.driveCount, at: "drives")
        return try imaging_video.inputs(drives: drives.map { _ in light }, later: later.map { _ in light }, tile: tile.map { _ in light }, wall: wall.map { _ in light })
    }
}

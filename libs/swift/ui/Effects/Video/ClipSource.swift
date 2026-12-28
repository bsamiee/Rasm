public import Imaging
public import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class ClipSource: FieldSource {
    public enum Reading: Hashable, Sendable {
        case picture
        case motion
    }

    private struct Place: Hashable, Sendable {
        let clip: ObjectIdentifier
        let time: Duration
    }

    private final class Shown: Sendable {
        private let pair = Mutex<[ClipDecoder.Frame]>([])

        func following(_ frame: ClipDecoder.Frame?) -> [ClipDecoder.Frame] {
            pair.withLock { pair in
                pair = frame.map { frame in pair.last?.time == frame.time ? pair : Array(pair.suffix(1)) + [frame] } ?? pair
                return pair
            }
        }
    }

    private static let before: Duration = .microseconds(2)

    public let clip: ClipDecoder
    public let start: Double
    public let speed: Double
    public let fit: picture_fit
    public let flow: Imaging_flow

    public init(_ clip: ClipDecoder, start: Double = 0, speed: Double = 1, fit: picture_fit = .covering, flow: Imaging_flow = .footage) {
        (self.clip, self.start, self.speed, self.fit, self.flow) = (clip, start, speed, fit, flow)
    }

    public var drivers: EffectDriver { .clock }

    public static func == (left: ClipSource, right: ClipSource) -> Bool { left === right }

    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    // --- [FRAMES]

    public var sound: ClipSound {
        var sound = clip.sound
        (sound.start, sound.speed) = (.seconds(start), speed)
        return sound
    }

    private func place(at time: Double) -> Duration { .seconds(max(0, start + speed * time)) }

    private func frame(at time: Duration) throws(RenderingError) -> ClipDecoder.Frame? {
        switch SubmissionWaits.current {
        case let submission?: try submission.value(for: Place(clip: ObjectIdentifier(clip), time: time)) { [clip] () async throws(RenderingError) in try await clip.exactFrame(at: time) }
        case nil: try clip.frame(at: time)
        }
    }

    private func frames(at time: Double, for reading: Reading, in shown: Shown) throws(RenderingError) -> [ClipDecoder.Frame] {
        let frames = try shown.following(frame(at: place(at: time)))
        switch (reading, SubmissionWaits.current, frames.last?.time) {
        case (.motion, .some, let latest?) where frames.count == 1 && latest > .zero:
            _ = try shown.following(frame(at: latest - Self.before))
            return shown.following(frames.last)
        default: return frames
        }
    }

    // --- [READING]

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let session = textures.session.shared.instance(ObjectIdentifier(self))
        let shown = try session.resources(of: Shown.self, for: ObjectIdentifier(self), in: graph) { _ in Shown() }
        let frames = try frames(at: frame.context.time, for: reading, in: shown)
        switch (reading, frames.last) {
        case (.picture, let latest?): return .picture(.texture(try light(of: latest, session: session, into: &graph), holds: .data), fit: fit, across: .transparentBlack, down: .transparentBlack)
        case (.motion, let latest?) where frames.count == 2: return try moved(from: frames[0], to: latest, session: session, into: &graph)
        case (.picture, nil), (.motion, _): return .value(0)
        }
    }

    private func light(of frame: ClipDecoder.Frame, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let picture = frame.picture
        let kept = try session.resources(of: Reading.self, for: frame.time, in: graph) { allocator throws(RenderingError) in
            PreparedTextures([try allocator.texture(width: picture.texture.width, height: picture.texture.height, pixelFormat: .rgba16Float, label: "Effects.Clip.Light")])
        }
        let space = PixelColorSpace.allCases.first { space in space.cgColorSpace?.name == picture.colorSpace?.name } ?? .extendedLinearSRGB
        let color = ImagePresentation.ColorMapping(from: metal_pixel_encoding(space: space, alpha: picture.alpha), to: metal_pixel_encoding(space: .extendedLinearSRGB, alpha: .straight))
        try kept.fill(in: &graph, label: "Effects.Clip.Light", ImagePresentation.copy(picture.texture, into: kept.textures[0], color: color))
        return kept.textures[0]
    }

    private func moved(from first: ClipDecoder.Frame, to second: ClipDecoder.Frame, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let (width, height) = (second.picture.texture.width, second.picture.texture.height)
        let kept = try session.resources(of: Imaging_flow.self, for: (first.time, second.time), in: graph) { allocator throws(RenderingError) in
            PreparedTextures([try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Effects.Clip.Motion")])
        }
        try kept.fill(in: &graph, label: "Effects.Clip.Motion", [.plan(flow.plan(from: first.picture.texture, to: second.picture.texture, forward: kept.textures[0]))])
        let seconds = (second.time - first.time) / .seconds(1)
        let pace = Float(speed / (seconds * Double(min(width, height))))
        let field = { (lanes: Range<Int>, scale: Float) in
            Field.picture(.texture(kept.textures[0]), fit: self.fit, across: .transparentBlack, down: .transparentBlack, scale: scale, lanes: lanes)
        }
        return field(0..<2, pace).combined(.product, with: field(2..<3, 1).combined(.greatest, with: .value(0)))
    }
}

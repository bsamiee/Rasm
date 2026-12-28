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

    private struct Shown: Sendable {
        var exact: (time: Double, frame: ClipDecoder.Frame)?
        var pair: [ClipDecoder.Frame] = []

        mutating func following(_ frame: ClipDecoder.Frame) -> [ClipDecoder.Frame] {
            pair = pair.last?.time == frame.time ? pair : Array(pair.filter { held in held.time < frame.time }.suffix(1)) + [frame]
            return pair
        }
    }

    public let clip: ClipDecoder
    public let start: Double
    public let speed: Double
    public let fit: picture_fit
    public let flow: Imaging_flow
    private let shown = Mutex(Shown())

    public init(_ clip: ClipDecoder, start: Double = 0, speed: Double = 1, fit: picture_fit = .covering, flow: Imaging_flow = .footage) {
        (self.clip, self.start, self.speed, self.fit, self.flow) = (clip, start, speed, fit, flow)
    }

    public var drivers: EffectDriver { .clock }

    public static func == (left: ClipSource, right: ClipSource) -> Bool { left === right }

    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    // --- [FRAMES]

    private func place(at time: Double) -> Duration { .seconds(max(0, start + speed * time)) }

    public func ready(for time: Double) async throws(RenderingError) {
        let frame = try await clip.exactFrame(at: place(at: time))
        shown.withLock { held in held.exact = (time, frame) }
    }

    private func frames(at time: Double) throws(RenderingError) -> [ClipDecoder.Frame] {
        let exact = shown.withLock { held in held.exact.flatMap { exact in exact.time == time ? exact.frame : nil } }
        let frame = try exact == nil ? clip.frame(at: place(at: time)) : exact
        return shown.withLock { held in frame.map { frame in held.following(frame) } ?? held.pair }
    }

    // --- [READING]

    public func field(_ reading: Reading, of textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Field {
        let frames = try frames(at: frame.context.time)
        let session = textures.session.shared.instance(ObjectIdentifier(self))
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

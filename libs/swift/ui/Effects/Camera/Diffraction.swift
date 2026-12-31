internal import Containers
internal import CoreGraphics
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Diffraction: RenderedEffect {
    @TaggedCodable(tag: "kind") public enum Size: Equatable, Sendable {
        case ring(_ size: EffectLength)
        case lens(_ lens: imaging_lens)
    }

    public var size: Size = .ring(.share(2.0 / 1080))
    public var reach: EffectLength = .share(32.0 / 1080)
    public var look: imaging_diffraction = .needles
    public var share: Float = 1
    public var threshold: Float = 0

    private var unbounded: RenderingError { .refused(.init(.unfit, at: "reach", stating: "A star of diffraction reaches a finite length")) }

    private func star(over picture: CGSize, in frame: EffectFrame) -> imaging_diffraction {
        let pixel = 1 / frame.pixels(1)
        let side = max(Double(min(picture.width, picture.height)), pixel)
        var star = look
        switch size {
        case .ring(let length): star.radius = Float(frame.points(length) / side)
        case .lens(let lens): star = imaging_diffraction_through(look, lens, Float(Double(picture.height) / side))
        }
        star.scale = Float(side / pixel)
        star.iris.circumradius = imaging_iris_circumradius(star.iris.blades, star.iris.roundness)
        return star
    }

    // --- [VIEWS]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let stated = star(over: frame.bounds.size, in: frame)
        let pixel = 1 / frame.pixels(1)
        let star = stated.held.with { star in
            star.radius = max(star.radius, 1 / star.scale)
            star.scale *= Float(pixel)
        }
        let (length, bare) = (frame.points(reach), imaging_lens_glass_bare(stated.glass))
        let reach = length.isFinite ? max(length, 0) : 0
        let across = reach * Double(star.iris.squeeze)
        var view = star.view
        let steps = (max(across, reach) / (2 * pixel)).rounded(.up)
        let taps = UInt32(exactly: min(steps, Double(frame.reads(passes: Int(view.rays)))))
        (view.taps, view.threshold) = (taps ?? 0, threshold)
        return EffectDraw(
            view, payload: RecordRows(star.rows(for: view, within: Float(reach), share: imaging_convolution.held(share, at: \.share))), reach: CGSize(width: across, height: reach), dithers: true,
            refusal: length.isFinite && taps != nil ? bare ? nil : .textureInputs : unbounded, refusals: stated.refusals + imaging_convolution.refusals(of: share, at: \.share))
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let texels = frame.pixels(reach)
        try RenderingError.require(texels.isFinite, unbounded)
        let side = 2 * Int(min(max(texels.rounded(.up), 0), Double(imaging_diffraction_ring_limit / 2))) + 1
        var star = star(over: frame.size(of: source), in: frame).held
        star.gamut = frame.context.destination.stored(in: source.pixelFormat).linear.displayEncoding.gamut
        let spread = try textures.session.prepared(of: Self.self, for: .init(ComputeEffectSession.RecordKey(star), side), into: &graph) { allocator throws(RenderingError) in
            try allocator.texture(width: side, height: side, pixelFormat: .rgba32Float, label: "Diffraction.Star")
        } filling: { [star] spread, _ throws(RenderingError) in
            [.plan(star.plan(into: spread))]
        }
        let convolution = imaging_convolution(width: UInt32(side), height: UInt32(side), across: .clamp, down: .clamp, threshold: threshold, share: share, lanes: .light).held
        try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in [.plan(convolution.plan(of: input, spread: spread.held, version: spread.revision, into: output))] }
    }
}

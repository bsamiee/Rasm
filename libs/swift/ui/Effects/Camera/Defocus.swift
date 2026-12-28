internal import Foundation
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Defocus: RenderedEffect {
    public var radius: EffectLength = .share(0.006)
    public var aperture: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 1)
    public var highlights: Float = 0

    public var appliesLimit: Bool { true }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let radius = Float(frame.points(radius))
        let record = imaging_defocus_view(radius: radius, widest: abs(radius), pupil: aperture.pupil, highlights: min(max(highlights, 0), 12), scale: 1)
        return EffectDraw(CameraFunction.defocus, record, reach: .square(abs(radius) * lens_reach(record.pupil)), spread: .zero)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let radius = Float(min(max(frame.points(radius) * share.value / frame.height(of: source), -1), 1))
        let record = imaging_defocus(through: Lens(pupil: aperture.pupil), radius: radius, limit: abs(radius), highlights: min(max(highlights, 0), 12))
        let measures = [imaging_defocus_role.share: share.picture].compactMapValues(\.self)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(record.plan(of: input, reading: measures, into: output))]
        }
    }
}

@MemberwiseInit(.public) public struct LensDefocus: ComputeEffect {
    public var depth: any MTLTexture
    public var focus: Lens_focus
    public var aperture: Aperture = Aperture()
    public var projection: shading_camera_lens = .init()
    public var glass: Lens_glass = .clear
    public var sharp: SIMD2<Float> = .zero
    public var strength: SIMD2<Float> = .one
    public var channels: SIMD4<Float> = .one
    public var limit: EffectLength = .share(0.05)
    public var highlights: Float = 0
    public var detail: Float = 10
    public var highlightDetail: Float = 32
    public var opening: (any MTLTexture)? = nil
    public var behind: (any MTLTexture)? = nil
    public var grain: (any MTLTexture)? = nil

    public var appliesLimit: Bool { true }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let share = try textures.share(in: frame, into: &graph)
        let lens = Lens(projection: projection, focus: focus, pupil: aperture.pupil, exposure: .init())
        let record = imaging_defocus(
            through: lens, glass: glass, sharp: sharp, strength: strength * Float(share.value), channels: channels, limit: Float(min(max(frame.points(limit) / frame.height(of: source), 0), 1)),
            highlights: min(max(highlights, 0), 12), detail: min(max(detail, 4), Float(imaging_defocus.detailLimit)),
            highlightDetail: min(max(highlightDetail, 0), Float(imaging_defocus.detailLimit)), time: Float(frame.context.time))
        let measures: [imaging_defocus_role: (any MTLTexture)?] = [.depth: depth, .share: share.picture, .aperture: opening, .behind: behind, .grain: grain]
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(record.plan(of: input, reading: measures.compactMapValues(\.self), into: output))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Defocus {
    public static var defocus: Self { Self() }
    public static func defocus(radius: EffectLength) -> Self { Self(radius: radius) }
}

extension Lens { fileprivate init(pupil: Lens_pupil) { self.init(projection: .init(), focus: .init(), pupil: pupil, exposure: .init()) } }

extension EffectFrame { fileprivate func height(of picture: any MTLTexture) -> Double { Double(picture.height) * Double(context.pixelLength) } }

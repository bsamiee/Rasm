public import CoreGraphics
public import EffectsLayout
public import Foundation
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GEOMETRIES]

public protocol PictureGeometry: Sendable {
    static var code: effect_transition_geometry { get }

    var bytes: Data { get }

    init(of transition: effect_transition)

    func place(in transition: inout effect_transition)
}

public protocol LayerGeometry: PictureGeometry { static var view: String { get } }

internal protocol SheetGeometry: PictureGeometry, BitwiseCopyable { static var member: WritableKeyPath<effect_transition, Self> & Sendable { get } }

public struct FlatGeometry: LayerGeometry {
    public static let code = effect_transition_geometry.flat
    public static let view = "effect_transition_flat_view"

    public var bytes: Data { Data() }

    public init() {}

    public init(of _: effect_transition) {}

    public func place(in _: inout effect_transition) {}
}

// --- [FIELDS]

public struct TransitionFieldGrid: Equatable, Sendable {
    public let columns: Int
    public let rows: Int
    internal let vectors: [SIMD2<Float>]

    public init?(columns: Int, rows: Int, vectors: [SIMD2<Float>]) {
        switch (columns, rows) {
        case (1..., 1...) where rows == vectors.count / columns && vectors.count.isMultiple(of: columns) && vectors.count <= Int(Int32.max / 2):
            self.columns = columns
            self.rows = rows
            self.vectors = vectors.map { vector in .zero.replacing(with: vector, where: simd_abs(vector) .<= .greatestFiniteMagnitude) }
        default: return nil
        }
    }

    public init?(columns: Int, rows: Int, values: [Float]) { self.init(columns: columns, rows: rows, vectors: values.map { value in SIMD2(value, 0) }) }
}

public enum TransitionGuide: Equatable, Sendable {
    case field(Field, influence: Float = 0.35)
    case sampled(TransitionFieldGrid, influence: Float = 1)
    case light(first: Float, last: Float, influence: Float = 0.35)
}

// --- [TRANSITION]

public struct PictureTransition<Geometry: PictureGeometry>: Sendable {
    private struct Paint: Equatable, Sendable {
        let place: WritableKeyPath<effect_transition, SIMD4<Float>> & Sendable
        let color: EffectColor

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.place == rhs.place && lhs.color == rhs.color }
    }

    public var scene: effect_transition_scene
    public var geometry: Geometry
    public var guide: TransitionGuide? = nil
    public var motion: TransitionFieldGrid? = nil
    public var density: Field? = nil
    public var light: LayerLamp? = nil
    public var measuresPoints = false
    public var followsLayoutDirection = true
    private var paints: [Paint] = []

    public init(_ geometry: Geometry, scene: effect_transition_scene = .init()) { (self.scene, self.geometry) = (scene, geometry) }

    public init?(_ transition: effect_transition) {
        switch transition.geometry {
        case Geometry.code: self.init(preset: transition)
        default: return nil
        }
    }

    fileprivate init(preset: effect_transition) { self.init(Geometry(of: preset), scene: preset.scene) }

    public func painting(_ place: WritableKeyPath<effect_transition, SIMD4<Float>> & Sendable, _ color: EffectColor) -> Self {
        with { transition in transition.paints = paints.filter { paint in !(paint.place == place) } + [Paint(place: place, color: color)] }
    }

    public var drivers: EffectDriver { guide?.field?.isMoving == true ? .clock : [] }
    public var authoredColors: [EffectColor] { [light?.color].compactMap(\.self) + paints.map(\.color) }
    public var duration: TimeInterval? { scene.timing.seconds > 0 ? TimeInterval(scene.timing.seconds) : nil }

    // --- [RECORD]

    public var record: effect_transition {
        var record = effect_transition()
        (record.scene, record.geometry) = (scene, Geometry.code)
        geometry.place(in: &record)
        return record
    }

    internal func stated(in stage: TransitionStage) -> effect_transition {
        let (budget, context) = (stage.frame.budget, stage.frame.context)
        let scaled = { (count: UInt32) in UInt32(max(1, (Double(count) * budget.sampleScale).rounded())) }
        let lamp = light?.seen(from: stage.frame.bounds.size, in: context)
        var record = paints.reduce(into: self.record) { record, paint in record[keyPath: paint.place] = paint.color.light(at: paint.place, in: context) }
        (record.scene.timing.progress, record.scene.timing.rate) = (Float(stage.progress), Float(stage.rate ?? duration.map { seconds in 1 / seconds } ?? 1))
        (record.scene.frame.taps, record.scene.camera.steps) = (scaled(scene.frame.taps), scaled(scene.camera.steps))
        record.scene.frame.index = stage.frameNumber
        record.scene.frame.side = measuresPoints ? Float(stage.extent.min()) : scene.frame.side
        record.scene.frame.mirrored = followsLayoutDirection && context.isRTL ? 1 : scene.frame.mirrored
        (record.scene.light.direction, record.scene.light.color) = (lamp?.direction ?? scene.light.direction, lamp?.color ?? record.scene.light.color)
        (record.scene.wipe.light, record.scene.wipe.influence) = (guide?.levels ?? scene.wipe.light, guide?.influence ?? scene.wipe.influence)
        return record
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private let premultiplied: [PartialKeyPath<effect_transition> & Sendable] = [
    \.scene.frame.surround, \.scene.fronts.0.emission, \.scene.fronts.1.emission, \.scene.fronts.2.emission, \.scene.fronts.3.emission
]

extension EffectColor {
    fileprivate func light(at place: PartialKeyPath<effect_transition> & Sendable, in context: EffectContext) -> SIMD4<Float> {
        let light = sRGB(in: context)
        return premultiplied.contains { weighted in weighted == place } ? SIMD4(light.x * light.w, light.y * light.w, light.z * light.w, light.w) : light
    }
}

extension PictureTransition: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        identical(lhs.scene, rhs.scene) && lhs.geometry.bytes == rhs.geometry.bytes && (lhs.guide, lhs.motion, lhs.density, lhs.light, lhs.paints) == (rhs.guide, rhs.motion, rhs.density, rhs.light, rhs.paints)
            && (lhs.measuresPoints, lhs.followsLayoutDirection) == (rhs.measuresPoints, rhs.followsLayoutDirection)
    }
}

extension TransitionGuide {
    internal var field: Field? {
        switch self {
        case .field(let field, _): field
        case .sampled, .light: nil
        }
    }

    internal var grid: TransitionFieldGrid? {
        switch self {
        case .sampled(let grid, _): grid
        case .field, .light: nil
        }
    }

    fileprivate var levels: SIMD2<Float> {
        switch self {
        case .light(let first, let last, _): SIMD2(first, last)
        case .field, .sampled: .zero
        }
    }

    fileprivate var influence: Float {
        switch self {
        case .field(_, let influence), .sampled(_, let influence), .light(_, _, let influence): influence
        }
    }
}

extension TransitionFieldGrid {
    internal var field: motion_field { motion_field(across: SIMD2(Float(columns), 0), down: SIMD2(0, Float(rows)), span: 1, moment: 0, confident: 0, fit: .stretched) }

    internal func texture(on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg32Float, width: columns, height: rows, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture = try device.texture(descriptor)
        vectors.withUnsafeBytes { bytes in
            switch bytes.baseAddress {
            case let address?: unsafe texture.replace(region: MTLRegionMake2D(0, 0, columns, rows), mipmapLevel: 0, withBytes: address, bytesPerRow: columns * MemoryLayout<SIMD2<Float>>.stride)
            case nil: ()
            }
        }
        return texture
    }
}

// --- [SHEETS]

extension SheetGeometry {
    public var bytes: Data { Data(elements: [self]) }

    public init(of transition: effect_transition) { self = transition[keyPath: Self.member] }

    public func place(in transition: inout effect_transition) { transition[keyPath: Self.member] = self }
}

extension effect_transition_prisms: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.prisms
    public static let view = "effect_transition_prisms_view"
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.prisms }
}

extension effect_transition_panels: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.panels
    public static let view = "effect_transition_panels_view"
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.panels }
}

extension effect_transition_page: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.page
    public static let view = "effect_transition_page_view"
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.page }
}

extension effect_transition_curtain: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.curtain
    public static let view = "effect_transition_curtain_view"
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.curtain }
}

extension effect_transition_melt: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.melt
    public static let view = "effect_transition_melt_view"
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.melt }
}

extension effect_transition_genie: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.genie
    public static let view = "effect_transition_genie_view"
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.genie }
}

extension effect_transition_container: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.container
    public static let view = "effect_transition_container_view"
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.container }
}

extension effect_transition_morph: SheetGeometry {
    public static let code = effect_transition_geometry.morph
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.morph }
}

extension effect_transition_shatter: SheetGeometry {
    public static let code = effect_transition_geometry.shatter
    internal static var member: WritableKeyPath<effect_transition, Self> & Sendable { \.shatter }
}

// --- [PRESETS]

nonisolated extension Transition where Self == PictureTransition<FlatGeometry> {
    public static var crossfade: Self { Self(preset: effect_transition_crossfade) }
    public static var linearWipe: Self { Self(preset: effect_transition_linear_wipe) }
    public static var irisWipe: Self { Self(preset: effect_transition_iris_wipe) }
    public static var starWipe: Self { Self(preset: effect_transition_star_wipe) }
    public static var clockWipe: Self { Self(preset: effect_transition_clock_wipe) }
    public static var spiral: Self { Self(preset: effect_transition_spiral) }
    public static var blinds: Self { Self(preset: effect_transition_blinds) }
    public static var honeycomb: Self { Self(preset: effect_transition_honeycomb) }
    public static var splinters: Self { Self(preset: effect_transition_splinters) }
    public static var burn: Self { Self(preset: effect_transition_burn) }
    public static var discharge: Self { Self(preset: effect_transition_discharge) }
    public static var tear: Self { Self(preset: effect_transition_tear) }
    public static var ink: Self { Self(preset: effect_transition_ink) }
    public static var smoke: Self { Self(preset: effect_transition_smoke) }
    public static var wind: Self { Self(preset: effect_transition_wind) }
    public static var meniscus: Self { Self(preset: effect_transition_meniscus) }
    public static var soundFigure: Self { Self(preset: effect_transition_sound_figure) }
    public static var swirl: Self { Self(preset: effect_transition_swirl) }
    public static var displacement: Self { Self(preset: effect_transition_displacement) }
    public static var squeeze: Self { Self(preset: effect_transition_squeeze) }
    public static var closingGrid: Self { Self(preset: effect_transition_closing_grid) }
    public static var risingDust: Self { Self(preset: effect_transition_rising_dust) }
    public static var glassClusters: Self { Self(preset: effect_transition_glass_clusters) }
    public static var push: Self { Self(preset: effect_transition_push) }
    public static var whip: Self { Self(preset: effect_transition_whip) }
    public static var zoom: Self { Self(preset: effect_transition_zoom) }
    public static var spin: Self { Self(preset: effect_transition_spin) }
    public static var defocus: Self { Self(preset: effect_transition_defocus) }
    public static var flash: Self { Self(preset: effect_transition_flash) }
    public static var dip: Self { Self(preset: effect_transition_dip) }
    public static var lightLeak: Self { Self(preset: effect_transition_light_leak) }
    public static var pixelate: Self { Self(preset: effect_transition_pixelate) }
    public static var glitch: Self { Self(preset: effect_transition_glitch) }
    public static var depth: Self { Self(preset: effect_transition_depth) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_prisms> {
    public static var cube: Self { Self(preset: effect_transition_cube) }
    public static var cards: Self { Self(preset: effect_transition_cards) }
    public static var slats: Self { Self(preset: effect_transition_slats) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_panels> {
    public static var doors: Self { Self(preset: effect_transition_doors) }
    public static var foldingScreen: Self { Self(preset: effect_transition_folding_screen) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_page> {
    public static var pagePeel: Self { Self(preset: effect_transition_page_peel) }
    public static var bookPage: Self { Self(preset: effect_transition_book_page) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_curtain> {
    public static var drawnCurtain: Self { Self(preset: effect_transition_drawn_curtain) }
    public static var stageCurtain: Self { Self(preset: effect_transition_stage_curtain) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_melt> { public static var meltingPaint: Self { Self(preset: effect_transition_melting_paint) } }

nonisolated extension Transition where Self == PictureTransition<effect_transition_genie> { public static var dock: Self { Self(preset: effect_transition_dock) } }

extension RenderedTransition where Self == PictureTransition<effect_transition_morph> { public static var motionMorph: Self { Self(preset: effect_transition_motion_morph) } }

extension RenderedTransition where Self == PictureTransition<effect_transition_shatter> {
    public static var breakingPane: Self { Self(preset: effect_transition_breaking_pane) }
    public static var breakingWindow: Self { Self(preset: effect_transition_breaking_window) }
    public static var blast: Self { Self(preset: effect_transition_blast) }
    public static var crazedPane: Self { Self(preset: effect_transition_crazed_pane) }

    public static func shards(_ count: Int = 48, concentration: Float = 0.58, evenness: Float = 0.25, density: Field? = nil) -> Self {
        breakingPane.with { pane in
            (pane.geometry.sites, pane.geometry.concentration, pane.geometry.evenness) = (UInt32(clamping: max(1, count)), concentration, evenness)
            pane.geometry.cracks.center = .zero
            pane.density = density
        }
    }
}

internal import Containers
public import CoreGraphics
public import EffectsLayout
public import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [VALUES] --------------------------------------------------------------------------

private let premultiplied: [any PartialKeyPath<effect_transition> & Sendable] = [
    \.scene.frame.surround, \.scene.fronts.0.emission, \.scene.fronts.1.emission, \.scene.fronts.2.emission, \.scene.fronts.3.emission
]

// --- [TYPES] ---------------------------------------------------------------------------

// --- [GEOMETRIES]

public protocol PictureGeometry: Sendable {
    static var code: effect_transition_geometry { get }

    var bytes: Data { get }
    var refusals: [RenderingError.Refusal] { get }

    init(of transition: effect_transition)

    func matches(_ other: Self) -> Bool
    func place(in transition: inout effect_transition)
}

extension PictureGeometry { public func matches(_ other: Self) -> Bool { bytes == other.bytes } }

public protocol LayerGeometry: PictureGeometry { static var view: String { get } }

protocol SheetGeometry: PictureGeometry, NativeRecord { static var member: any WritableKeyPath<effect_transition, Self> & Sendable { get } }

extension SheetGeometry {
    public var bytes: Data { withUnsafeBytes(of: held) { bytes in unsafe Data(bytes) } }

    public init(of transition: effect_transition) { self = transition[keyPath: Self.member] }

    public func matches(_ other: Self) -> Bool { held == other.held }
    public func place(in transition: inout effect_transition) { transition[keyPath: Self.member] = held }
}

public struct FlatGeometry: LayerGeometry {
    public static let code = effect_transition_geometry.flat
    public static let view = "effect_transition_flat_view"

    public var bytes: Data { Data() }
    public var refusals: [RenderingError.Refusal] { [] }

    public init() {}
    public init(of _: effect_transition) {}

    public func place(in _: inout effect_transition) {}
}

// --- [FIELDS]

public struct TransitionFieldGrid: Hashable, Sendable {
    public let columns: Int
    public let rows: Int
    let samples: [SIMD4<Float>]

    public init?(columns: Int, rows: Int, vectors: [SIMD2<Float>]) { self.init(columns: columns, rows: rows, samples: vectors.map { vector in SIMD4(vector.x, vector.y, 0, 1) }) }

    public init?(columns: Int, rows: Int, samples: [SIMD4<Float>]) {
        switch (columns, rows) {
        case (1..., 1...) where rows == samples.count / columns && samples.count.isMultiple(of: columns) && samples.count <= Int(Int32.max / 4):
            self.columns = columns
            self.rows = rows
            self.samples = samples.map { vector in .zero.replacing(with: vector, where: simd_abs(vector) .<= .greatestFiniteMagnitude) }
        default: return nil
        }
    }

    public init?(columns: Int, rows: Int, values: [Float]) { self.init(columns: columns, rows: rows, vectors: values.map { value in SIMD2(value, 0) }) }
}

extension TransitionFieldGrid {
    var field: shading_motion_field { shading_motion_field(across: SIMD2(Float(columns), 0), down: SIMD2(0, Float(rows)), span: 1, moment: 0, confident: 0, fit: .stretched) }

    func texture(on device: any MTLDevice) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: columns, height: rows, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        let texture = try device.texture(descriptor)
        samples.withUnsafeBytes { bytes in
            switch bytes.baseAddress {
            case let address?: unsafe texture.replace(region: MTLRegionMake2D(0, 0, columns, rows), mipmapLevel: 0, withBytes: address, bytesPerRow: columns * MemoryLayout<SIMD4<Float>>.stride)
            case nil: break
            }
        }
        return texture
    }
}

public enum TransitionGuide: Equatable, Sendable {
    case field(Field, influence: Float = 0.35)
    case sampled(TransitionFieldGrid, influence: Float = 1)
    case light(first: Float, last: Float, influence: Float = 0.35)
}

extension TransitionGuide {
    var input: (field: Field?, grid: TransitionFieldGrid?, levels: SIMD2<Float>, influence: Float) {
        switch self {
        case .field(let field, let influence): (field, nil, .zero, influence)
        case .sampled(let grid, let influence): (nil, grid, .zero, influence)
        case .light(let first, let last, let influence): (nil, nil, SIMD2(first, last), influence)
        }
    }
}

// --- [SCENES]

public struct PictureTransition<Geometry: PictureGeometry>: Sendable {
    private struct Paint: Equatable, Sendable {
        let place: any WritableKeyPath<effect_transition, SIMD4<Float>> & Sendable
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

    public var drivers: EffectDriver { EffectDriver([guide?.input.field?.drivers, density?.drivers, light?.drivers].compactMap(\.self)) }
    public var authoredColors: [EffectColor] { [light?.color].compactMap(\.self) + paints.map(\.color) }
    public var duration: TimeInterval? { duration(in: CGSize(width: 1, height: 1)) }

    public var record: effect_transition {
        var record = effect_transition()
        (record.scene, record.geometry) = (scene, Geometry.code)
        geometry.place(in: &record)
        return record
    }

    public func painting(_ place: any WritableKeyPath<effect_transition, SIMD4<Float>> & Sendable, _ color: EffectColor) -> Self {
        with { transition in transition.paints = paints.filter { paint in !(paint.place == place) } + [Paint(place: place, color: color)] }
    }

    public func duration(in size: CGSize) -> TimeInterval? {
        let extent = SIMD2(Float(max(1, size.width)), Float(max(1, size.height)))
        var stated = scene
        stated.frame.side = measuresPoints ? extent.min() : scene.frame.side
        let seconds = withUnsafePointer(to: stated) { scene in unsafe effect_transition_duration(scene, extent.x, extent.y) }
        return seconds > 0 ? TimeInterval(seconds) : nil
    }

    public func refusals(in stage: TransitionStage) -> [RenderingError.Refusal] {
        let parts: [[RenderingError.Refusal]] = [stated(in: stage).scene.refusals, geometry.refusals, guide?.input.field?.refusals ?? [], density?.refusals ?? []]
        return Array(parts.joined())
    }

    func held(in stage: TransitionStage) -> effect_transition {
        var record = stated(in: stage)
        record.scene = record.scene.held
        return record
    }

    private func stated(in stage: TransitionStage) -> effect_transition {
        let (budget, context) = (stage.frame.budget, stage.frame.context)
        let scaled = { (count: UInt32) in UInt32(max(1, (Double(count) * budget.sampleScale).rounded())) }
        let lamp = light?.seen(from: stage.frame.bounds.size, in: context)
        var record = paints.reduce(into: self.record) { record, paint in record[keyPath: paint.place] = paint.color.light(at: paint.place, in: context) }
        let size = stage.frame.bounds.size
        let seconds = duration(in: size)
        record.scene.timing.seconds = Float(seconds ?? 0)
        (record.scene.timing.progress, record.scene.timing.rate) = (Float(stage.progress), Float(stage.rate ?? seconds.map { 1 / $0 } ?? 1))
        (record.scene.frame.taps, record.scene.camera.steps) = (scaled(scene.frame.taps), scaled(scene.camera.steps))
        record.scene.frame.index = stage.frameNumber
        record.scene.frame.side = measuresPoints ? Float(max(1, min(size.width, size.height))) : scene.frame.side
        record.scene.frame.mirrored = followsLayoutDirection && context.isRTL ? 1 : scene.frame.mirrored
        (record.scene.light.direction, record.scene.light.color) = (lamp?.direction ?? scene.light.direction, lamp?.color ?? record.scene.light.color)
        let input = guide?.input
        (record.scene.wipe.light, record.scene.wipe.influence) = (input?.levels ?? scene.wipe.light, input?.influence ?? scene.wipe.influence)
        return record
    }
}

extension PictureTransition: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scene == rhs.scene && lhs.geometry.matches(rhs.geometry) && (lhs.guide, lhs.motion, lhs.density, lhs.light, lhs.paints) == (rhs.guide, rhs.motion, rhs.density, rhs.light, rhs.paints)
            && (lhs.measuresPoints, lhs.followsLayoutDirection) == (rhs.measuresPoints, rhs.followsLayoutDirection)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectColor {
    fileprivate func light(at place: any PartialKeyPath<effect_transition> & Sendable, in context: EffectContext) -> SIMD4<Float> {
        let light = sRGB(in: context)
        return premultiplied.contains { weighted in weighted == place } ? SIMD4(light.x * light.w, light.y * light.w, light.z * light.w, light.w) : light
    }
}

// --- [SHEETS]

extension effect_transition_prisms: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.prisms
    public static let view = "effect_transition_prisms_view"

    static var member: any WritableKeyPath<effect_transition, Self> & Sendable { \.prisms }
}

extension effect_transition_panels: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.panels
    public static let view = "effect_transition_panels_view"

    static var member: any WritableKeyPath<effect_transition, Self> & Sendable { \.panels }
}

extension effect_transition_page: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.page
    public static let view = "effect_transition_page_view"

    static var member: any WritableKeyPath<effect_transition, Self> & Sendable { \.page }
}

extension effect_transition_curtain: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.curtain
    public static let view = "effect_transition_curtain_view"

    static var member: any WritableKeyPath<effect_transition, Self> & Sendable { \.curtain }
}

extension effect_transition_melt: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.melt
    public static let view = "effect_transition_melt_view"

    static var member: any WritableKeyPath<effect_transition, Self> & Sendable { \.melt }
}

extension effect_transition_genie: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.genie
    public static let view = "effect_transition_genie_view"

    static var member: any WritableKeyPath<effect_transition, Self> & Sendable { \.genie }
}

extension effect_transition_container: SheetGeometry, LayerGeometry {
    public static let code = effect_transition_geometry.container
    public static let view = "effect_transition_container_view"

    static var member: any WritableKeyPath<effect_transition, Self> & Sendable { \.container }
}

extension effect_transition_shatter: SheetGeometry {
    public static let code = effect_transition_geometry.shatter

    static var member: any WritableKeyPath<effect_transition, Self> & Sendable { \.shatter }
}

// --- [PRESETS]

nonisolated extension Transition where Self == PictureTransition<FlatGeometry> {
    public static var crossfade: Self { Self(preset: .crossfade) }
    public static var opticalDissolve: Self { Self(preset: .opticalDissolve) }
    public static var tracedOutline: Self { Self(preset: .tracedOutline) }
    public static var linearWipe: Self { Self(preset: .linearWipe) }
    public static var irisWipe: Self { Self(preset: .irisWipe) }
    public static var starWipe: Self { Self(preset: .starWipe) }
    public static var clockWipe: Self { Self(preset: .clockWipe) }
    public static var spiral: Self { Self(preset: .spiral) }
    public static var blinds: Self { Self(preset: .blinds) }
    public static var honeycomb: Self { Self(preset: .honeycomb) }
    public static var splinters: Self { Self(preset: .splinters) }
    public static var burn: Self { Self(preset: .burn) }
    public static var scatteredIgnition: Self { Self(preset: .scatteredIgnition) }
    public static var discharge: Self { Self(preset: .discharge) }
    public static var tear: Self { Self(preset: .tear) }
    public static var ink: Self { Self(preset: .ink) }
    public static var smoke: Self { Self(preset: .smoke) }
    public static var wind: Self { Self(preset: .wind) }
    public static var meniscus: Self { Self(preset: .meniscus) }
    public static var soundFigure: Self { Self(preset: .soundFigure) }
    public static var swirl: Self { Self(preset: .swirl) }
    public static var displacement: Self { Self(preset: .displacement) }
    public static var squeeze: Self { Self(preset: .squeeze) }
    public static var closingGrid: Self { Self(preset: .closingGrid) }
    public static var risingDust: Self { Self(preset: .risingDust) }
    public static var glassClusters: Self { Self(preset: .glassClusters) }
    public static var push: Self { Self(preset: .push) }
    public static var whip: Self { Self(preset: .whip) }
    public static var zoom: Self { Self(preset: .zoom) }
    public static var spin: Self { Self(preset: .spin) }
    public static var defocus: Self { Self(preset: .defocus) }
    public static var flash: Self { Self(preset: .flash) }
    public static var dip: Self { Self(preset: .dip) }
    public static var lightLeak: Self { Self(preset: .lightLeak) }
    public static var pixelate: Self { Self(preset: .pixelate) }
    public static var glitch: Self { Self(preset: .glitch) }
    public static var depth: Self { Self(preset: .depth) }
    public static var motionMorph: Self { Self(preset: .motionMorph) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_prisms> {
    public static var cube: Self { Self(preset: .cube) }
    public static var selectiveFocus: Self { Self(preset: .selectiveFocus) }
    public static var cards: Self { Self(preset: .cards) }
    public static var slats: Self { Self(preset: .slats) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_panels> {
    public static var doors: Self { Self(preset: .doors) }
    public static var halfFold: Self { Self(preset: .halfFold) }
    public static var foldingScreen: Self { Self(preset: .foldingScreen) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_page> {
    public static var pagePeel: Self { Self(preset: .pagePeel) }
    public static var bookPage: Self { Self(preset: .bookPage) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_curtain> {
    public static var drawnCurtain: Self { Self(preset: .drawnCurtain) }
    public static var stageCurtain: Self { Self(preset: .stageCurtain) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_melt> {
    public static var meltingPaint: Self { Self(preset: .meltingPaint) }
    public static var tornStrips: Self { Self(preset: .tornStrips) }
}

nonisolated extension Transition where Self == PictureTransition<effect_transition_genie> { public static var dock: Self { Self(preset: .dock) } }
nonisolated extension Transition where Self == PictureTransition<effect_transition_container> { public static var drawnContainer: Self { Self(preset: .drawnContainer) } }

extension RenderedTransition where Self == PictureTransition<effect_transition_shatter> {
    public static var breakingPane: Self { Self(preset: .breakingPane) }
    public static var breakingWindow: Self { Self(preset: .breakingWindow) }
    public static var blast: Self { Self(preset: .blast) }
    public static var crazedPane: Self { Self(preset: .crazedPane) }

    public static func shards(_ count: Int = 48, concentration: Float = 0.58, evenness: Float = 0.25, density: Field? = nil) -> Self {
        breakingPane.with { pane in
            (pane.geometry.sites, pane.geometry.concentration, pane.geometry.evenness) = (UInt32(clamping: count), concentration, evenness)
            pane.geometry.cracks.center = .zero
            pane.density = density
        }
    }
}

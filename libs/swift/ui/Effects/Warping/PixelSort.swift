internal import Color
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import Synchronization
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PixelSort: RenderedEffect {
    public enum Path: Equatable, Sendable {
        case line(Angle)
        case motion(Warp.Motion.Vectors, field: motion_field)

        fileprivate var angle: Angle? {
            switch self {
            case .line(let angle): angle.radians.isFinite ? angle : nil
            case .motion(let vectors, _): vectors.isWhole ? .zero : nil
            }
        }

        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.line(let left), .line(let right)): left == right
            case (.motion(let left, let first), .motion(let right, let second)): left == right && identical(first, second)
            case (.line, _), (.motion, _): false
            }
        }
    }

    private final class Runs: Sendable {
        let stream = Pass.Plan.Stream()
        private let shown = Mutex<Double?>(nil)

        func interval(to time: Double, in graph: inout PassGraph) -> Double {
            let passed = shown.withLock { shown in shown.map { shown in time - shown } } ?? 0
            graph.onSubmission(of: self) { [self] in shown.withLock { shown in shown = time } }
            switch passed {
            case ..<0:
                stream.removeAll()
                return 0
            default: return passed
            }
        }
    }

    public var measure: imaging_measure = .light
    public var low: Float = 0.2
    public var high: Float = 0.85
    public var isInStops: Bool = false
    public var path: Path = .line(.zero)
    public var isDescending: Bool = false
    public var length: EffectLength? = nil
    public var raggedness: Float = 0
    public var jitter: Float = 0
    public var share: Float = 1
    public var margin: Float = 0
    public var hold: Double = 0
    public var seed: Int32 = 0

    public var appliesLimit: Bool { true }
    public var drivers: EffectDriver { hold > 0 ? .clock : [] }

    private func record(in frame: EffectFrame, share limit: Double = 1, encoding: shading_color_encoding) -> Spans_parameters? {
        let pixels = length.map { length in (frame.points(length) / Double(frame.context.pixelLength)).rounded(.up) }
        let isStated = [low, high, raggedness, jitter, share].allSatisfy(\.isFinite) && (pixels ?? 1) > 0 && margin >= 0 && hold >= 0
        return (isStated ? path.angle : nil).map { angle in
            Spans_parameters(
                measure: measure, encoding: encoding, light: Light_weights(Gamut.sRGB.luminanceWeights), stops: isInStops ? 1 : 0, low: low, high: high, margin: min(margin, .greatestFiniteMagnitude),
                descending: isDescending ? 1 : 0, jitter: max(0, jitter), length: pixels.map { pixels in UInt32(min(pixels, Double(Int32.max / 4))) } ?? 0, raggedness: min(max(raggedness, 0), 1),
                angle: Float(angle.radians), share: share * Float(limit), seed: metal_seed_parameters(seed: seed, draw: 0, stream: Spans_parameters.self))
        }
    }

    // --- [VIEWS]

    private func farthest(_ record: Spans_parameters, in frame: EffectFrame) -> (pixels: SIMD2<Float>, run: Float) {
        let extent = frame.bounds.size.extent / Float(frame.context.pixelLength)
        let length = Float(record.length)
        switch path {
        case .line(let angle):
            let heading = simd_abs(angle.direction)
            let along = (heading.y > heading.x ? extent.y : extent.x).rounded(.up)
            let run = record.length == 0 ? along : min(along, length + 2 * (0.5 * length * record.raggedness).rounded(.up))
            return (heading * run + 1, run)
        case .motion: return (SIMD2(repeating: 0.5 * (record.length == 0 ? Float(Spans_parameters.walkTaps) : length) + 1), 0)
        }
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let headings: (rows: [SIMD4<Float>], columns: Int, refusal: InlinePass.Requirement?) =
            switch path {
            case .line: ([], 0, nil)
            case .motion(.texture, _): ([], 0, .textureInputs)
            case .motion(.grid(let texels, let columns), let field) where columns > 0:
                (field.laid(texels, columns: columns, over: frame.bounds.size.extent) { way, trust in simd_length_squared(way) > 0 ? trust * simd_normalize(way) : .zero }, columns, nil)
            }
        return record(in: frame, encoding: frame.context.destination.displayEncoding).map { record in
            let (pixels, run) = farthest(record, in: frame)
            let plane = effect_plane(width: UInt32(headings.columns), height: UInt32(headings.rows.count / max(1, headings.columns)), source: .rows, reserved: 0)
            let isHeld = margin > 0 || hold > 0
            return EffectDraw(
                WarpFunction.sorted, effect_sort(spans: record, headings: plane), payload: Data(elements: headings.rows), reach: simd_min(pixels * Float(frame.context.pixelLength), frame.bounds.size.extent),
                inlineFailure: isHeld ? .textureInputs : headings.refusal ?? (run > Float(Spans_parameters.viewRun) ? .samplingExtent : nil))
        } ?? .unchanged
    }

    // --- [TEXTURES]

    private func motion(session: ComputeEffectSession, in graph: borrowing PassGraph) throws(RenderingError) -> (picture: any MTLTexture, field: motion_field)? {
        switch path {
        case .line: nil
        case .motion(.texture(let picture), let field): (picture, field)
        case .motion(.grid(let texels, let columns), let field):
            (
                try session.instance(ObjectIdentifier(Path.self)).resources(of: Self.self, for: (texels, columns), in: graph) { allocator throws(RenderingError) in
                    let table = try ImageGPU.table(texels, on: allocator.device, rowWidth: columns)
                    allocator.track(table)
                    return table
                }, field
            )
        }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let limit = try textures.share(in: frame, into: &graph)
        let primaries = frame.context.destination.stored(in: source.pixelFormat).displayEncoding.primaries
        switch record(in: frame, share: limit.value, encoding: shading_color_encoding(primaries: primaries, transfer: .linear)) {
        case nil: try graph.transferEffect(source, into: textures.destination, context: frame.context)
        case let record?:
            let runs = try textures.session.resources(of: Self.self, for: (source.width, source.height), in: graph) { _ throws(RenderingError) in Runs() }
            let interval = runs.interval(to: frame.context.time, in: &graph)
            let motion = try motion(session: textures.session, in: graph)
            try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
                input, output, _ throws(RenderingError) in
                [.plan(record.plan(of: input, along: motion, share: limit.picture, hold: Float(hold), interval: Float(interval), into: output, stream: runs.stream))]
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == PixelSort { public static var pixelSort: Self { Self() } }

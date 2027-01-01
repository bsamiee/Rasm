internal import Algorithms
internal import Color
internal import Containers
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct PrintedSheet: ComputeEffect {
    @TaggedCodable(tag: "kind") public enum Step: Sendable {
        case print(_ print: ImagePrint, reading: [imaging_print_role: FieldPicture] = [:])
        case scan(_ scan: imaging_scan, moved: [imaging_scan_key] = [], printing: imaging_photocopier? = nil, times: Int = 1, onto: ImagePrint? = nil)
        case photograph(_ photograph: imaging_page_photograph)

        fileprivate var sheet: ImagePrint? {
            switch self {
            case .print(let print, _): print
            case .scan(_, _, _, _, let sheet): sheet
            case .photograph: nil
            }
        }

        fileprivate var refusals: [RenderingError.Refusal] {
            switch self {
            case .print(let print, _): print.refusals
            case .scan(let scan, let keys, let copier, _, let sheet): scan.refusals + keys.refusals + copier.refusals + sheet.refusals
            case .photograph(let photograph): photograph.refusals
            }
        }

        fileprivate var pictures: [imaging_print_role: FieldPicture] {
            switch self {
            case .print(_, let pictures): pictures
            case .scan, .photograph: [:]
            }
        }

        fileprivate var planes: [imaging_scan_role: imaging_print_role] {
            switch self {
            case .print: [:]
            case .scan: [.relief: .surface]
            case .photograph: [.relief: .surface, .specular: .specular, .transmission: .transmission]
            }
        }
    }

    public enum Draw: String, CaseIterable, Codable, Sendable {
        case paper, sheet, registration, screen, press

        fileprivate var seed: WritableKeyPath<ImagePrint, shading_random_seed> {
            switch self {
            case .paper: \.process.paper
            case .sheet: \.sheet.paper.seed
            case .registration: \.process.registration
            case .screen: \.process.screen
            case .press: \.process.press
            }
        }
    }

    public var steps: [Step]
    public var width: Double = 0.2
    public var sheetsPerSecond: Double = 0
    public var redrawn: [Draw]? = nil

    private var members: [AuthoredRecord.Member] { steps.lazy.compactMap(\.sheet).flatMap(\.plates).flatMap(\.members).map(\.part) }
    private var inputs: [FieldPicture] { steps.flatMap(\.pictures.values) }

    public var drivers: EffectDriver { inputs.drivers.union(members.drivers).union(sheetsPerSecond > 0 ? .clock : []) }
    public var authoredColors: [EffectColor] { inputs.authoredColors + members.authoredColors }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { steps.flatMap(\.refusals) + members.compactMap(\.read).flatMap(\.refusals) }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(in: shading_color_encoding(primaries: .rec709, transfer: .linear), of: frame, into: &graph)
        let texel = Float(width / Double(picture.width))
        let size = texel * SIMD2(Float(picture.width), Float(picture.height))
        let draw = frame.context.period(sheetsPerSecond)
        let interval = frame.context.frameTiming.map { timing in Float(timing.elapsed) }
        let offsets = steps.reductions(0) { start, step in
            switch step {
            case .scan(_, _, _, _, .some): start + 2
            case .print, .scan, .photograph: start + 1
            }
        }
        let count = offsets[steps.count]
        let pages = try graph.effectPath(from: picture, passes: count, format: .rgba16Float, label: "Effects.Page")
        var available: [any MTLTexture] = []
        var planes: [imaging_scan_role: any MTLTexture] = [:]
        let drawn = try zip(steps, offsets.adjacentPairs()).enumerated().map { index, work throws(RenderingError) -> [Pass] in
            let (step, (start, end)) = work
            let (input, output) = (pages[start], pages[end])
            let incoming = exchange(&planes, with: [:])
            defer { available.append(contentsOf: incoming.values) }

            func printed(_ print: ImagePrint, of picture: (any MTLTexture)? = nil, reading inputs: [imaging_print_role: any MTLTexture]) throws(RenderingError) -> Pass {
                let next = steps.dropFirst(index + 1).first
                var written: [imaging_print_role: any MTLTexture] = [next == nil ? .sheet : .reflectance: output]
                planes = try (next?.planes ?? [:]).mapValues { role throws(RenderingError) in
                    let plane =
                        switch available.popLast() {
                        case let texture?: texture
                        case nil: try graph.effectTexture(like: output, format: .rgba32Float, label: "Effects.Page.Plane")
                        }
                    written[role] = plane
                    return plane
                }
                var held = print.held
                let key = ComputeEffectSession.Identity(ComputeEffectSession.RecordKey(held.process))
                let stream = try textures.session.instance(index).resources(of: Self.self, for: key, in: graph) { _ in Pass.Plan.Stream() }
                held.process.texel_size = texel
                held.process.size = held.process.size == .zero ? size : held.process.size
                held.interval = interval ?? held.interval
                held.impression &+= redrawn == nil ? Int(draw) : 0
                redrawn?.forEach { part in held[keyPath: part.seed].draw &+= draw }
                return .plan(
                    try held.plan(of: picture, reading: inputs, writing: written, on: stream, time: frame.context.time) { source throws(RenderingError) in
                        try graph.standing(for: source, in: textures, of: frame)
                    })
            }
            switch step {
            case .print(let print, _):
                let stated = try pictures(of: step, as: encoding, over: textures, in: frame, into: &graph)
                return [try printed(print, of: input, reading: stated)]
            case .scan(var scan, let keys, let copier, let times, let sheet):
                (scan.texel_size, scan.size, scan.seed.draw) = (texel, size, scan.seed.draw &+ draw &* (copier == nil ? 1 : UInt32(clamping: times)))
                let copy = pages[start + 1]
                let scanned = try scan.held.plan(of: input, relief: incoming[.relief], moved: keys.map(\.held), printing: copier?.held, copies: times, into: copy)
                let laid = try sheet.map { sheet throws(RenderingError) in try printed(sheet, reading: [.toner: copy]) }
                return [.plan(scanned)] + [laid].compactMap(\.self)
            case .photograph(var photograph):
                photograph.size = size
                return [.plan(photograph.held.plan(of: input, planes: incoming, into: output))]
            }
        }
        try graph.encode(drawn.flatMap(\.self))
        try textures.present(pages[count], as: encoding, in: frame, into: &graph)
    }

    private func pictures(
        of step: Step, as encoding: shading_color_pixel, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> [imaging_print_role: any MTLTexture] {
        let held = try graph.textures(of: step.pictures, over: textures, in: frame) { role in
            switch role {
            case .picture, .beneath, .back: .picture(encoding)
            case .stock, .stock_light, .mark: .swatch(encoding)
            case .bends, .beneath_relief, .strokes, .positions, .normals, .outlines, .artwork: .map()
            default: .table
            }
        }
        return try held.mapKeyedValues { role, picture throws(RenderingError) in try role == .artwork ? picture.planes() : picture }
    }
}

@MemberwiseInit(.public) public struct HalftonePrint: ComputeEffect, UnkeptEffect {
    public var screens: ImagePrint.Screens
    public var corner: SIMD2<Float>? = nil

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { screens.process.refusals }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let gamut = frame.context.working(for: source).gamut
        let steps: [ImageColorStep] = [.init(imaging_affine(from: gamut, to: .sRGB)), .halftone(screens, corner: corner), .init(imaging_affine(from: .sRGB, to: gamut))]
        let program = try ImageColorProgram(steps)
        try textures.filter(in: frame, into: &graph) { input, output, _ throws(RenderingError) in [.plan(try program.plan(of: input, into: output))] }
    }
}

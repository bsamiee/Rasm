internal import Color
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

        fileprivate var plates: [ImagePrint.Plate] {
            switch self {
            case .print(let print, _): print.plates
            case .scan(_, _, _, _, let sheet): sheet?.plates ?? []
            case .photograph: []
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

        fileprivate var isSheet: Bool {
            switch self {
            case .print: true
            case .scan(_, _, _, _, let sheet): sheet != nil
            case .photograph: false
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

    private struct Page {
        let picture: any MTLTexture
        var planes: [imaging_scan_role: any MTLTexture] = [:]
    }

    private struct Run {
        let texel: Float
        let size: SIMD2<Float>
        let draw: UInt32
        let interval: Float?
    }

    public var steps: [Step]
    public var width: Double = 0.2
    public var sheetsPerSecond: Double = 0
    public var redrawn: [Draw]? = nil

    public var drivers: EffectDriver {
        let plates = EffectDriver(steps.flatMap(\.plates).flatMap { $0.members.map(\.part.drivers) })
        return steps.flatMap(\.pictures.values).drivers.union(plates).union(sheetsPerSecond > 0 ? .clock : [])
    }

    public func refusals(in _: EffectFrame) -> [RenderingError.Refusal] { steps.flatMap(\.refusals) + steps.flatMap(\.plates).flatMap { $0.members.compactMap(\.part.read).flatMap(\.refusals) } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(in: shading_color_encoding(primaries: .rec709, transfer: .linear), of: frame, into: &graph)
        let texel = Float(width / Double(picture.width))
        let run = Run(
            texel: texel, size: texel * SIMD2(Float(picture.width), Float(picture.height)), draw: frame.context.period(sheetsPerSecond),
            interval: frame.context.frameTiming.map { timing in Float(timing.elapsed) })
        let streams = try textures.session.resources(of: Self.self, for: .init(steps.count), in: graph) { _ in steps.map { _ in Pass.Plan.Stream() } }
        let pages = try steps.indices.map { index throws(RenderingError) in
            let planes = try reads(after: index).keys.map { role throws(RenderingError) in (role, try graph.effectTexture(like: picture, format: .rgba32Float, label: "Effects.Page.Plane")) }
            return try Page(picture: graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Page"), planes: Dictionary(uniqueKeysWithValues: planes))
        }
        let given = [Page(picture: picture)] + pages
        let stated = try steps.map { step throws(RenderingError) in try pictures(of: step, as: encoding, over: textures, in: frame, into: &graph) }
        let drawn = try zip(steps, zip(given, pages)).enumerated().map { index, work throws(RenderingError) in
            let measured = Dictionary(uniqueKeysWithValues: reads(after: index).compactMap { read, made in work.1.1.planes[read].map { (made, $0) } })
            let planes = measured.merging([index == steps.count - 1 ? .sheet : .reflectance: work.1.1.picture]) { _, picture in picture }
            return try passes(of: work.0, from: work.1.0, into: work.1.1, reading: stated[index], writing: planes, on: streams[index], in: run, over: textures, in: frame, into: &graph)
        }
        try graph.encode(drawn.flatMap(\.self))
        try textures.present(pages.last?.picture ?? picture, as: encoding, in: frame, into: &graph)
    }

    private func reads(after index: Int) -> [imaging_scan_role: imaging_print_role] { steps[index].isSheet ? steps.dropFirst(index + 1).first?.planes ?? [:] : [:] }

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

    private func passes(
        of step: Step, from page: Page, into next: Page, reading pictures: [imaging_print_role: any MTLTexture], writing planes: [imaging_print_role: any MTLTexture], on stream: Pass.Plan.Stream,
        in run: Run, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        func printed(_ print: ImagePrint, of picture: (any MTLTexture)? = nil, reading inputs: [imaging_print_role: any MTLTexture]) throws(RenderingError) -> [Pass] {
            let plan = try dealt(print, in: run).plan(of: picture, reading: inputs, writing: planes, on: stream, time: frame.context.time) { source throws(RenderingError) in
                try graph.standing(for: source, in: textures, of: frame)
            }
            return [.plan(plan)]
        }
        switch step {
        case .print(let print, _): return try printed(print, of: page.picture, reading: pictures)
        case .scan(var scan, let keys, let copier, let times, let sheet):
            (scan.texel_size, scan.size, scan.seed.draw) = (run.texel, run.size, scan.seed.draw &+ run.draw &* UInt32(clamping: times))
            let copy = try sheet.map { _ throws(RenderingError) in try graph.effectTexture(like: page.picture, format: .rgba16Float, label: "Effects.Copy") } ?? next.picture
            let laid = try sheet.map { sheet throws(RenderingError) in try printed(sheet, reading: [.toner: copy]) } ?? []
            return [.plan(scan.held.plan(of: page.picture, relief: page.planes[.relief], moved: keys.map(\.held), printing: copier?.held, copies: times, into: copy))] + laid
        case .photograph(var photograph):
            photograph.size = run.size
            return [.plan(photograph.held.plan(of: page.picture, planes: page.planes, into: next.picture))]
        }
    }

    private func dealt(_ print: ImagePrint, in run: Run) -> ImagePrint {
        var print = print.held
        (print.process.texel_size, print.process.size, print.interval) = (run.texel, print.process.size == .zero ? run.size : print.process.size, run.interval ?? print.interval)
        print.impression &+= redrawn == nil ? Int(run.draw) : 0
        redrawn?.forEach { part in print[keyPath: part.seed].draw &+= run.draw }
        return print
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
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(try program.plan(of: input, into: output))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_print_role: @retroactive CodingKeyRepresentable {}

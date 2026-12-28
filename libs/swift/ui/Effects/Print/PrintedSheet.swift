internal import Color
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PrintedSheet: ComputeEffect {
    public enum Step: Sendable {
        case print(ImagePrint, reading: [print_role: any MTLTexture] = [:])
        case copy(Photocopier, times: Int = 1, onto: ImagePrint? = nil)
        case scan(Imaging_scan, moved: [Scan_key] = [])
        case photograph(Imaging_page_photograph)

        fileprivate var readsRelief: Bool {
            switch self {
            case .scan, .photograph: true
            case .print, .copy: false
            }
        }
    }

    private struct Page {
        let picture: any MTLTexture
        var relief: (any MTLTexture)? = nil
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
    public var redrawn: [WritableKeyPath<ImagePrint, metal_seed_parameters> & Sendable]? = nil

    public var drivers: EffectDriver { sheetsPerSecond > 0 ? .clock : [] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(in: shading_color_encoding(primaries: .rec709, transfer: .linear), of: frame, into: &graph)
        let texel = Float(width / Double(picture.width))
        let run = Run(
            texel: texel, size: texel * SIMD2(Float(picture.width), Float(picture.height)), draw: frame.context.period(sheetsPerSecond), interval: frame.context.frameTiming.map { timing in Float(timing.elapsed) })
        let streams = try textures.session.resources(of: Self.self, for: steps.count, in: graph) { _ in steps.map { _ in Pass.Plan.Stream() } }
        let pages = try steps.indices.map { index throws(RenderingError) in
            let isMeasured = steps.dropFirst(index + 1).first?.readsRelief == true
            return try Page(
                picture: graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Page"),
                relief: isMeasured ? graph.effectTexture(like: picture, format: .rgba32Float, label: "Effects.Page.Relief") : nil)
        }
        let given = [Page(picture: picture)] + pages
        let drawn = try zip(steps, zip(given, pages)).enumerated().map { index, work throws(RenderingError) in
            let planes: [print_role: (any MTLTexture)?] = [(index == steps.count - 1 ? .sheet : .reflectance): work.1.1.picture, .surface: work.1.1.relief]
            return try passes(of: work.0, from: work.1.0, into: work.1.1, writing: planes.compactMapValues(\.self), on: streams[index], in: run, into: &graph)
        }
        try graph.encode(drawn.flatMap(\.self))
        try textures.present(pages.last?.picture ?? picture, as: encoding, in: frame, into: &graph)
    }

    private func passes(
        of step: Step, from page: Page, into next: Page, writing planes: [print_role: any MTLTexture], on stream: Pass.Plan.Stream, in run: Run, into graph: inout PassGraph
    ) throws(RenderingError) -> [Pass] {
        switch step {
        case .print(let print, let held): return [.plan(dealt(print, in: run).plan(of: page.picture, reading: held, writing: planes, on: stream))]
        case .copy(var machine, let times, let sheet):
            (machine.texel_size, machine.seed.draw) = (run.texel, machine.seed.draw &+ run.draw &* UInt32(clamping: times))
            let copy = try sheet.map { _ throws(RenderingError) in try graph.effectTexture(like: page.picture, format: .rgba16Float, label: "Effects.Copy") } ?? next.picture
            let printed = sheet.map { [Pass.plan(dealt($0, in: run).plan(reading: [.toner: copy], writing: planes))] } ?? []
            return [.plan(machine.plan(of: page.picture, copies: times, into: copy))] + printed
        case .scan(var scan, let keys):
            (scan.texel_size, scan.size, scan.seed.draw) = (run.texel, run.size, scan.seed.draw &+ run.draw)
            return [.plan(scan.plan(of: page.picture, relief: page.relief, moved: keys, into: next.picture))]
        case .photograph(var photograph):
            photograph.size = run.size
            return [.plan(photograph.plan(of: page.picture, relief: page.relief, into: next.picture))]
        }
    }

    private func dealt(_ print: ImagePrint, in run: Run) -> ImagePrint {
        var print = print
        (print.process.texel_size, print.process.size, print.interval) = (run.texel, print.process.size == .zero ? run.size : print.process.size, run.interval ?? print.interval)
        print.impression &+= redrawn == nil ? Int(run.draw) : 0
        redrawn?.forEach { part in print[keyPath: part].draw &+= run.draw }
        return print
    }
}

@MemberwiseInit(.public) public struct HalftonePrint: ComputeEffect {
    public var screens: ImagePrint.Screens
    public var corner: SIMD2<Float>? = nil

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let gamut = frame.context.working(for: source).gamut
        let steps: [ImageColorStep] = [.init(Affine_parameters(from: gamut, to: .sRGB)), .halftone(screens, corner: corner), .init(Affine_parameters(from: .sRGB, to: gamut))]
        let program = try ImageColorProgram(steps, on: textures.session.device)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in try program.passes(from: input, into: output)
        }
    }
}

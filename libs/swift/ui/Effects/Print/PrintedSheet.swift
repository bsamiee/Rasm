public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct PrintedSheet: ComputeEffect {
    public enum Capture: Sendable {
        case scan(Imaging_scan, keys: [Scan_key] = [])
        case photograph(Imaging_page_photograph)
    }

    private struct Page {
        let picture: any MTLTexture
        var relief: (any MTLTexture)? = nil
        var passes: [Pass] = []
    }

    public var print: ImagePrint? = nil
    public var copier: Photocopier? = nil
    public var copies: Int = 1
    public var capture: Capture? = nil
    public var width: Double = 0.2
    public var rate: Double = 0
    public var redrawn: [WritableKeyPath<Print_process, metal_seed_parameters> & Sendable] = [\.registration, \.press]

    public var drivers: EffectDriver { rate > 0 ? .clock : [] }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (picture, encoding) = try textures.working(in: shading_color_encoding(primaries: .rec709, transfer: .linear), of: frame, into: &graph)
        let (texel, draw) = (Float(width / Double(picture.width)), frame.context.period(rate))
        let size = texel * SIMD2(Float(picture.width), Float(picture.height))
        let blank = Page(picture: picture)
        let sheet = try print.map { print throws(RenderingError) in try printed(print, from: picture, over: size, texel: texel, draw: draw, into: &graph) } ?? blank
        let copy =
            try copier.map { copier throws(RenderingError) in
                var machine = copier
                (machine.texel_size, machine.seed.draw) = (texel, copier.seed.draw &+ draw)
                let shown = try graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Copied")
                return Page(picture: shown, passes: sheet.passes + [.plan(machine.plan(of: sheet.picture, copies: copies, into: shown))])
            } ?? sheet
        let taken =
            try capture.map { capture throws(RenderingError) in
                let shown = try graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Captured")
                return Page(picture: shown, passes: copy.passes + [.plan(capture.plan(of: copy.picture, relief: copy.relief, over: size, texel: texel, draw: draw, into: shown))])
            } ?? copy
        try graph.encode(taken.passes)
        try textures.present(taken.picture, as: encoding, in: frame, into: &graph)
    }

    private func printed(_ print: ImagePrint, from picture: any MTLTexture, over size: SIMD2<Float>, texel: Float, draw: UInt32, into graph: inout PassGraph) throws(RenderingError) -> Page {
        var print = print
        (print.process.texel_size, print.process.size) = (texel, print.process.size == .zero ? size : print.process.size)
        redrawn.forEach { part in print.process[keyPath: part].draw &+= draw }
        let shown = try graph.effectTexture(like: picture, format: .rgba16Float, label: "Effects.Printed")
        let relief = try capture != nil && copier == nil ? graph.effectTexture(like: picture, format: .rgba32Float, label: "Effects.Relief") : nil
        let isLit = capture == nil && copier == nil
        let planes: [print_role: (any MTLTexture)?] = [.sheet: isLit ? shown : nil, .reflectance: isLit ? nil : shown, .surface: relief]
        return Page(picture: shown, relief: relief, passes: [.plan(print.plan(of: picture, writing: planes.compactMapValues(\.self)))])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PrintedSheet.Capture {
    fileprivate func plan(of page: any MTLTexture, relief: (any MTLTexture)?, over size: SIMD2<Float>, texel: Float, draw: UInt32, into picture: any MTLTexture) -> Pass.Plan {
        switch self {
        case .scan(var scan, let keys):
            (scan.texel_size, scan.size, scan.seed.draw) = (texel, size, scan.seed.draw &+ draw)
            return scan.plan(of: page, relief: relief, moved: keys, into: picture)
        case .photograph(var photograph):
            photograph.size = size
            return photograph.plan(of: page, relief: relief, into: picture)
        }
    }
}

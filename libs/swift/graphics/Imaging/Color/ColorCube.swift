internal import Algorithms
public import Color
public import Foundation
public import ImagingLayout
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct ColorCube: Equatable, Sendable {
    private enum Keyword: String {
        case title = "TITLE"
        case size = "LUT_3D_SIZE"
        case minimum = "DOMAIN_MIN"
        case maximum = "DOMAIN_MAX"
        case range = "LUT_3D_INPUT_RANGE"
    }

    public let size: Int
    public let minimum: SIMD3<Float>
    public let maximum: SIMD3<Float>
    public let interpolation: Lut_interpolation_code
    internal let table: ColorTable

    public init(
        size: Int, samples: [SIMD3<Float>], minimum: SIMD3<Float> = .zero, maximum: SIMD3<Float> = .one, interpolation: Lut_interpolation_code = .lut_interpolation_code_tetrahedral
    ) throws(RenderingError) {
        let isCube = size > 0 && samples.count / size / size == size && samples.count.isMultiple(of: size * size)
        let colors: [SIMD3<Float>] = samples + [minimum, maximum]
        try RenderingError.require(isCube && colors.allSatisfy(\.isFinite) && all(minimum .< maximum), .parameters)
        (self.size, self.minimum, self.maximum, self.interpolation) = (size, minimum, maximum, interpolation)
        table = ColorTable(width: size * size, texels: samples.map { sample in SIMD4(sample, 1) })
    }

    // --- [FILES]

    public init(contentsOf url: URL, interpolation: Lut_interpolation_code = .lut_interpolation_code_tetrahedral) throws(RenderingError) {
        let contents = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a color table") }, { try String(contentsOf: url, encoding: .utf8) })
        let rows = contents.split(whereSeparator: \.isNewline).map { line in line.prefix { letter in letter != "#" }.split(whereSeparator: \.isWhitespace) }.filter { row in !row.isEmpty }
        let (colors, stated) = rows.partitioned { row in row[0].first?.isLetter == true }
        let header = Dictionary(grouping: stated) { row in Keyword(rawValue: String(row[0])) }.mapValues { rows in rows[0].dropFirst().compactMap { number in Float(number) } }
        let samples = colors.compactMap { row in Self.color(row.compactMap { number in Float(number) }) }
        func bound(_ keyword: Keyword, _ end: Int, else standard: SIMD3<Float>) -> SIMD3<Float>? {
            let numbers = header[keyword] ?? header[.range].map { range in range.dropFirst(end).prefix(1).flatMap { value in [value, value, value] } }
            return numbers.map(Self.color) ?? standard
        }
        switch (header[nil], header[.size]?.first.flatMap { Int(exactly: $0) }, bound(.minimum, 0, else: .zero), bound(.maximum, 1, else: .one)) {
        case (nil, let size?, let minimum?, let maximum?) where samples.count == colors.count:
            try self.init(size: size, samples: samples, minimum: minimum, maximum: maximum, interpolation: interpolation)
        default: throw .unreadable(url, as: "a color table")
        }
    }

    public func write(to url: URL) throws(RenderingError) { try RenderingError.bridging(as: RenderingError.unwritten) { try Data(text.utf8).write(to: url, options: .atomic) } }

    public var text: String {
        func numbers(_ color: SIMD3<Float>) -> String { "\(color.x) \(color.y) \(color.z)" }
        let header = ["\(Keyword.size.rawValue) \(size)", "\(Keyword.minimum.rawValue) \(numbers(minimum))", "\(Keyword.maximum.rawValue) \(numbers(maximum))"]
        return (header + table.texels.map { texel in numbers(simd_make_float3(texel)) }).joined(separator: "\n") + "\n"
    }

    private static func color(_ numbers: [Float]) -> SIMD3<Float>? { numbers.count == 3 ? SIMD3(numbers[0], numbers[1], numbers[2]) : nil }

    // --- [BAKING]

    public init(
        baking steps: [ColorStep], covering gamut: Gamut = .displayP3, upTo light: Float = 1, size: Int = 49, using renderer: Renderer
    ) async throws(RenderingError) {
        try RenderingError.require(steps.allSatisfy(\.followsColorAlone), .parameters)
        let program = try ImageColorProgram(steps.map { step throws(RenderingError) in try ImageColorStep(step) }, on: renderer.device, alpha: .straight)
        try await self.init(covering: gamut, upTo: light, size: size, using: renderer) { lattice, shown, graph throws(RenderingError) in
            try graph.encode(program.passes(from: lattice, into: shown))
        }
    }

    internal init(
        covering gamut: Gamut, upTo light: Float, size: Int, using renderer: Renderer,
        _ graded: (_ lattice: any MTLTexture, _ shown: any MTLTexture, inout PassGraph) throws(RenderingError) -> Void
    ) async throws(RenderingError) {
        let device = renderer.device
        try RenderingError.require(size > 1 && size <= device.maximumTexture2DExtent / size && light > 0 && light.isFinite, .parameters)
        let primaries = gamut.conversion(to: .sRGB) * Double(light)
        let columns = [primaries[0], primaries[1], primaries[2]]
        let most = Gamut.sRGB.encode(columns.reduce(SIMD3<Double>.zero) { sum, column in sum + simd_max(column, .zero) })
        let beneath = Gamut.sRGB.encode(columns.reduce(SIMD3<Double>.zero) { sum, column in sum + simd_min(column, .zero) }, mirrored: false)
        let least = simd_max(beneath, -most)
        let nodes = (0..<(size * size * size)).map { index -> SIMD4<Float> in
            let (across, down, deep) = (index % size, index / size % size, index / size / size)
            let place = SIMD3<Double>(Double(across), Double(down), Double(deep)) / Double(size - 1)
            return SIMD4(SIMD3<Float>(Gamut.sRGB.decode(least + (most - least) * place, mirrored: false)), 1)
        }
        let lattice = try ImageGPU.table(nodes, on: device, rowWidth: size * size)
        let shown = try ImageGPU.texture(on: device, width: size * size, height: size, format: .rgba32Float, storage: .shared, usage: [.shaderRead, .shaderWrite])
        let ticket = try await renderer.offscreen.submit { graph throws(RenderingError) in try graded(lattice, shown, &graph) }
        _ = try await ticket.completion()
        let samples = ImageGPU.texels(of: shown).map { texel in SIMD3<Float>(Gamut.sRGB.encode(SIMD3<Double>(simd_make_float3(texel)), mirrored: false)) }
        try self.init(size: size, samples: samples, minimum: SIMD3(least), maximum: SIMD3(most))
    }
}

internal import Algorithms
internal import Concurrency
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImagePrint: Sendable {
    @MemberwiseInit(.public) public struct Raster: Sendable {
        public var marks: Print_raster
        public var diffusion: Plate_diffusion = Plate_diffusion()
    }

    @MemberwiseInit(.public) public struct Sheet: Sendable {
        public var paper: Paper_sheet = .flat
        public var relief: (any MTLTexture)? = nil
        public var bends: (any MTLTexture)? = nil
        public var copies: [Photocopier] = []
        public var raster: Raster? = nil
        public var scan: Scanned_sheet? = nil
        public var illuminant: Print_illuminant? = nil
    }

    public struct Plates: Sendable {
        public let separations: [any MTLTexture]
        public let screenEdges: [any MTLTexture]
        public let impressions: [any MTLTexture]
        fileprivate let screening: [Pass]
        fileprivate let inked: Pass
        public var passes: [Pass] { screening + [inked] }

        public func bitmaps() throws(RenderingError) -> (textures: [any MTLTexture], passes: [Pass]) {
            let targets = try screenEdges.map { edges throws(RenderingError) in try ImageGPU.surface(edges, format: .rgba8Unorm) }
            return (targets, screening + zip(screenEdges, targets).map { edges, target in ImageGPU.kernel("plate_bitmap", into: target, reading: [edges]) })
        }
    }

    public let process: Print_process
    private let inks: any MTLTexture
    private let films: [any MTLTexture]
    private let thresholds: any MTLTexture

    var reads: [any MTLTexture] { films + [inks, thresholds] }

    // --- [PLATES]

    @concurrent public init(_ process: Print_process, using renderer: Renderer, rounds: Int = 6, mark: (any MTLTexture)? = nil) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let device = renderer.device
        let (count, most, side) = (Int(process.count), Int(Print_limit.print_limit_plates.rawValue), Int(Screen_tile.screen_tile_side.rawValue))
        try RenderingError.require(1...most ~= count, .capacity(count, limit: most))
        try RenderingError.require(1...32 ~= rounds && process.texel_size > 0 && process.texel_size.isFinite, .parameters)
        func surface(_ width: Int, _ height: Int, _ format: MTLPixelFormat = .rgba32Float) throws(RenderingError) -> any MTLTexture {
            try ImageGPU.texture(on: device, width: width, height: height, format: format, storage: .private, usage: [.shaderRead, .shaderWrite])
        }
        let lattice = Int(Separation_table.separation_table_side.rawValue)
        let inks = try surface(Int(Ink_table.ink_table_width.rawValue), count)
        let films = try (0..<Self.halves(of: process)).map { _ throws(RenderingError) in try surface(lattice * lattice, lattice) }
        let thresholds = try surface(side, side * count, .r32Float)
        let plates = withUnsafeBytes(of: process.plates) { bytes in unsafe Array(bytes.bindMemory(to: Print_plate.self).prefix(count)) }
        let record = Pass.Argument.value(process)
        let screens = try plates.enumerated().map { index, plate throws(RenderingError) in
            let tiles = try (0..<4).map { _ throws(RenderingError) in try surface(side, side, .rgba32Float) }
            let screen = Pass.Argument.value(plate.screen)
            func ranked(_ order: any MTLTexture, into ranks: any MTLTexture, sorting rows: any MTLTexture) -> [Pass] {
                [ImageGPU.kernel("order_rows", into: rows, reading: [order]), ImageGPU.kernel("screen_thresholds", into: ranks, reading: [order, rows])]
            }
            func spread(from ranks: (any MTLTexture)?) -> [Pass] {
                [ImageGPU.kernel("grain_rows", into: tiles[0], reading: [ranks], buffers: [screen]), ImageGPU.kernel("grain_order", into: tiles[1], reading: [tiles[0]], buffers: [screen])]
            }
            let ordered =
                plate.screen.grain.dot > 0
                ? spread(from: nil) + (1..<rounds).flatMap { _ in ranked(tiles[1], into: tiles[2], sorting: tiles[3]) + spread(from: tiles[2]) }
                : [ImageGPU.kernel("screen_order", into: tiles[1], reading: [mark], buffers: [screen])]
            let tile = try surface(side, side, .r32Float)
            return ordered + ranked(tiles[1], into: tile, sorting: tiles[3]) + [
                .encode(label: "Print screen", reads: [tile], writes: [thresholds]) { scope in scope.copy(from: tile, to: thresholds, at: MTLOrigin(x: 0, y: side * index, z: 0)) }
            ]
        }
        self.process = process
        self.inks = inks
        self.films = films
        self.thresholds = thresholds
        let prepared =
            [ImageGPU.kernel("ink_films", into: inks, buffers: [record]), Self.kernel("separation_table", into: films, reading: [.texture(2): .texture(inks)], record: record)]
            + screens.flatMap(\.self)
        _ = try await renderer.run(prepared)
    }

    func record(at corner: SIMD2<Float>?) -> Halftone {
        func handle(_ texture: (any MTLTexture)?) -> metal_table_texture { .init(handle: texture?.gpuResourceID._impl ?? 0) }
        return Halftone(first: handle(films[0]), second: handle(films.dropFirst().first), inks: handle(inks), thresholds: handle(thresholds), corner: corner ?? process.center, process: process)
    }

    // --- [SHEETS]

    public func passes(from source: any MTLTexture, onto sheet: Sheet = Sheet(), into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let plates = try plates(from: source, onto: sheet, matching: target)
        let record = Pass.Argument.value(process)
        let paper = Pass.Argument.value(sheet.paper)
        let page = try sheet.scan == nil ? target : ImageGPU.surface(target, format: .rgba16Float)
        let bindings: [Pass.Binding: Pass.Argument] = [
            .texture(0): .texture(page), .texture(1): Self.pair(plates.impressions), .texture(3): .texture(inks), .texture(4): .texture(sheet.relief), .buffer(0): record, .buffer(2): paper
        ]
        let lit =
            try sheet.illuminant.map { illuminant throws(RenderingError) in
                let lamp = try ImageGPU.surface(page, width: Int(print_lamp_table_width), height: Int(print_lamp_table_height), format: .rgba32Float)
                return [
                    ImageGPU.kernel("print_lamp_table", into: lamp, buffers: [.value(illuminant)]),
                    Pass("printed_sheet_illuminated", bindings: bindings.merging([.texture(5): .texture(lamp)]) { _, lamp in lamp }, library: .rendering)
                ]
            } ?? [Pass("printed_sheet", bindings: bindings, library: .rendering)]
        let scanned = [sheet.scan].compactMap(\.self).map { scan in ImageGPU.kernel("scanned_sheet", into: target, reading: [page], buffers: [.value(scan)]) }
        return plates.passes + lit + scanned
    }

    public func plates(from source: any MTLTexture, onto sheet: Sheet = Sheet(), matching target: any MTLTexture) throws(RenderingError) -> Plates {
        try ImageGPU.match([source], target, sampling: [sheet.relief, sheet.bends].compactMap(\.self))
        try ImageGPU.requireDisjoint(reads, from: target)
        let record = Pass.Argument.value(process)
        func planes() throws(RenderingError) -> [any MTLTexture] { try films.map { _ throws(RenderingError) in try ImageGPU.surface(target, format: .rgba16Float) } }
        let sheets = try sheet.copies.prefix(2).map { _ throws(RenderingError) in try ImageGPU.surface(target, format: .rgba16Float) }
        let originals = [source] + sheets.cycled().prefix(sheet.copies.count)
        let copied = zip(sheet.copies, originals.adjacentPairs()).map { copier, pictures in ImageGPU.kernel("photocopied", into: pictures.1, reading: [pictures.0], buffers: [.value(copier)]) }
        let (tones, plates, impressions) = (try planes(), try planes(), try planes())
        let separated = Self.kernel("plate_separations", into: tones, reading: [.texture(2): .texture(originals.last), .texture(3): Self.pair(films)])
        let exposed =
            switch sheet.raster {
            case let raster?: try struck(tones, by: raster, into: plates)
            case nil:
                [
                    Self.kernel(
                        "plate_screens", into: plates, reading: [.texture(2): Self.pair(tones), .texture(4): .texture(thresholds), .texture(5): .texture(inks), .texture(6): .texture(sheet.bends)],
                        record: record)
                ]
            }
        let inked = Self.kernel("ink_impressions", into: impressions, reading: [.texture(2): Self.pair(plates), .texture(4): .texture(sheet.relief), .texture(5): .texture(inks)], record: record)
        return Plates(separations: tones, screenEdges: plates, impressions: impressions, screening: copied + [separated] + exposed, inked: inked)
    }

    public func material(
        from source: any MTLTexture, onto sheet: Sheet = Sheet(), reflectance: any MTLTexture, heightSlopeCoverage: any MTLTexture, inkTransmissionRoughness: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([heightSlopeCoverage, inkTransmissionRoughness], reflectance)
        try ImageGPU.requireDisjoint([heightSlopeCoverage], from: inkTransmissionRoughness)
        let plates = try plates(from: source, onto: sheet, matching: reflectance)
        return plates.passes + [
            Pass(
                "printed_sheet_material",
                bindings: [
                    .texture(0): .texture(reflectance), .texture(1): .texture(heightSlopeCoverage), .texture(2): .texture(inkTransmissionRoughness), .texture(3): Self.pair(plates.impressions),
                    .texture(5): .texture(inks), .texture(6): .texture(sheet.relief), .buffer(0): .value(process), .buffer(2): .value(sheet.paper)
                ], library: .rendering)
        ]
    }

    public static func relief(of paper: Paper_sheet, process: Print_process, into target: any MTLTexture, loss: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        try loss.map { loss throws(RenderingError) in try ImageGPU.match([target], loss) }
        return [Pass("sheet_relief", bindings: [.texture(0): .texture(target), .texture(1): .texture(loss), .buffer(0): .value(process), .buffer(2): .value(paper)], library: .rendering)]
    }

    private func struck(_ tones: [any MTLTexture], by raster: Raster, into plates: [any MTLTexture]) throws(RenderingError) -> [Pass] {
        let inch: Float = 0.0254
        func dots(_ pixels: Int, _ resolution: Float) throws(RenderingError) -> Int {
            switch Int(exactly: (Float(pixels) * process.texel_size / inch * resolution).rounded(.up)) {
            case let count? where count > 0: count
            default: throw .unmet(.parameters)
            }
        }
        let (rows, width, height) = (Int(Diffusion_tile.diffusion_tile_rows.rawValue), Int(Diffusion_tile.diffusion_tile_width.rawValue), Int(Diffusion_tile.diffusion_tile_height.rawValue))
        return try zip(tones, plates).enumerated().map { half, planes throws(RenderingError) in
            let raised = try ImageGPU.surface(planes.1, width: dots(planes.1.width, raster.marks.resolution.x), height: dots(planes.1.height, raster.marks.resolution.y), format: .rgba16Float)
            var (diffusion, marks) = (raster.diffusion, raster.marks)
            diffusion.seed &+= UInt32(half)
            marks.texel_size = process.texel_size
            let tiles = MTLSize(width: 1 + (raised.width - 1) / width, height: 1 + (raised.height - 1) / height, depth: 1)
            return [
                ImageGPU.kernel(
                    "plate_diffusion", into: raised, reading: [planes.0], buffers: [.value(diffusion)], grid: .threadgroups(tiles, threadsPerThreadgroup: MTLSize(width: rows, height: 1, depth: 1))),
                ImageGPU.kernel("raster_marks", into: planes.1, reading: [raised], buffers: [.value(marks)])
            ]
        }.flatMap(\.self)
    }

    // --- [BINDINGS]

    private static func halves(of process: Print_process) -> Int { (Int(process.count) + 3) / 4 }

    private static func pair(_ planes: [any MTLTexture]) -> Pass.Argument { .textures([planes.first, planes.dropFirst().first]) }

    private static func kernel(_ function: String, into planes: [any MTLTexture], reading inputs: [Pass.Binding: Pass.Argument], record: Pass.Argument? = nil) -> Pass {
        let held = [Pass.Binding.texture(0): pair(planes)].merging(inputs) { output, _ in output }
        return Pass(
            function, bindings: record.map { held.merging([.buffer(0): $0]) { _, record in record } } ?? held, library: .rendering,
            grid: .threads(MTLSize(width: planes[0].width, height: planes[0].height, depth: 1)))
    }
}

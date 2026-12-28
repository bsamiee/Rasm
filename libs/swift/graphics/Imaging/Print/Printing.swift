internal import Algorithms
internal import Concurrency
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImagePrint: Sendable {
    @MemberwiseInit(.public) public struct Plate: Sendable {
        public var name: String
        public var record: Print_plate
    }

    @MemberwiseInit(.public) public struct Raster: Sendable {
        public var marks: Print_raster
        public var diffusion: Plate_diffusion = Plate_diffusion()
    }

    @MemberwiseInit(.public) public struct Form: Sendable {
        public var guides: [(kind: Structure_source, picture: any MTLTexture)] = []
        public var smoothing: Double = 1.5
    }

    @MemberwiseInit(.public) public struct Sheet: Sendable {
        public var paper: Paper_sheet = .flat
        public var artwork: (any MTLTexture)? = nil
        public var relief: (any MTLTexture)? = nil
        public var bends: (any MTLTexture)? = nil
        public var form: Form = Form()
        public var copies: [Photocopier] = []
        public var raster: Raster? = nil
        public var scan: Scanned_sheet? = nil
        public var lamp: Viewing_lamp = Viewing_lamp()
    }

    public struct Plates: Sendable {
        public let separations: any MTLTexture
        public let screenEdges: any MTLTexture
        public let impressions: any MTLTexture
        public let relief: any MTLTexture
        public let separating: [Pass]
        fileprivate let rows: [(any MTLTexture)?]
        fileprivate let screening: [Pass]
        fileprivate let inking: [Pass]
        public var passes: [Pass] { separating + screening + inking }
    }

    public let plates: [Plate]
    public private(set) var process: Print_process
    private let inks: any MTLTexture
    private let films: any MTLTexture
    private let thresholds: any MTLTexture

    var reads: [any MTLTexture] { [films, inks, thresholds] }

    private var groups: Int { (plates.count + 3) / 4 }

    // --- [TABLES]

    @concurrent public init(_ process: Print_process, plates: [Plate], using renderer: Renderer, rounds: Int = 6, mark: (any MTLTexture)? = nil) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let device = renderer.device
        let (count, most, tile) = (plates.count, Int(Plate_limit.plate_limit_count.rawValue), Int(Screen_tile.screen_tile_side.rawValue))
        try RenderingError.require(1...most ~= count, .capacity(count, limit: most))
        try RenderingError.require(1...32 ~= rounds && process.texel_size > 0 && process.texel_size.isFinite, .parameters)
        func surface(_ width: Int, _ height: Int, _ format: MTLPixelFormat = .rgba32Float) throws(RenderingError) -> any MTLTexture {
            try ImageGPU.texture(on: device, width: width, height: height, format: format, storage: .private, usage: [.shaderRead, .shaderWrite])
        }
        var held = process
        held.count = UInt32(count)
        let record = Self.record(held, plates)
        let inks = try surface(Int(Ink_table.ink_table_width.rawValue), count)
        let sides = sequence(first: Int(Separation_table.separation_table_coarsest.rawValue)) { side in side < Int(Separation_table.separation_table_side.rawValue) ? 2 * side - 1 : nil }
        let tables = try sides.map { side throws(RenderingError) in try surface(side * side, side * ((count + 3) / 4)) }
        let solved = zip(tables, [nil] + tables.map(Optional.some)).map { table, coarser in ImageGPU.kernel("imaging_separation_table", into: table, reading: [inks, coarser], buffers: [record]) }
        let thresholds = try surface(tile, tile * count, .r32Float)
        let screens = try plates.enumerated().map { index, plate throws(RenderingError) in
            try Self.screened(plate.record.screen, rounds: rounds, mark: mark, into: thresholds, at: tile * index) { format throws(RenderingError) in try surface(tile, tile, format) }
        }
        (self.plates, self.process, self.inks, self.thresholds) = (plates, held, inks, thresholds)
        films = tables[tables.endIndex - 1]
        _ = try await renderer.run([ImageGPU.kernel("imaging_ink_table", into: inks, buffers: [record])] + solved + screens.flatMap(\.self))
    }

    private static func screened(
        _ screen: Print_screen, rounds: Int, mark: (any MTLTexture)?, into thresholds: any MTLTexture, at row: Int, surface: (MTLPixelFormat) throws(RenderingError) -> any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        let tiles = try (0..<4).map { _ throws(RenderingError) in try surface(.rgba32Float) }
        let tile = try surface(.r32Float)
        let record = Pass.Argument.value(screen)
        func ranked(_ order: any MTLTexture, into ranks: any MTLTexture) -> [Pass] {
            [ImageGPU.kernel("imaging_order_rows", into: tiles[3], reading: [order]), ImageGPU.kernel("imaging_screen_thresholds", into: ranks, reading: [order, tiles[3]])]
        }
        func spread(from ranks: (any MTLTexture)?) -> [Pass] {
            [ImageGPU.kernel("imaging_grain_rows", into: tiles[0], reading: [ranks], buffers: [record]), ImageGPU.kernel("imaging_grain_order", into: tiles[1], reading: [tiles[0]], buffers: [record])]
        }
        let ordered =
            screen.grain.dot > 0
            ? spread(from: nil) + (1..<rounds).flatMap { _ in ranked(tiles[1], into: tiles[2]) + spread(from: tiles[2]) }
            : [ImageGPU.kernel("imaging_screen_order", into: tiles[1], reading: [mark], buffers: [record])]
        return ordered + ranked(tiles[1], into: tile) + [
            .encode(label: "Print screen", reads: [tile], writes: [thresholds]) { scope in scope.copy(from: tile, to: thresholds, at: MTLOrigin(x: 0, y: row, z: 0)) }
        ]
    }

    // --- [VIEWS]

    public func shown(texelSize: Float, center: SIMD2<Float> = .zero, size: SIMD2<Float> = .zero) -> Self {
        var next = self
        (next.process.texel_size, next.process.center, next.process.size) = (texelSize, center, size)
        return next
    }

    public func drawn(paper: UInt32? = nil, registration: UInt32? = nil, screen: UInt32? = nil, press: UInt32? = nil) -> Self {
        var next = self
        next.process.paper.draw = paper ?? process.paper.draw
        next.process.registration.draw = registration ?? process.registration.draw
        next.process.screen.draw = screen ?? process.screen.draw
        next.process.press.draw = press ?? process.press.draw
        return next
    }

    func record(at corner: SIMD2<Float>?) -> ImageRecord {
        func handle(_ texture: any MTLTexture) -> metal_table_texture { .init(handle: texture.gpuResourceID._impl) }
        let halftone = Halftone(films: handle(films), inks: handle(inks), thresholds: handle(thresholds), corner: corner ?? process.center, process: process)
        return ImageRecord(halftone, reading: reads, followedBy: [ImageRecord(packing: plates.map(\.record))])
    }

    private func placed(on target: any MTLTexture) -> Print_process {
        var held = process
        held.size = process.size == .zero ? SIMD2(Float(target.width), Float(target.height)) * process.texel_size : process.size
        return held
    }

    // --- [SHOP]

    public func overprints(into chart: any MTLTexture) throws(RenderingError) -> Pass {
        try RenderingError.requireDisjoint(reads, from: chart)
        return ImageGPU.kernel("imaging_overprint_chart", into: chart, reading: [inks], buffers: [Self.record(process, plates)])
    }

    public func bits(
        of made: Plates, on setter: Plate_setter, bends: (any MTLTexture)? = nil, labels: (any MTLTexture)? = nil, rows: Int? = nil
    ) throws(RenderingError) -> (image: any MTLTexture, passes: [Pass]) {
        try RenderingError.require(setter.resolution > 0 && setter.first_column.isMultiple(of: 8), .parameters)
        let plate = plate_extent(setter)
        let height = rows ?? Int(plate.rows) - Int(setter.first_row)
        let image = try Self.planes(made.separations, width: (Int(plate.columns) - Int(setter.first_column) + 7) / 8, height: height, count: plates.count, format: .r8Unorm)
        let exposed = ImageGPU.kernel(
            "imaging_plate_bits", into: image, reading: [made.separations, thresholds, nil, bends, labels] + made.rows,
            buffers: [Self.record(placed(on: made.separations), plates), nil, .value(setter)], grid: Self.grid(image, depth: plates.count))
        return (image, made.separating + [exposed])
    }

    // --- [SHEETS]

    public func passes(from source: any MTLTexture, onto sheet: Sheet = Sheet(), into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let plates = try plates(from: source, onto: sheet, matching: target)
        let page = try sheet.scan == nil ? target : ImageGPU.surface(target, format: .rgba16Float)
        let (lamp, lighting) = try lit(by: sheet.lamp, matching: target)
        let printed = ImageGPU.kernel(
            "printed_sheet", into: page, reading: [plates.impressions, inks, sheet.relief, plates.relief, lamp], buffers: [Self.record(placed(on: target), self.plates), nil, .value(sheet.paper)])
        let scanned = [sheet.scan].compactMap(\.self).map { scan in ImageGPU.kernel("scanned_sheet", into: target, reading: [page], buffers: [.value(scan)]) }
        return plates.passes + [lighting, printed] + scanned
    }

    public func material(
        from source: any MTLTexture, onto sheet: Sheet = Sheet(), reflectance: any MTLTexture, heightSlopeCoverage: any MTLTexture, inkTransmissionRoughness: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([heightSlopeCoverage, inkTransmissionRoughness], reflectance)
        try RenderingError.requireDisjoint([heightSlopeCoverage], from: inkTransmissionRoughness)
        let plates = try plates(from: source, onto: sheet, matching: reflectance)
        let (lamp, lighting) = try lit(by: sheet.lamp, matching: reflectance)
        return plates.passes + [
            lighting,
            ImageGPU.kernel(
                "printed_sheet_material", into: reflectance, alsoWriting: [heightSlopeCoverage, inkTransmissionRoughness], reading: [plates.impressions, inks, sheet.relief, plates.relief, lamp],
                buffers: [Self.record(placed(on: reflectance), self.plates), nil, .value(sheet.paper)])
        ]
    }

    public func plates(from source: any MTLTexture, onto sheet: Sheet = Sheet(), matching target: any MTLTexture) throws(RenderingError) -> Plates {
        try ImageGPU.match([source], target, sampling: [sheet.relief, sheet.bends].compactMap(\.self))
        try RenderingError.requireDisjoint(reads, from: target)
        let record = Self.record(placed(on: target), plates)
        func planes(_ count: Int) throws(RenderingError) -> any MTLTexture { try Self.planes(target, width: target.width, height: target.height, count: count, format: .rgba16Float) }
        func kernel(_ function: String, into image: any MTLTexture, reading inputs: [(any MTLTexture)?]) -> Pass {
            ImageGPU.kernel(function, into: image, reading: inputs, buffers: [record], grid: Self.grid(image, depth: groups))
        }
        let sheets = try sheet.copies.prefix(2).map { _ throws(RenderingError) in try ImageGPU.surface(target, format: .rgba16Float) }
        let originals = [source] + sheets.cycled().prefix(sheet.copies.count)
        let copied = zip(sheet.copies, originals.adjacentPairs()).map { copier, pictures in ImageGPU.kernel("photocopied", into: pictures.1, reading: [pictures.0], buffers: [.value(copier)]) }
        let (solved, tones, edges, impressions) = (try planes(groups), try planes(groups), try planes(groups), try planes(2 * groups))
        let separated = [kernel("imaging_plate_separations", into: solved, reading: [originals.last, films, sheet.artwork]), kernel("imaging_plate_traps", into: tones, reading: [solved, inks])]
        let isFollowing = plates.contains { $0.record.screen.layout == .screen_layout_form }
        let followed = try isFollowing ? followed(sheet.form, of: originals.last ?? source, toned: tones) : (rows: [], passes: [])
        let exposed =
            try sheet.raster.map { raster throws(RenderingError) in try struck(tones, by: raster, into: edges) } ?? [
                kernel("imaging_plate_screens", into: edges, reading: [tones, thresholds, sheet.bends] + followed.rows)
            ]
        let relief = try ImageGPU.surface(target, format: .r32Float)
        let inked = [
            kernel("imaging_impressions", into: impressions, reading: [edges, tones, sheet.relief]), ImageGPU.kernel("imaging_print_relief", into: relief, reading: [impressions], buffers: [record])
        ]
        return Plates(
            separations: tones, screenEdges: edges, impressions: impressions, relief: relief, separating: copied + separated + followed.passes, rows: followed.rows, screening: exposed, inking: inked)
    }

    private func followed(_ form: Form, of picture: any MTLTexture, toned tones: any MTLTexture) throws(RenderingError) -> (rows: [(any MTLTexture)?], passes: [Pass]) {
        let limit = Int(Screen_tile.screen_tile_fields.rawValue)
        let fields = (0..<limit).map { field in plates.firstIndex { plate in plate.record.screen.layout == .screen_layout_form && Int(plate.record.screen.field) == field } }
        let guides = form.guides.isEmpty ? [(kind: Structure_source.structure_source_picture, picture: picture)] : form.guides
        let tensors = try guides.map { _ throws(RenderingError) in try ImageGPU.surface(picture) }
        let measured = guides.enumerated().map { index, guide in
            Pass(
                "imaging_structure_tensor", bindings: Pass.bindings([tensors[index], guide.picture, index > 0 ? tensors[index - 1] : nil]), library: .imaging,
                constants: [Int(structure_constant_source): .uint32(guide.kind.rawValue)])
        }
        let directions = tensors[tensors.endIndex - 1]
        let solved = try fields.map { plate throws(RenderingError) in
            try plate.map { plate throws(RenderingError) in
                let screen = plates[plate].record.screen
                let rows = ImageRows(screen_stripes(screen, process.texel_size, UInt32(plate % 4)), over: SIMD2(picture.width, picture.height))
                let textures = try rows.sizes.map { size throws(RenderingError) in try ImageGPU.surface(picture, width: size.x, height: size.y) }
                return try rows.passes(into: textures, following: directions, tone: screen.crowding == .zero ? nil : Self.plane(plate / 4, of: tones))
            }
        }
        return (solved.map { $0?.stripes } + solved.map { $0?.waves }, measured + (try ImageConvolution.smooth(form.smoothing, in: directions)) + solved.flatMap { $0?.passes ?? [] })
    }

    public static func relief(of paper: Paper_sheet, process: Print_process, into target: any MTLTexture, loss: (any MTLTexture)? = nil) throws(RenderingError) -> [Pass] {
        try loss.map { loss throws(RenderingError) in try ImageGPU.match([target], loss) }
        return [Pass("sheet_relief", bindings: [.texture(0): .texture(target), .texture(1): .texture(loss), .buffer(0): .value(process), .buffer(2): .value(paper)], library: .imaging)]
    }

    private func lit(by lamp: Viewing_lamp, matching target: any MTLTexture) throws(RenderingError) -> (table: any MTLTexture, pass: Pass) {
        let table = try ImageGPU.surface(target, width: Int(metal_spectral_bands), height: plates.count + 1)
        return (table, ImageGPU.kernel("imaging_lamp_table", into: table, buffers: [Self.record(process, plates), nil, .value(lamp)]))
    }

    private func struck(_ tones: any MTLTexture, by raster: Raster, into edges: any MTLTexture) throws(RenderingError) -> [Pass] {
        let inch: Float = 0.0254
        func dots(_ pixels: Int, _ resolution: Float) throws(RenderingError) -> Int {
            switch Int(exactly: (Float(pixels) * process.texel_size / inch * resolution).rounded(.up)) {
            case let count? where count > 0: count
            default: throw .unmet(.parameters)
            }
        }
        let (rows, width, height) = (Int(Diffusion_tile.diffusion_tile_rows.rawValue), Int(Diffusion_tile.diffusion_tile_width.rawValue), Int(Diffusion_tile.diffusion_tile_height.rawValue))
        return try (0..<groups).map { group throws(RenderingError) in
            let raised = try ImageGPU.surface(edges, width: dots(edges.width, raster.marks.resolution.x), height: dots(edges.height, raster.marks.resolution.y), format: .rgba16Float)
            var (diffusion, marks) = (raster.diffusion, raster.marks)
            diffusion.seed &+= UInt32(group)
            marks.texel_size = process.texel_size
            let tiles = MTLSize(width: 1 + (raised.width - 1) / width, height: 1 + (raised.height - 1) / height, depth: 1)
            return [
                ImageGPU.kernel(
                    "imaging_plate_diffusion", into: raised, reading: [try Self.plane(group, of: tones)], buffers: [.value(diffusion)],
                    grid: .threadgroups(tiles, threadsPerThreadgroup: MTLSize(width: rows, height: 1, depth: 1))),
                ImageGPU.kernel("imaging_raster_marks", into: try Self.plane(group, of: edges), reading: [raised], buffers: [.value(marks)])
            ]
        }.flatMap(\.self)
    }

    // --- [BINDINGS]

    private static func plane(_ index: Int, of planes: any MTLTexture) throws(RenderingError) -> any MTLTexture {
        switch planes.makeTextureView(pixelFormat: planes.pixelFormat, textureType: .type2D, levels: 0..<1, slices: index..<index + 1) {
        case let view?: view
        case nil: throw .unmet(.textureType(.type2D))
        }
    }

    private static func record(_ process: Print_process, _ plates: [Plate]) -> Pass.Argument {
        .bytes(withUnsafeBytes(of: process) { bytes in unsafe Array(bytes) } + plates.map(\.record).withUnsafeBytes { bytes in unsafe Array(bytes) })
    }

    private static func grid(_ image: any MTLTexture, depth: Int) -> Pass.Grid { .threads(MTLSize(width: image.width, height: image.height, depth: depth)) }

    private static func planes(_ reference: any MTLTexture, width: Int, height: Int, count: Int, format: MTLPixelFormat) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        (descriptor.textureType, descriptor.arrayLength, descriptor.storageMode, descriptor.usage) = (.type2DArray, count, .private, [.shaderRead, .shaderWrite])
        return try reference.device.texture(descriptor)
    }
}

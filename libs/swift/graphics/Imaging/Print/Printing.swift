internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImagePrint: Sendable {
    @MemberwiseInit(.public) public struct Plate: Sendable {
        public var name: String
        public var record: Print_plate
    }

    @MemberwiseInit(.public) public struct Sheet: Sendable {
        public var paper: Paper_sheet = unsafe Whole_sheet.flat.paper
        public var folds: [Sheet_crease] = []
        public var curls: [Paper_curl] = []
        public var rips: [Paper_rip] = []
        public var points: [Rip_point] = []
        public var fasteners: [Paper_fastener] = []
        public var waves: [Paper_waves] = []
        public var marks: [Paper_marks] = []

        @unsafe fileprivate func whole(in arena: RecordArena) -> Whole_sheet {
            unsafe Whole_sheet(
                paper: paper, folds: .init(first: arena.list(folds), count: UInt32(clamping: folds.count), offset: 0),
                curls: .init(first: arena.list(curls), count: UInt32(clamping: curls.count), offset: 0), rips: .init(first: arena.list(rips), count: UInt32(clamping: rips.count), offset: 0),
                points: .init(first: arena.list(points), count: UInt32(clamping: points.count), offset: 0),
                fasteners: .init(first: arena.list(fasteners), count: UInt32(clamping: fasteners.count), offset: 0),
                waves: .init(first: arena.list(waves), count: UInt32(clamping: waves.count), offset: 0), marks: .init(first: arena.list(marks), count: UInt32(clamping: marks.count), offset: 0))
        }
    }

    public struct Screens: Sendable {
        public var process: Print_process
        private let plates: [Print_plate]
        private let films: any MTLTexture
        private let inks: any MTLTexture
        private let thresholds: any MTLTexture

        fileprivate init(_ print: ImagePrint, on device: any MTLDevice) throws(RenderingError) {
            func table(_ width: Int, _ height: Int, _ format: MTLPixelFormat = .rgba32Float) throws(RenderingError) -> any MTLTexture {
                try ImageGPU.texture(on: device, width: width, height: height, format: format, storage: .private, usage: [.shaderRead, .shaderWrite])
            }
            let (count, side, tile) = (print.plates.count, Int(Separation_table.separation_table_side.rawValue), Int(Screen_tile.screen_tile_side.rawValue))
            (process, plates) = (print.process, print.plates.map(\.record))
            process.count = UInt32(clamping: count)
            films = try table(side * side, side * ((count + 3) / 4))
            inks = try table(Int(Ink_table.ink_table_width.rawValue), count)
            thresholds = try table(tile, tile * count, .r32Float)
        }

        fileprivate var planes: [print_role: any MTLTexture] { [.films: films, .inks: inks, .thresholds: thresholds] }

        func step(at corner: SIMD2<Float>?) -> ImageColorStep {
            ImageColorStep(
                "halftone", Halftone(films: .init(), inks: .init(), thresholds: .init(), corner: corner ?? process.center, process: process), rows: Data(of: plates),
                attaching: [(\.films, films), (\.inks, inks), (\.thresholds, thresholds)])
        }
    }

    public var process: Print_process
    public var plates: [Plate]
    public var impression: Int = 0
    public var sheet: Sheet = Sheet()
    public var lamp: Viewing_lamp = Viewing_lamp()
    public var head: Print_head? = nil
    public var setter: Plate_setter? = nil
    public var exposedRows: Int = 0
    public var slack: Float = 0.5
    public var interval: Float = 0
    public var motion: motion_field = .init()

    // --- [PLANS]

    public func plan(
        of picture: (any MTLTexture)? = nil, reading held: [print_role: any MTLTexture] = [:], writing planes: [print_role: any MTLTexture], window: SIMD2<Int>? = nil,
        on stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let reading = held.merging([picture].compactMap(\.self).map { (.picture, $0) }) { stated, _ in stated }
        let drawn = [print_role.picture, .separations, .artwork, .form, .bends].lazy.compactMap { role in reading[role] ?? planes[role] }.first
        let shown = planes.first { role, _ in (print_role.bare_sheet.rawValue..<print_role.rows.rawValue).contains(role.rawValue) && role != .inks }?.value ?? drawn
        return Pass.Plan(
            size: window ?? SIMD2(shown?.width ?? 1, shown?.height ?? 1), reading: reading.mapValues { .texture($0) }, writing: planes.mapValues { .texture($0) }, stream: stream, library: .imaging
        ) { [self] request, storage, size, refusal in
            let arena = RecordArena()
            let proof = unsafe Print_proof(
                process: process, plates: .init(first: arena.list(plates.map(\.record)), count: UInt32(clamping: plates.count), offset: 0), impression: UInt32(clamping: impression),
                columns: UInt32(clamping: drawn?.width ?? 1), rows: UInt32(clamping: drawn?.height ?? 1), exposed_rows: UInt32(clamping: exposedRows), head: head ?? Print_head(),
                setter: arena.list([setter].compactMap(\.self)), lamp: lamp, sheet: sheet.whole(in: arena), slack: slack, interval: interval, motion: motion)
            return unsafe withExtendedLifetime(arena) { unsafe withUnsafePointer(to: proof) { proof in unsafe imaging_print_plan(proof, request, storage, size, refusal) } }
        }
    }

    @concurrent public func screens(using renderer: Renderer, mark: (any MTLTexture)? = nil) async throws(RenderingError) -> Screens {
        try RenderingError.checkCancellation()
        try RenderingError.require(1...Int(Plate_limit.plate_limit_count.rawValue) ~= plates.count, .capacity(plates.count, limit: Int(Plate_limit.plate_limit_count.rawValue)))
        let screens = try Screens(self, on: renderer.device)
        _ = try await renderer.run([.plan(plan(reading: mark.map { [.mark: $0] } ?? [:], writing: screens.planes))])
        return screens
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PRESSES]

extension ImagePrint {
    public init(_ press: Print_proof, inks: [Print_ink] = [], on stock: Paper_stock? = nil) {
        let own = unsafe listed(press.plates.first, press.plates.count)
        let inked =
            own.isEmpty
            ? []
            : inks.enumerated().map { index, ink in
                var plate = own[index % own.count]
                (plate.ink, plate.neutral) = (ink, 0)
                return plate
            }
        var process = unsafe press.process
        process.stock = stock ?? process.stock
        self.init(
            process: process, plates: (inks.isEmpty ? own : inked).enumerated().map { index, record in Plate(name: "\(index + 1)", record: record) }, sheet: unsafe Sheet(press.sheet),
            lamp: unsafe press.lamp, head: unsafe press.head.marks.resolution.x > 0 ? press.head : nil)
    }
}

extension ImagePrint.Sheet {
    public init(_ sheet: Whole_sheet) {
        self = unsafe Self(
            paper: sheet.paper, folds: listed(sheet.folds.first, sheet.folds.count), curls: listed(sheet.curls.first, sheet.curls.count), rips: listed(sheet.rips.first, sheet.rips.count),
            points: listed(sheet.points.first, sheet.points.count), fasteners: listed(sheet.fasteners.first, sheet.fasteners.count), waves: listed(sheet.waves.first, sheet.waves.count),
            marks: listed(sheet.marks.first, sheet.marks.count))
    }
}

@unsafe private func listed<Row>(_ first: UnsafePointer<Row>?, _ count: UInt32) -> [Row] { unsafe Array(UnsafeBufferPointer(start: first, count: first == nil ? 0 : Int(count))) }

// --- [CAPTURES]

extension Imaging_scan {
    public func plan(of sheet: any MTLTexture, relief: (any MTLTexture)? = nil, moved keys: [Scan_key] = [], into picture: any MTLTexture) -> Pass.Plan {
        Pass.Plan(reading: captured(sheet, relief), writing: [.imaging_scan_role_picture: .texture(picture)], library: .imaging) { request, storage, size, refusal in
            unsafe keys.withUnsafeBufferPointer { keys in
                let scanned = unsafe Scanned_picture(
                    scan: self, keys: .init(first: keys.baseAddress, count: UInt32(clamping: keys.count), offset: 0), columns: UInt32(clamping: sheet.width), rows: UInt32(clamping: sheet.height))
                return unsafe withUnsafePointer(to: scanned) { scanned in unsafe imaging_scan_plan(scanned, request, storage, size, refusal) }
            }
        }
    }
}

extension Imaging_page_photograph {
    public func plan(of page: any MTLTexture, relief: (any MTLTexture)? = nil, into picture: any MTLTexture) -> Pass.Plan {
        let photographed = Photographed_page(photograph: self, columns: UInt32(clamping: page.width), rows: UInt32(clamping: page.height))
        return Pass.Plan(imaging_page_photograph_plan, photographed, reading: captured(page, relief), writing: [.imaging_scan_role_picture: .texture(picture)], library: .imaging)
    }
}

extension Photocopier {
    public func plan(of original: any MTLTexture, copies: Int = 1, into picture: (any MTLTexture)? = nil, toner: (any MTLTexture)? = nil) -> Pass.Plan {
        let made: [Imaging_copy_role: (any MTLTexture)?] = [.imaging_copy_role_picture: picture, .imaging_copy_role_toner: toner]
        let run = Imaging_copy_run(machine: self, copies: UInt32(clamping: copies), columns: UInt32(clamping: original.width), rows: UInt32(clamping: original.height))
        return Pass.Plan(imaging_copy_plan, run, reading: [.imaging_copy_role_original: .texture(original)], writing: made.compactMapValues(\.self).mapValues { .texture($0) }, library: .imaging)
    }
}

private func captured(_ sheet: any MTLTexture, _ relief: (any MTLTexture)?) -> [Imaging_scan_role: Pass.Plan.Resource?] {
    [.imaging_scan_role_reflectance: .texture(sheet), .imaging_scan_role_relief: relief.map { .texture($0) }]
}

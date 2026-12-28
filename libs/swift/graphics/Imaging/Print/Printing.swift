internal import Concurrency
internal import Foundation
public import ImagingLayout
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ImagePrint: Ranged, RecordGroup, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Plate: Sendable {
        public var name: String
        public var record: Print_plate
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Sheet: RecordGroup, Sendable {
        public var paper: Paper_sheet = unsafe Whole_sheet.flat.paper
        public var folds: [Sheet_crease] = []
        public var curls: [Paper_curl] = []
        public var rips: [Paper_rip] = []
        public var points: [Rip_point] = []
        public var fasteners: [Paper_fastener] = []
        public var waves: [Paper_waves] = []
        public var marks: [Paper_marks] = []

        public mutating func hold(in holder: inout RecordHolder) {
            holder.hold(&paper)
            holder.hold(&folds)
            holder.hold(&curls)
            holder.hold(&rips)
            holder.hold(&points)
            holder.hold(&fasteners)
            holder.hold(&waves)
            holder.hold(&marks)
        }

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
            let (count, side) = (print.plates.count, Int(Separation_table.separation_table_side.rawValue))
            (process, plates) = (print.process, print.plates.map(\.record))
            process.count = UInt32(clamping: count)
            films = try table(side * side, side * ((count + 3) / 4))
            inks = try table(Int(Ink_table.ink_table_width.rawValue), count)
            thresholds = try table(Int(Screen_tile.screen_tile_width.rawValue), Int(Screen_tile.screen_tile_side.rawValue) * count, .r32Float)
        }

        fileprivate var planes: [imaging_print_role: any MTLTexture] { [.films: films, .inks: inks, .thresholds: thresholds] }

        func step(at corner: SIMD2<Float>?) -> ImageColorStep {
            ImageColorStep(
                "imaging_halftone", Halftone(films: .init(), inks: .init(), thresholds: .init(), corner: corner ?? process.center, process: process), rows: RecordRows(plates),
                attaching: [(\.films, films), (\.inks, inks), (\.thresholds, thresholds)])
        }
    }

    public var process: Print_process
    public var plates: [Plate]
    public var impression: Int = 0
    public var sheet: Sheet = Sheet()
    public var lamp: Viewing_lamp = Viewing_lamp()
    public var light: Sheet_light = .window
    public var head: Print_head? = nil
    public var setter: Plate_setter? = nil
    public var exposedRows: Int = 0
    public var slack: Float = 0.5
    public var interval: Float = 0
    public var motion: motion_field = .init()

    public mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&process)
        plates.indices.forEach { index in holder.hold(&plates[index].record) }
        sheet.hold(in: &holder)
        holder.hold(&lamp)
        holder.hold(&light)
        holder.hold(&head)
        holder.hold(&setter)
    }

    // --- [PLANS]

    public func plan(
        of picture: (any MTLTexture)? = nil, reading held: [imaging_print_role: any MTLTexture] = [:], writing planes: [imaging_print_role: any MTLTexture], window: SIMD2<Int>? = nil,
        on stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan {
        let own: [imaging_print_role: any MTLTexture] = picture.map { picture in [.picture: picture] } ?? [:]
        let reading = held.merging(own) { stated, _ in stated }
        let drawn = [imaging_print_role.picture, .toner, .separations, .artwork, .form, .bends].lazy.compactMap { role in reading[role] ?? planes[role] }.first
        let sheets = imaging_print_role.bare_sheet.rawValue..<imaging_print_role.rows.rawValue
        let shown = planes.filter { role, _ in sheets.contains(role.rawValue) && role != .inks }.first?.value ?? drawn
        let extent = SIMD2<Int>(shown?.width ?? 1, shown?.height ?? 1)
        let (columns, rows) = (drawn?.width ?? 1, drawn?.height ?? 1)
        return Pass.Plan(size: window ?? extent, reading: reading.mapValues { .texture($0) }, writing: planes.mapValues { .texture($0) }, stream: stream, library: .imaging) {
            [self] request, storage, size, refusal in
            let arena = RecordArena()
            let proof = unsafe Print_proof(
                process: process, plates: .init(first: arena.list(plates.map(\.record)), count: UInt32(clamping: plates.count), offset: 0), impression: UInt32(clamping: impression),
                columns: UInt32(clamping: columns), rows: UInt32(clamping: rows), exposed_rows: UInt32(clamping: exposedRows), head: head ?? Print_head(),
                setter: arena.list([setter].compactMap(\.self)), lamp: lamp, light: light, sheet: sheet.whole(in: arena), slack: slack, interval: interval, motion: motion)
            return withExtendedLifetime(arena) { withUnsafePointer(to: proof) { proof in unsafe imaging_print_plan(proof, request, storage, size, refusal) } }
        }
    }

    @concurrent public func screens(using renderer: Renderer, mark: (any MTLTexture)? = nil) async throws(RenderingError) -> Screens {
        try RenderingError.checkCancellation()
        let limit = Int(Plate_limit.plate_limit_count.rawValue)
        try RenderingError.require((1...limit).contains(plates.count), .capacity(plates.count, limit: limit))
        let screens = try Screens(self, on: renderer.device)
        let marked: [imaging_print_role: any MTLTexture] = mark.map { mark in [.mark: mark] } ?? [:]
        _ = try await renderer.run([.plan(plan(reading: marked, writing: screens.planes))])
        return screens
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PRESSES]

extension ImagePrint {
    public init(_ press: Print_proof, inks: [Print_ink] = [], on stock: Paper_stock? = nil) {
        let own = unsafe listed(press.plates.first, press.plates.count)
        let inked: [Print_plate] =
            own.isEmpty
            ? []
            : inks.enumerated().map { index, ink in
                var plate = own[index % own.count]
                (plate.ink, plate.neutral) = (ink, 0)
                return plate
            }
        var process = unsafe press.process
        process.stock = stock ?? process.stock
        let plates = (inks.isEmpty ? own : inked).enumerated().map { index, record in Plate(name: "\(index + 1)", record: record) }
        let head: Print_head? = unsafe press.head.marks.resolution.x > 0 ? press.head : nil
        self.init(process: process, plates: plates, sheet: unsafe Sheet(press.sheet), lamp: unsafe press.lamp, light: unsafe press.light, head: head)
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
    public func plan(
        of sheet: any MTLTexture, relief: (any MTLTexture)? = nil, moved keys: [Scan_key] = [], printing copier: Photocopier? = nil, copies: Int = 1,
        giving role: Imaging_scan_role = .imaging_scan_role_picture, into picture: any MTLTexture
    ) -> Pass.Plan {
        let reading: [Imaging_scan_role: Pass.Plan.Resource?] = [.imaging_scan_role_reflectance: .texture(sheet), .imaging_scan_role_relief: relief.map { .texture($0) }]
        return Pass.Plan(reading: reading, writing: [role: .texture(picture)], library: .imaging) { request, storage, size, refusal in
            let arena = RecordArena()
            let scanned = unsafe Scanned_picture(
                scan: self, copies: copier == nil ? 0 : UInt32(clamping: copies), keys: .init(first: arena.list(keys), count: UInt32(clamping: keys.count), offset: 0),
                copier: arena.list([copier].compactMap(\.self)), columns: UInt32(clamping: sheet.width), rows: UInt32(clamping: sheet.height))
            return withExtendedLifetime(arena) { withUnsafePointer(to: scanned) { scanned in unsafe imaging_scan_plan(scanned, request, storage, size, refusal) } }
        }
    }
}

extension Imaging_page_photograph {
    public func plan(of page: any MTLTexture, planes: [Imaging_scan_role: any MTLTexture] = [:], into picture: any MTLTexture) -> Pass.Plan {
        var photographed = self
        (photographed.columns, photographed.rows) = (UInt32(clamping: page.width), UInt32(clamping: page.height))
        let reading = planes.merging([.imaging_scan_role_reflectance: page]) { _, page in page }
        return Pass.Plan(unsafe imaging_page_photograph_plan, photographed, reading: reading.mapValues { .texture($0) }, writing: [.imaging_scan_role_picture: .texture(picture)], library: .imaging)
    }
}

internal import Concurrency
internal import Encoding
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

extension imaging_mark_outline: @retroactive FieldNumber {}

@DefaultedCodable @MemberwiseInit(.public) public struct ImagePrint: Ranged, RecordGroup, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Plate: FieldFollower, Sendable {
        public var name: String
        public var record: imaging_print_plate
        public var members: [FieldMember<imaging_print_plate>] = []
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Sheet: RecordGroup, Sendable {
        public var paper: imaging_paper_sheet = unsafe imaging_whole_sheet.flat.paper
        public var folds: [shading_sheet_crease] = []
        public var curls: [imaging_paper_curl] = []
        public var rips: [imaging_paper_rip] = []
        public var points: [imaging_rip_point] = []
        public var fasteners: [imaging_paper_fastener] = []
        public var waves: [imaging_paper_waves] = []
        public var marks: [imaging_paper_marks] = []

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

        @unsafe fileprivate func whole(in arena: RecordArena) -> imaging_whole_sheet {
            unsafe imaging_whole_sheet(
                paper: paper, folds: .init(first: arena.list(folds), count: UInt32(clamping: folds.count), offset: 0),
                curls: .init(first: arena.list(curls), count: UInt32(clamping: curls.count), offset: 0), rips: .init(first: arena.list(rips), count: UInt32(clamping: rips.count), offset: 0),
                points: .init(first: arena.list(points), count: UInt32(clamping: points.count), offset: 0),
                fasteners: .init(first: arena.list(fasteners), count: UInt32(clamping: fasteners.count), offset: 0),
                waves: .init(first: arena.list(waves), count: UInt32(clamping: waves.count), offset: 0), marks: .init(first: arena.list(marks), count: UInt32(clamping: marks.count), offset: 0))
        }
    }

    public struct Screens: Sendable {
        public var process: imaging_print_process
        private let plates: [imaging_print_plate]
        private let alternatives: [imaging_print_screen]
        private let films: any MTLTexture
        private let inks: any MTLTexture
        private let thresholds: any MTLTexture

        fileprivate init(_ print: ImagePrint, on device: any MTLDevice) throws(RenderingError) {
            func table(_ width: Int, _ height: Int, _ format: MTLPixelFormat = .rgba32Float) throws(RenderingError) -> any MTLTexture {
                try ImageGPU.texture(on: device, width: width, height: height, format: format, storage: .private, usage: [.shaderRead, .shaderWrite])
            }
            let (count, side) = (print.plates.count, Int(imaging_separation_table.side.rawValue))
            func ruled(_ screen: imaging_print_screen) -> imaging_print_screen {
                var held = screen
                held.ruling = imaging_screen_ruling(screen)
                return held
            }
            process = print.process
            plates = print.plates.map { plate in
                var record = plate.record
                record.screen = ruled(record.screen)
                return record
            }
            alternatives = print.alternatives.map(ruled)
            process.count = UInt32(clamping: count)
            process.alternatives = UInt32(clamping: alternatives.count)
            films = try table(side * side, side * ((count + 3) / 4))
            inks = try table(Int(imaging_ink_table.width.rawValue), count)
            thresholds = try table(Int(imaging_screen_tile.width.rawValue), Int(imaging_screen_tile.side.rawValue) * (count + alternatives.count), .r32Float)
        }

        fileprivate var planes: [imaging_print_role: any MTLTexture] { [.films: films, .inks: inks, .thresholds: thresholds] }

        func step(at corner: SIMD2<Float>?) -> ImageColorStep {
            var process = process
            process.count = UInt32(clamping: plates.count)
            process.alternatives = UInt32(clamping: alternatives.count)
            return ImageColorStep(
                .halftone, imaging_halftone(films: .init(), inks: .init(), thresholds: .init(), corner: corner ?? process.center, process: process), rows: RecordRows(plates) + RecordRows(alternatives),
                reading: [(\.films, films), (\.inks, inks), (\.thresholds, thresholds)])
        }
    }

    public var process: imaging_print_process
    public var plates: [Plate]
    public var alternatives: [imaging_print_screen] = []
    public var impression: Int = 0
    public var sheet: Sheet = Sheet()
    public var lamp: shading_viewing_lamp = shading_viewing_lamp()
    public var light: imaging_sheet_light = .window
    public var head: imaging_print_head? = nil
    public var setter: imaging_plate_setter? = nil
    public var exposedRows: Int = 0
    public var slack: Float = 0.5
    public var interval: Float = 0
    public var motion: shading_motion_field = .init()

    public mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&process)
        holder.hold(&alternatives)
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
        on stream: Pass.Plan.Stream? = nil, time: Double = 0,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let own: [imaging_print_role: any MTLTexture] = picture.map { picture in [.picture: picture] } ?? [:]
        let reading = held.merging(own) { stated, _ in stated }
        let drawn = [imaging_print_role.picture, .toner, .separations, .artwork, .form, .bends].lazy.compactMap { role in reading[role] ?? planes[role] }.first
        let sheets = imaging_print_role.bare_sheet.rawValue..<imaging_print_role.rows.rawValue
        let shown = planes.first { role, _ in sheets.contains(role.rawValue) && role != .inks }?.value ?? drawn
        let extent = SIMD2<Int>(shown?.width ?? 1, shown?.height ?? 1)
        let (columns, rows) = (drawn?.width ?? 1, drawn?.height ?? 1)
        let content = reading[.picture] ?? reading[.toner]
        let conditions = FieldConditions(extent: process.size.min() > 0 ? process.size : sheet.paper.size, time: time, content: content.map { .texture($0, holds: .color) })
        let authored = plates.contains { !$0.members.isEmpty } ? plates.map { AuthoredRecord($0.record, $0.members) } : []
        let lowered = try authored.first.map { first throws(RenderingError) in
            let records = authored.dropFirst().reduce(first) { held, next in held.followed(by: next, alignment: MemoryLayout<imaging_print_plate>.alignment) }
            return try records.lowered(under: conditions)
        }
        let named = try imaging_print_role.followed.numbering(lowered?.pictures ?? [], limit: UInt64.bitWidth - Int(imaging_print_role.followed.rawValue))
        let pictures = try named.mapValues { picture throws(RenderingError) in
            try RenderingError.require(picture.region == nil, .region)
            switch shown ?? planes.values.first {
            case let target?: return try picture.texture(on: target.device, made: made)
            case nil: throw .unmet(.requiredInput)
            }
        }
        let inputs = reading.merging(pictures) { _, picture in picture }.mapValues { Pass.Plan.Resource.texture($0) }
        return Pass.Plan(size: window ?? extent, reading: inputs, writing: planes.mapValues { .texture($0) }, stream: stream, library: .imaging) {
            [self] request, storage, size, refusal in
            let arena = RecordArena()
            let records = unsafe lowered.map { record in unsafe arena.copy(record.bytes).bindMemory(to: imaging_print_plate.self, capacity: plates.count) } ?? arena.list(plates.map(\.record))
            let proof = unsafe imaging_print_proof(
                process: process, plates: .init(first: records, count: UInt32(clamping: plates.count), offset: 0),
                screens: .init(first: arena.list(alternatives), count: UInt32(clamping: alternatives.count), offset: 0), impression: UInt32(clamping: impression),
                columns: UInt32(clamping: columns), rows: UInt32(clamping: rows), exposed_rows: UInt32(clamping: exposedRows), head: head ?? imaging_print_head(),
                setter: arena.list([setter].compactMap(\.self)), lamp: lamp, light: light, sheet: sheet.whole(in: arena), slack: slack, interval: interval, motion: motion,
                fields: lowered.flatMap { record in unsafe record.chain.isEmpty ? nil : UnsafeRawPointer(arena.copy(record.chain)) }, time: Float(time))
            return withExtendedLifetime(arena) { withUnsafePointer(to: proof) { proof in unsafe imaging_print_plan(proof, request, storage, size, refusal) } }
        }
    }

    @concurrent public func screens(using renderer: Renderer, mark: (any MTLTexture)? = nil) async throws(RenderingError) -> Screens {
        try RenderingError.checkCancellation()
        let limit = Int(imaging_plate_limit.count.rawValue)
        try RenderingError.require((1...limit).contains(plates.count), .capacity(plates.count, limit: limit))
        let count = plates.count + alternatives.count
        let most = Int(imaging_screen_tile.limit.rawValue)
        try RenderingError.require(count <= most, .capacity(count, limit: most))
        let screens = try Screens(self, on: renderer.device)
        let marked: [imaging_print_role: any MTLTexture] = mark.map { mark in [.mark: mark] } ?? [:]
        _ = try await renderer.run([.plan(plan(reading: marked, writing: screens.planes))])
        return screens
    }
}

// --- [PRESSES]

extension ImagePrint {
    public init(_ press: imaging_print_proof, inks: [imaging_ink] = [], on stock: imaging_paper_stock? = nil) {
        let own = unsafe listed(press.plates.first, press.plates.count)
        let inked: [imaging_print_plate] =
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
        let head: imaging_print_head? = unsafe press.head.marks.resolution.x > 0 ? press.head : nil
        self.init(process: process, plates: plates, alternatives: unsafe listed(press.screens.first, press.screens.count), sheet: unsafe Sheet(press.sheet), lamp: unsafe press.lamp, light: unsafe press.light, head: head)
    }
}

extension ImagePrint.Sheet {
    public init(_ sheet: imaging_whole_sheet) {
        self = unsafe Self(
            paper: sheet.paper, folds: listed(sheet.folds.first, sheet.folds.count), curls: listed(sheet.curls.first, sheet.curls.count), rips: listed(sheet.rips.first, sheet.rips.count),
            points: listed(sheet.points.first, sheet.points.count), fasteners: listed(sheet.fasteners.first, sheet.fasteners.count), waves: listed(sheet.waves.first, sheet.waves.count),
            marks: listed(sheet.marks.first, sheet.marks.count))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@unsafe private func listed<Row>(_ first: UnsafePointer<Row>?, _ count: UInt32) -> [Row] { unsafe Array(UnsafeBufferPointer(start: first, count: first == nil ? 0 : Int(count))) }

// --- [CAPTURES]

extension imaging_scan {
    public func plan(
        of sheet: any MTLTexture, relief: (any MTLTexture)? = nil, moved keys: [imaging_scan_key] = [], printing copier: imaging_photocopier? = nil, copies: Int = 1,
        giving role: imaging_scan_role = .picture, into picture: any MTLTexture
    ) -> Pass.Plan {
        let reading: [imaging_scan_role: Pass.Plan.Resource?] = [.reflectance: .texture(sheet), .relief: relief.map { .texture($0) }]
        return Pass.Plan(reading: reading, writing: [role: .texture(picture)], library: .imaging) { request, storage, size, refusal in
            let arena = RecordArena()
            let scanned = unsafe imaging_scanned_picture(
                scan: self, copies: copier == nil ? 0 : UInt32(clamping: copies), keys: .init(first: arena.list(keys), count: UInt32(clamping: keys.count), offset: 0),
                copier: arena.list([copier].compactMap(\.self)), columns: UInt32(clamping: sheet.width), rows: UInt32(clamping: sheet.height))
            return withExtendedLifetime(arena) { withUnsafePointer(to: scanned) { scanned in unsafe imaging_scan_plan(scanned, request, storage, size, refusal) } }
        }
    }
}

extension imaging_page_photograph {
    public func plan(of page: any MTLTexture, planes: [imaging_scan_role: any MTLTexture] = [:], into picture: any MTLTexture) -> Pass.Plan {
        var photographed = self
        (photographed.columns, photographed.rows) = (UInt32(clamping: page.width), UInt32(clamping: page.height))
        let reading = planes.merging([.reflectance: page]) { _, page in page }
        return Pass.Plan(unsafe imaging_page_photograph_plan, photographed, reading: reading.mapValues { .texture($0) }, writing: [.picture: .texture(picture)], library: .imaging)
    }
}

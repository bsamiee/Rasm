internal import Algorithms
internal import Concurrency
internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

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
                paper: paper, folds: .init(first: arena.buffer(folds), count: UInt32(folds.count), offset: 0), curls: .init(first: arena.buffer(curls), count: UInt32(curls.count), offset: 0),
                rips: .init(first: arena.buffer(rips), count: UInt32(rips.count), offset: 0), points: .init(first: arena.buffer(points), count: UInt32(points.count), offset: 0),
                fasteners: .init(first: arena.buffer(fasteners), count: UInt32(fasteners.count), offset: 0), waves: .init(first: arena.buffer(waves), count: UInt32(waves.count), offset: 0),
                marks: .init(first: arena.buffer(marks), count: UInt32(marks.count), offset: 0))
        }
    }

    public struct Screens: Sendable {
        public var process: imaging_print_process { didSet { (process.count, process.alternatives) = (oldValue.count, oldValue.alternatives) } }
        private let rows: RecordRows
        private let films: any MTLTexture
        private let inks: any MTLTexture
        private let thresholds: any MTLTexture

        fileprivate init(_ print: ImagePrint, on device: any MTLDevice) throws(RenderingError) {
            let (count, side) = (print.plates.count, Int(imaging_separation_table.side.rawValue))
            func ruled(_ screen: imaging_print_screen) -> imaging_print_screen {
                var held = screen
                held.ruling = imaging_screen_ruling(screen)
                return held
            }
            var process = print.process
            let plates = print.plates.map { plate in
                var record = plate.record
                record.screen = ruled(record.screen)
                return record
            }
            let alternatives = print.alternatives.map(ruled)
            rows = RecordRows(plates) + RecordRows(alternatives)
            process.count = UInt32(count)
            process.alternatives = UInt32(alternatives.count)
            self.process = process
            let lanes = SIMD4<Float>.scalarCount
            films = try device.texture(width: side * side, height: side * ((count + lanes - 1) / lanes), format: .rgba32Float)
            inks = try device.texture(width: Int(imaging_ink_table.width.rawValue), height: count, format: .rgba32Float)
            thresholds = try device.texture(width: Int(imaging_screen_tile.width.rawValue), height: Int(imaging_screen_tile.side.rawValue) * (count + alternatives.count), format: .r32Float)
        }

        fileprivate var planes: [imaging_print_role: any MTLTexture] { [.films: films, .inks: inks, .thresholds: thresholds] }

        func step(at corner: SIMD2<Float>?) -> ImageColorStep {
            ImageColorStep(
                .halftone, imaging_halftone(films: .init(), inks: .init(), thresholds: .init(), corner: corner ?? process.center, process: process), rows: rows,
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
    public var sourceSize: SIMD2<UInt32> = .zero
    public var time: Double = 0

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

    public func plan(
        of picture: (any MTLTexture)? = nil, reading held: [imaging_print_role: any MTLTexture] = [:], writing planes: [imaging_print_role: any MTLTexture] = [:],
        making madePlanes: Set<imaging_print_role> = [], window: SIMD2<Int>? = nil, on stream: Pass.Plan.Stream? = nil, time: Double? = nil,
        made: (any PictureSource) throws(RenderingError) -> any MTLTexture = { _ throws(RenderingError) in throw .unmet(.requiredInput) }
    ) throws(RenderingError) -> Pass.Plan {
        let counts: [Int] = [
            plates.count, alternatives.count, impression, exposedRows, sheet.folds.count, sheet.curls.count, sheet.rips.count, sheet.points.count, sheet.fasteners.count, sheet.waves.count,
            sheet.marks.count
        ]
        try RenderingError.require(counts.allSatisfy { count in UInt32(exactly: count) != nil }, .parameters)
        try RenderingError.require(none: refusals)
        let time = time ?? self.time
        var reading = held
        reading[.picture] = held[.picture] ?? picture
        let drawn = [imaging_print_role.picture, .toner, .separations, .artwork, .form, .bends, .strokes].firstNonNil { role in reading[role] ?? planes[role] }
        let view: [imaging_print_role] = [.sheet, .reflectance, .surface, .specular, .transmission, .passed, .emission, .bare_sheet, .place, .stain, .edges, .impressions, .relief]
        let shown = view.firstNonNil { role in planes[role] } ?? drawn
        let size = drawn.map { SIMD2(UInt32($0.width), UInt32($0.height)) } ?? pointwiseMax(sourceSize, .one)
        let extent = window ?? shown?.extent ?? SIMD2(Int(size.x), Int(size.y))
        let authored = plates.contains { !$0.members.isEmpty } ? plates.map { AuthoredRecord($0.record, $0.members) } : []
        let lowered = try authored.first.map { first throws(RenderingError) in
            let content = reading[.picture] ?? reading[.toner]
            let conditions = FieldConditions(extent: process.size.min() > 0 ? process.size : sheet.paper.size, time: time, content: content.map { .texture($0, holds: .color) })
            return try first.followed(by: authored.dropFirst(), alignment: MemoryLayout<imaging_print_plate>.alignment).lowered(under: conditions)
        }
        let named = try imaging_print_role.followed.numbering(lowered?.pictures ?? [])
        lazy var target = shown ?? [planes, reading].firstNonNil { inputs in inputs.min { earlier, later in earlier.key.rawValue < later.key.rawValue }?.value }
        let pictures = try named.mapValues { picture throws(RenderingError) in
            try RenderingError.require(picture.region == nil, .region)
            return try picture.texture(on: RenderingError.require(target, or: .unmet(.requiredInput)).device, made: made)
        }
        reading.merge(pictures) { _, picture in picture }
        return unsafe Pass.Plan(imaging_print_plan, size: extent, sampling: reading, writing: planes, making: madePlanes, stream: stream) { [self] arena in
            let records =
                unsafe lowered.map { record in unsafe UnsafePointer(arena.copy(record.bytes).bindMemory(to: imaging_print_plate.self, capacity: plates.count)) }
                ?? arena.buffer(plates.lazy.map(\.record))
            return unsafe imaging_print_proof(
                process: process, plates: .init(first: records, count: UInt32(plates.count), offset: 0),
                screens: .init(first: arena.buffer(alternatives), count: UInt32(alternatives.count), offset: 0), impression: UInt32(impression), columns: size.x, rows: size.y,
                exposed_rows: UInt32(exposedRows), head: head ?? imaging_print_head(), setter: arena.stored(setter), lamp: lamp, light: light, sheet: sheet.whole(in: arena), slack: slack,
                interval: interval, motion: motion, fields: lowered.flatMap { record in unsafe arena.chain(record.chain) }, time: Float(time))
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
        let marks: [imaging_print_role: any MTLTexture] = mark.map { mark in [.mark: mark] } ?? [:]
        _ = try await renderer.run([.plan(plan(reading: marks, writing: screens.planes))])
        return screens
    }
}

extension ImagePrint {
    @unsafe public init(_ press: imaging_print_proof, inks: [imaging_ink] = [], on stock: imaging_paper_stock? = nil) {
        func numbered(_ records: some Sequence<imaging_print_plate>) -> [Plate] { records.enumerated().map { index, record in Plate(name: "\(index + 1)", record: record) } }
        let originals = unsafe UnsafeBufferPointer(start: press.plates.first, count: press.plates.first == nil ? 0 : Int(press.plates.count))
        let plates =
            unsafe inks.isEmpty
            ? numbered(originals)
            : numbered(
                zip(inks, originals.cycled()).lazy.map { ink, original in
                    var record = original
                    (record.ink, record.neutral) = (ink, 0)
                    return record
                })
        var process = unsafe press.process
        process.stock = stock ?? process.stock
        let head: imaging_print_head? = unsafe press.head.marks.resolution.x > 0 ? press.head : nil
        self = unsafe Self(
            process: process, plates: plates, alternatives: listed(press.screens.first, press.screens.count), impression: Int(press.impression), sheet: Sheet(press.sheet), lamp: press.lamp,
            light: press.light, head: head, setter: press.setter?.pointee, exposedRows: Int(press.exposed_rows), slack: press.slack, interval: press.interval, motion: press.motion,
            sourceSize: SIMD2(press.columns, press.rows), time: Double(press.time))
    }
}

extension ImagePrint.Sheet {
    @unsafe public init(_ sheet: imaging_whole_sheet) {
        self = unsafe Self(
            paper: sheet.paper, folds: listed(sheet.folds.first, sheet.folds.count), curls: listed(sheet.curls.first, sheet.curls.count), rips: listed(sheet.rips.first, sheet.rips.count),
            points: listed(sheet.points.first, sheet.points.count), fasteners: listed(sheet.fasteners.first, sheet.fasteners.count), waves: listed(sheet.waves.first, sheet.waves.count),
            marks: listed(sheet.marks.first, sheet.marks.count))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_mark_outline: FieldNumber {}
extension imaging_print_role: @retroactive CodingKeyRepresentable {}

extension imaging_scan {
    public func plan(
        of sheet: any MTLTexture, relief: (any MTLTexture)? = nil, moved keys: [imaging_scan_key] = [], printing copier: imaging_photocopier? = nil, copies: Int = 1,
        giving role: imaging_scan_role = .picture, into picture: any MTLTexture, making made: Set<imaging_scan_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        let count = try RenderingError.require(UInt32(exactly: copies), or: .unmet(.parameters))
        try RenderingError.require(keys.count <= Int(UInt32.max), .capacity(keys.count, limit: Int(UInt32.max)))
        return unsafe Pass.Plan(imaging_scan_plan, sampling: [imaging_scan_role.reflectance: sheet, .relief: relief], writing: [role: picture], making: made) { arena in
            unsafe imaging_scanned_picture(
                scan: self, copies: copier == nil ? 0 : count, keys: .init(first: arena.buffer(keys), count: UInt32(keys.count), offset: 0), copier: arena.stored(copier), columns: UInt32(sheet.width),
                rows: UInt32(sheet.height))
        }
    }
}

extension imaging_page_photograph {
    public func plan(of page: any MTLTexture, planes: [imaging_scan_role: any MTLTexture] = [:], into picture: any MTLTexture) -> Pass.Plan {
        var photographed = self
        (photographed.columns, photographed.rows) = (UInt32(page.width), UInt32(page.height))
        var reading = planes
        reading[.reflectance] = page
        return Pass.Plan(unsafe imaging_page_photograph_plan, photographed, sampling: reading, writing: [.picture: picture])
    }
}

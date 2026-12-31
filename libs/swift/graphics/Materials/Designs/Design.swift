internal import Concurrency
internal import Encoding
internal import Files
public import Foundation
internal import Imaging
internal import MaterialsLayout
public import Rendering
public import ShadingLayout
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

@safe public final class MaterialDesign: Sendable {
    public struct Variant: Hashable, Sendable {
        public let name: String
        public let approvedAt: Date?
    }

    public struct Revision: Hashable, Sendable {
        fileprivate let files: [URL: FileObservation]
        let pictures: [MaterialPicture?]

        fileprivate init(_ images: [Image], observing files: [URL: FileObservation]) {
            self.files = files
            pictures = images.map { image in image.picture.map { picture in MaterialPicture(picture, layer: image.layer, observing: image.url.flatMap { url in files[url] }) } }
        }

        func requireCurrent() throws(RenderingError) { try RenderingError.require(files.allSatisfy { url, file in file.isCurrent(at: url) }, .cancelled) }
    }

    private struct Shown: Sendable { weak var design: MaterialDesign? }

    private struct Compilation: Sendable {
        private var started: UInt64 = 0
        private var committed: UInt64 = 0
        private var reload: UInt64 = 0
        private(set) var revision: Revision?
        private weak var program: MaterialProgram?

        mutating func begin(reloading identity: UInt64?) -> (order: UInt64, reload: UInt64) {
            started += 1
            switch identity {
            case let identity?: (reload, revision, program) = (identity, nil, nil)
            case nil: ()
            }
            return (started, reload)
        }

        mutating func commit(_ versions: [URL: Stat?], from start: (order: UInt64, reload: UInt64), of images: [Image], numbering fresh: () -> UInt64) -> Revision? {
            switch revision {
            case let revision where start.reload != reload || revision != nil && start.order < committed: return revision
            case let held:
                let files = versions.map { url, version -> (URL, FileObservation) in
                    switch held?.files[url] {
                    case let known? where known.version == version: (url, known)
                    case let known: (url, FileObservation(version: version, identity: known == nil ? reload : fresh()))
                    }
                }
                let next = Revision(images, observing: Dictionary(uniqueKeysWithValues: files))
                (committed, program, revision) = (start.order, next == held ? program : nil, next)
                return next
            }
        }

        func live(for revision: Revision) throws(RenderingError) -> MaterialProgram? {
            try RenderingError.require(self.revision == revision, .cancelled)
            return program
        }

        mutating func publish(_ made: MaterialProgram, for revision: Revision) throws(RenderingError) -> MaterialProgram {
            let live = try self.live(for: revision) ?? made
            program = revision.pictures.allSatisfy { picture in picture?.isReusable ?? true } ? live : nil
            return live
        }
    }

    @safe final class Document: Sendable {
        let handle: material_design
        let library: MaterialLibrary
        let images: [Image]

        @unsafe init(_ handle: material_design, in library: MaterialLibrary, images: [Image]) { unsafe (self.handle, self.library, self.images) = (handle, library, images) }

        deinit {
            unsafe library.runtime.design_destroy(handle)
            extendLifetime(library)
        }
    }

    private let document: Document
    private let decoded = Mutex<JSONValue?>(nil)
    private let nodes = Mutex<(steps: [Step], fields: [Step], named: [String: Step])?>(nil)
    var handle: material_design { unsafe document.handle }
    public var library: MaterialLibrary { document.library }
    let directory: URL?
    let held: [String: FieldPicture]
    private let shown = Mutex<[String: Shown]>([:])
    private let compilation = Mutex(Compilation())
    private let compiling = SharedTasks<Revision, MaterialProgram, RenderingError>()
    public var images: [Image] { document.images }
    public let variants: [Variant]

    public convenience init(_ text: String, in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) {
        try self.init(text, in: library, relativeTo: directory, holding: [:])
    }

    public convenience init(contentsOf url: URL, in library: MaterialLibrary) throws(RenderingError) {
        let text = try [url].withSecurityScope { () throws(RenderingError) in
            try RenderingError.bridging(as: { error in .libraryNotFound(url, error) }, { try String(contentsOf: url, encoding: .utf8) })
        }
        try self.init(text, in: library, relativeTo: url.deletingLastPathComponent())
    }

    public convenience init(stage: String, preset: String? = nil, in library: MaterialLibrary) throws(RenderingError) {
        let blank = try Self.blank(in: library)
        try unsafe self.init(blank.edited([.write("formed[]", ["stage": stage, "base": preset].compactMapValues(\.self))]), in: library, relativeTo: nil, holding: [:])
    }

    public convenience init(_ material: Material, in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) {
        let statement = MaterialStatement(on: try Self.blank(in: library, relativeTo: directory))
        try statement.add(statement.edits(of: material))
        let (edits, pictures) = try statement.settled()
        try unsafe self.init(statement.design.edited(edits), in: library, relativeTo: directory, holding: pictures)
    }

    private convenience init(_ text: String, in library: MaterialLibrary, relativeTo directory: URL?, holding held: [String: FieldPicture]) throws(RenderingError) {
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_read(library.handle, text, text.utf8.count, design, error) }
        unsafe self.init(made, in: library, relativeTo: directory, holding: held)
    }

    @unsafe private init(_ handle: material_design, in library: MaterialLibrary, relativeTo directory: URL?, holding held: [String: FieldPicture]) {
        let graph = unsafe library.runtime.design_graph_read(handle).pointee
        variants = unsafe UnsafeBufferPointer(start: graph.variants, count: graph.variant_count).map { variant in
            unsafe Variant(name: String(cString: variant.name), approvedAt: variant.approved > 0 ? Date(timeIntervalSince1970: variant.approved) : nil)
        }
        document = unsafe Document(handle, in: library, images: graph.images(holding: held, relativeTo: directory))
        (self.directory, self.held) = (directory, held)
    }

    // --- [DOCUMENTS]

    public var text: String { withExtendedLifetime(self) { unsafe String(cString: library.runtime.design_text_read(handle)) } }

    var content: JSONValue {
        get throws(RenderingError) {
            try decoded.cached { () throws(RenderingError) in
                try RenderingError.bridging(as: { error in .refused(.init(.malformed, stating: "\(error)")) }, { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) })
            }
        }
    }

    public func restated(as text: String) throws(RenderingError) -> MaterialDesign { try MaterialDesign(text, in: library, relativeTo: directory, holding: held) }

    private static func blank(in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) -> MaterialDesign {
        try MaterialDesign(#"{ "formed": [] }"#, in: library, relativeTo: directory)
    }

    // --- [STEPS]

    private var navigation: (steps: [Step], fields: [Step], named: [String: Step]) {
        nodes.cached {
            let graph = MaterialGraph.design(document)
            let (steps, fields) = (graph.steps(areFields: false), graph.steps(areFields: true))
            let names = (steps + fields).flatMap { step in [step.place, step.name].compactMap(\.self).map { name in (name, step) } }
            return (steps, fields, Dictionary(names) { first, _ in first })
        }
    }

    public var seed: UInt32 { MaterialGraph.design(document).seed }
    public var steps: [Step] { navigation.steps }
    public var fields: [Step] { navigation.fields }
    public var weathered: Range<Int> { MaterialGraph.design(document).weathered }

    public func control(at place: String) -> Control? {
        step(at: place).flatMap { step, path in
            let target = path.isEmpty ? step.place : "\(step.place).\(path)"
            return step.controls.lazy.compactMap { control in control.at(target) }.first
        }
    }

    public func titles(at place: String) -> [String] {
        step(at: place).map { step, path in
            let members = library.storage.members(along: path, of: step.stage.name) ?? []
            return [step.stage.title] + members.map { member in ([member.parameter.title] + member.indices.map { index in "\(index + 1)" }).joined(separator: " ") }
        } ?? []
    }

    func addresses(of place: String) -> [String] {
        step(at: place).map { step, path in [step.place, step.name].compactMap(\.self).map { prefix in path.isEmpty ? prefix : "\(prefix).\(path)" } } ?? [place]
    }

    func members(at place: String) -> [(parameter: MaterialLibrary.Parameter, indices: [Int])] {
        step(at: place).flatMap { step, path in library.storage.members(along: path, of: step.stage.name) } ?? []
    }

    static func scope(of place: String) -> (variant: String, path: String)? {
        let parts = place.split(separator: ".", maxSplits: 2)
        return parts.count == 3 && parts[0] == "variants" ? (String(parts[1]), String(parts[2])) : nil
    }

    private func step(at address: String) -> (step: Step, path: Substring)? {
        let place = Self.scope(of: address)?.path ?? address
        let named = navigation.named
        return sequence(first: place[...]) { path in path.lastIndex(of: ".").map { end in path[..<end] } }.lazy.compactMap { prefix in
            named[String(prefix)].map { step in (step, place[prefix.endIndex...].dropFirst()) }
        }.first
    }

    // --- [EDITS]

    public func applying(_ edits: Edit...) throws(RenderingError) -> MaterialDesign { try applying(edits) }

    public func applying(_ edits: [Edit]) throws(RenderingError) -> MaterialDesign {
        let statement = MaterialStatement(on: self)
        try edits.forEach { edit throws(RenderingError) in try statement.add(edit.stated(by: statement)) }
        return try statement.made()
    }

    public func showing(variant name: String) throws(RenderingError) -> MaterialDesign {
        switch shown.withLock({ held in held[name]?.design }) {
        case let known?: return known
        case nil:
            let made = try applying(.take(variant: name))
            return shown.withLock { held in
                let design = held[name]?.design ?? made
                held[name] = Shown(design: design)
                return design
            }
        }
    }

    public func lifting(_ place: String) throws(RenderingError) -> MaterialDesign {
        defer { extendLifetime(self) }
        let made = try unsafe library.runtime.made { design, error in unsafe library.runtime.design_lift(handle, place, design, error) }
        return unsafe MaterialDesign(made, in: library, relativeTo: directory, holding: held)
    }

    public func weavingFile(at place: String) throws(RenderingError) -> String {
        defer { extendLifetime(self) }
        return unsafe String(cString: try library.runtime.made { text, error in unsafe library.runtime.design_weave_read(handle, place, text, error) })
    }

    public func changes(from other: MaterialDesign) throws(RenderingError) -> [String] {
        try library.require(other.library)
        defer { extendLifetime((self, other)) }
        var count = 0
        try unsafe library.runtime.settled { error in unsafe library.runtime.design_changes_read(handle, other.handle, nil, 0, &count, error) }
        func changes() throws(RenderingError) -> [String] {
            var (named, places) = unsafe (0, [UnsafePointer<CChar>?](repeating: nil, count: count))
            try unsafe library.runtime.settled { error in unsafe library.runtime.design_changes_read(handle, other.handle, &places, count, &named, error) }
            try RenderingError.require(named == count, .malformed, stating: "The comparison names \(named) of \(count) changes")
            return try unsafe places.enumerated().map { row, place throws(RenderingError) in
                unsafe String(cString: try RenderingError.require(place, or: .refused(.init(.malformed, row: row, stating: "Change \(row + 1) has no place"))))
            }
        }
        return try count == 0 ? [] : changes()
    }

    func made(by edits: [Edit], holding pictures: [String: FieldPicture]) throws(RenderingError) -> MaterialDesign {
        try unsafe MaterialDesign(edited(edits), in: library, relativeTo: directory, holding: pictures)
    }

    @unsafe private func edited(_ edits: [Edit]) throws(RenderingError) -> material_design {
        try unsafe RecordArena.with { arena throws(RenderingError) in
            defer { extendLifetime((self, edits)) }
            let records = try unsafe edits.map { edit throws(RenderingError) in try unsafe edit.record(in: arena) }
            return try unsafe library.runtime.made { design, error in unsafe library.runtime.design_edit(handle, arena.copy(records), records.count, design, error) }
        }
    }

    // --- [COMPILATION]

    public var compilationRevision: Revision { observed() }

    public var program: MaterialProgram {
        get async throws(RenderingError) {
            try RenderingError.checkCancellation()
            let revision = compilationRevision
            @Sendable func live() throws(RenderingError) -> MaterialProgram? { try compilation.withLock { held throws(RenderingError) in try held.live(for: revision) } }
            let program =
                switch try live() {
                case let match?: match
                case nil:
                    try await compiling.value(for: revision) { () async throws(RenderingError) in
                        switch try live() {
                        case let match?: match
                        case nil: try await MaterialProgram(self, showing: revision)
                        }
                    }
                }
            try revision.requireCurrent()
            try RenderingError.checkCancellation()
            return try compilation.withLock { held throws(RenderingError) in try held.publish(program, for: revision) }
        }
    }

    @discardableResult public func reloadImages() -> Revision { observed(reloading: library.freshIdentity) }

    private func observed(reloading identity: UInt64? = nil) -> Revision {
        let start = compilation.withLock { held in held.begin(reloading: identity) }
        let versions = Dictionary(uniqueKeysWithValues: Set(images.compactMap(\.url)).map { url in (url, ImageSource.file(url).fileVersion) })
        return compilation.withLock { held in held.commit(versions, from: start, of: images) { library.freshIdentity } } ?? observed()
    }

    // --- [SAVING]

    @concurrent public func write(to url: URL, gatheringPictures gathers: Bool = false) async throws(RenderingError) {
        let staysLinked = !gathers && held.isEmpty && url.deletingLastPathComponent() == directory
        let moving = staysLinked ? [] : variants
        let base: Set<Image> = moving.isEmpty ? [] : Set(images)
        let added = try moving.map { variant throws(RenderingError) in try showing(variant: variant.name).images.compactMap { image in base.contains(image) ? nil : (Optional(variant.name), image) } }
        let stated = images.map { image in (String?.none, image) } + added.flatMap(\.self)
        let pictures = Dictionary(stated.compactMap { _, image in image.picture.map { picture in (image.path, picture) } }) { first, _ in first }
        try await pictures.saved(beside: url, copies: gathers, by: library.ciContext) { [self] paths throws(RenderingError) in
            let moved = stated.compactMap { variant, image in
                paths[image.path].flatMap { path in path == image.path ? nil : path }.map { path in
                    let edit = Edit.keys(image.place) { _, _ in ["path": .string(path)] }
                    return variant.map(edit.within) ?? edit
                }
            }
            return ((), try moved.isEmpty ? text : applying(moved).text)
        }
    }
}

extension Mutex {
    fileprivate borrowing func cached<Entry: Sendable, Failure: Error>(_ make: () throws(Failure) -> Entry) throws(Failure) -> Entry where Value == Entry? {
        try withLock { held throws(Failure) in
            switch held {
            case let value?: return value
            case nil:
                let value = try make()
                held = value
                return value
            }
        }
    }
}

extension MaterialDesign: Equatable {
    public static func == (one: MaterialDesign, other: MaterialDesign) -> Bool {
        one === other || one.library === other.library && one.directory == other.directory && one.held == other.held && one.text.utf8.elementsEqual(other.text.utf8)
    }
}

extension MaterialDesign {
    public struct Edit: Sendable {
        private enum Content: Sendable {
            case nothing
            case text(String)
            case value(any Encodable & Sendable)
            case numbers([Double])
            case design(MaterialDesign)
            case stated(@Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [Edit])
        }

        private let place: String
        private let kind: material_edit_kind
        private let content: Content

        public static func seed(_ value: UInt32) -> Self { write("seed", value) }
        public static func set(_ place: String, _ numbers: Double...) -> Self { set(place, numbers) }

        public static func set(_ place: String, _ numbers: [Double]) -> Self {
            switch MaterialDesign.scope(of: place) {
            case .some where !numbers.isEmpty:
                keys(place) { _, _ in
                    let value: JSONValue = numbers.count == 1 ? .stated(numbers[0]) : .array(numbers.map(JSONValue.stated))
                    return ["value": value, "follows": .bool(false)]
                }
            case nil, .some: Self(place: place, kind: .lanes, content: .numbers(numbers))
            }
        }

        public static func write(_ place: String, _ value: some Encodable & Sendable) -> Self { Self(place: place, kind: .text, content: .value(value)) }
        public static func json(_ place: String, _ text: String) -> Self { Self(place: place, kind: .text, content: .text(text)) }

        public static func follow(_ place: String, _ field: String, lane: field_lane = .x, reach: field_reach = .texel, response: FieldResponse = FieldResponse()) -> Self {
            keys(place) { statement, place throws(RenderingError) in
                let source: [String: JSONValue] = ["field": .string(field), "lane": lane.stated, "reach": reach.stated, "follows": .bool(true)]
                return try response.stated(lanes: statement.lanes(at: place), includingDefaults: true).merging(source) { _, source in source }
            }
        }

        public static func respond(_ place: String, _ response: FieldResponse) -> Self {
            settling(place) { statement, place throws(RenderingError) in try response.stated(lanes: statement.lanes(at: place), includingDefaults: true) }
        }

        public static func resume(_ place: String) -> Self {
            keys(place) { statement, place throws(RenderingError) in
                try RenderingError.require(statement.holdsFollower(at: place), .absent, at: place, stating: "\(place) holds no field to follow again")
                return ["follows": .bool(true)]
            }
        }

        public static func source(_ place: String, lane: field_lane) -> Self { settling(place) { _, _ in ["lane": lane.stated] } }
        public static func source(_ place: String, reach: field_reach) -> Self { settling(place) { _, _ in ["reach": reach.stated] } }
        public static func guide(_ place: String, field: String?) -> Self { keys(place) { _, _ in ["field": field.map(JSONValue.string) ?? .null] } }
        public static func guide(_ place: String, extent: SIMD2<Float>) -> Self { keys(place) { _, _ in ["extent": .array([.stated(extent.x), .stated(extent.y)])] } }
        public static func picture(_ place: String, linking url: URL) -> Self { keys(place) { statement, _ throws(RenderingError) in ["path": .string(try statement.link(.file(url)))] } }

        fileprivate static func keys(_ place: String, _ keys: @escaping @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [String: JSONValue]) -> Self {
            stated(place) { statement, place throws(RenderingError) in [try statement.merged(keys(statement, place), at: place)] }
        }

        private static func settling(_ place: String, _ keys: @escaping @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [String: JSONValue]) -> Self {
            Self.keys(place) { statement, place throws(RenderingError) in
                let stopped: [String: JSONValue] = try statement.holdsFollower(at: place) ? ["follows": .bool(false)] : [:]
                return try keys(statement, place).merging(stopped) { key, _ in key }
            }
        }

        public static func change<Record: BitwiseCopyable>(_ place: String, storage: RecordStorage<Record>? = nil, _ members: MaterialMember<Record>...) -> Self {
            let layout = storage?.layout ?? RecordLayout(of: Record.self)
            return stated(place) { statement, place throws(RenderingError) in try members.map { member throws(RenderingError) in try member.edits(statement, place, layout) }.flatMap(\.self) }
        }

        public static func field(_ name: String, _ field: Field, of surface: String? = nil) -> Self {
            stated("fields.\(name)") { statement, place throws(RenderingError) in
                let value = try field.statement(by: statement.parts)
                let source =
                    switch surface {
                    case nil: try statement.resolved(value, at: place)
                    case let surface?: value.stating(["surface": .string(surface)])
                    }
                return [.write(place, source)]
            }
        }

        public static func field(_ name: String, _ field: SurfaceField, of surface: String? = nil) -> Self { self.field(name, field.field, of: surface) }

        public static func lay(_ material: Material, at place: String = "formed") -> Self {
            laying(at: place) { root throws(RenderingError) in try MaterialDesign(material, in: root.library, relativeTo: root.directory) }
        }

        public static func lay(_ design: MaterialDesign, at place: String) -> Self { laying(at: place) { _ in design } }

        static func stated(_ place: String, _ edits: @escaping @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [Self]) -> Self {
            Self(place: place, kind: .text, content: .stated(edits))
        }

        private static func laying(at place: String, _ design: @escaping @Sendable (MaterialDesign) throws(RenderingError) -> MaterialDesign) -> Self {
            stated(place) { statement, place throws(RenderingError) in [Self(place: place, kind: .design, content: .design(try design(statement.design).rebased(by: statement)))] }
        }

        public static func move(_ source: String, to place: String) -> Self { Self(place: place, kind: .move, content: .text(source)) }
        public static func copy(_ source: String, to place: String) -> Self { Self(place: place, kind: .copy, content: .text(source)) }
        public static func update(_ place: String = "") -> Self { Self(place: place, kind: .update, content: .nothing) }
        public static func keep(_ place: String = "") -> Self { Self(place: place, kind: .keep, content: .nothing) }
        public static func restore(_ place: String) -> Self { Self(place: place, kind: .restore, content: .nothing) }

        public static func take(variant name: String, at place: String = "") -> Self { Self(place: place, kind: .variant, content: .text(name)) }
        public static func approve(variant name: String, at date: Date?) -> Self { write("variants.\(name)", ["approved": date?.timeIntervalSince1970 ?? 0]) }

        public func within(variant name: String) -> Self { Self(place: ["variants", name, place].filter { part in !part.isEmpty }.joined(separator: "."), kind: kind, content: content) }

        fileprivate func stated(by statement: MaterialStatement) throws(RenderingError) -> [Self] {
            switch content {
            case .nothing, .text, .value, .numbers, .design: [self]
            case .stated(let edits): try edits(statement, place)
            }
        }

        @unsafe fileprivate func record(in arena: RecordArena) throws(RenderingError) -> material_edit {
            let (value, count): (UnsafeRawPointer?, Int)
            switch content {
            case .nothing, .stated: unsafe (value, count) = (nil, 0)
            case .text(let text): unsafe (value, count) = (UnsafeRawPointer(arena.text(text)), text.utf8.count)
            case .value(let stated):
                let text = try RenderingError.bridging(as: { _ in .refused(.init(.unfit, at: place, stating: "\(place) was given a value no design can state")) }, { try JSONEncoder().encode(stated) })
                unsafe (value, count) = (UnsafeRawPointer(arena.copy(text)), text.count)
            case .numbers(let numbers): unsafe (value, count) = (UnsafeRawPointer(arena.copy(numbers)), numbers.count)
            case .design(let design): unsafe (value, count) = (unsafeBitCast(design.handle, to: UnsafeRawPointer.self), 1)
            }
            return unsafe material_edit(place: arena.text(place), value: value, count: count, kind: kind, reserved: 0)
        }
    }

    private func rebased(by root: MaterialStatement) throws(RenderingError) -> MaterialDesign {
        try root.design.library.require(library)
        let statement = MaterialStatement(on: self)
        try images.forEach { image throws(RenderingError) in
            let path = try image.picture.map { picture throws(RenderingError) in try root.link(picture) }
            try statement.add(path == nil || path == image.path ? [] : [statement.merged(["path": path.map(JSONValue.string) ?? .null], at: image.place)])
        }
        return try statement.made()
    }
}

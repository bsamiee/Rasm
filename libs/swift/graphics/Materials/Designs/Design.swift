internal import Algorithms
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

    public final class Revision: Hashable, Sendable {
        private let current = Atomic<Bool>(true)
        fileprivate let files: [URL: FileObservation]
        fileprivate let isReusable: Bool
        let pictures: [MaterialPicture?]

        fileprivate init(_ images: [Image], observing files: [URL: FileObservation]) {
            self.files = files
            pictures = images.map { image in image.picture.map { picture in MaterialPicture(picture, layer: image.layer, observing: image.url.flatMap { url in files[url] }) } }
            isReusable = files.values.allSatisfy { file in file.version != nil }
        }

        public static func == (one: Revision, other: Revision) -> Bool { one === other }
        public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

        fileprivate func retire() { current.store(false, ordering: .releasing) }

        func requireCurrent() throws(RenderingError) {
            try RenderingError.checkCancellation()
            try RenderingError.require(files.allSatisfy { url, file in file.isCurrent(at: url) } && current.load(ordering: .acquiring), .cancelled)
        }
    }

    private struct Shown: Sendable { weak var design: MaterialDesign? }

    private struct Compilation: Sendable {
        private var committed: UInt64 = 0
        private var reload: UInt64 = 0
        private var revision: Revision?
        private weak var program: MaterialProgram?

        mutating func invalidate(at order: UInt64) {
            revision?.retire()
            (committed, reload, revision, program) = (order, order, nil, nil)
        }

        mutating func commit(_ sampled: [URL: Stat?], from order: UInt64, of document: Document) -> Revision {
            let superseded = order < committed
            committed = max(order, committed)
            switch revision {
            case let held? where superseded || sampled.allSatisfy({ url, version in held.files[url]?.version == version }): return held
            case let held:
                let versions = superseded ? document.versions : sampled
                let files = versions.mapKeyedValues { url, version in
                    switch held?.files[url] {
                    case let known? where known.version == version: known
                    case let known: FileObservation(version: version, identity: known == nil ? reload : document.library.freshIdentity)
                    }
                }
                let next = Revision(document.images, observing: files)
                held?.retire()
                (program, revision) = (nil, next)
                return next
            }
        }

        func live(for revision: Revision) throws(RenderingError) -> MaterialProgram? {
            try RenderingError.require(!Task.isCancelled && self.revision === revision, .cancelled)
            return program
        }

        mutating func publish(_ made: MaterialProgram, for revision: Revision) throws(RenderingError) -> MaterialProgram {
            let live = try self.live(for: revision) ?? made
            program = revision.isReusable ? live : nil
            return live
        }
    }

    @safe final class Document: Sendable {
        let handle: material_design
        let library: MaterialLibrary
        let images: [Image]
        private let files: Set<URL>

        var versions: [URL: Stat?] { Dictionary(uniqueKeysWithValues: files.lazy.map { url in (url, ImageSource.file(url).fileVersion) }) }

        @unsafe init(_ handle: material_design, in library: MaterialLibrary, images: [Image]) {
            unsafe (self.handle, self.library, self.images) = (handle, library, images)
            files = Set(images.lazy.compactMap(\.url))
        }

        deinit {
            unsafe library.runtime.design_destroy(handle)
            extendLifetime(library)
        }
    }

    private let document: Document
    private let printed = Mutex<String?>(nil)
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
        let made = try unsafe library.made { design, error in unsafe library.runtime.design_read(library.handle, text, text.utf8.count, design, error) }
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

    public var text: String { printed.withLock { held in held.cached { withExtendedLifetime(self) { unsafe String(cString: library.runtime.design_text_read(handle)) } } } }

    var content: JSONValue {
        get throws(RenderingError) {
            try decoded.withLock { held throws(RenderingError) in
                try held.cached { () throws(RenderingError) in
                    try RenderingError.bridging(as: { error in .refused(.init(.malformed, stating: "\(error)")) }, { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) })
                }
            }
        }
    }

    public func restated(as text: String) throws(RenderingError) -> MaterialDesign {
        try self.text.utf8.elementsEqual(text.utf8) ? self : MaterialDesign(text, in: library, relativeTo: directory, holding: held)
    }

    private static func blank(in library: MaterialLibrary, relativeTo directory: URL? = nil) throws(RenderingError) -> MaterialDesign {
        try MaterialDesign(#"{ "formed": [] }"#, in: library, relativeTo: directory)
    }

    // --- [STEPS]

    private var navigation: (steps: [Step], fields: [Step], named: [String: Step]) {
        nodes.withLock { held in
            held.cached {
                let graph = MaterialGraph.design(document)
                let (steps, fields) = (graph.steps(areFields: false), graph.steps(areFields: true))
                let names = chain(steps, fields).lazy.flatMap { step in [step.place, step.name].compacted().map { name in (name, step) } }
                return (steps, fields, Dictionary(names) { first, _ in first })
            }
        }
    }

    public var seed: UInt32 { MaterialGraph.design(document).seed }
    public var steps: [Step] { navigation.steps }
    public var fields: [Step] { navigation.fields }
    public var weathered: Range<Int> { MaterialGraph.design(document).weathered }

    public func control(at place: String) -> Control? {
        step(at: place).flatMap { step, path in library.storage.members(along: path, of: step.stage.name).flatMap { members in step.control(along: members) } }
    }

    public func titles(at place: String) -> [String] {
        step(at: place).flatMap { step, path in
            library.storage.members(along: path, of: step.stage.name).map { members in
                let indexed = members.contains { member in member.parameter.kind == .rows && !member.indices.isEmpty }
                let exists = !indexed || step.control(along: members, includingElements: true) != nil
                return exists ? [step.stage.title] + members.map { member in ([member.parameter.title] + member.indices.map { index in "\(index + 1)" }).joined(separator: " ") } : []
            }
        } ?? []
    }

    func addresses(of place: String) -> [String] {
        step(at: place).map { step, path in
            let alias = step.name.flatMap { name in navigation.named[name]?.place == step.place ? name : nil }
            return [step.place, alias].compactMap(\.self).map { prefix in path.isEmpty ? prefix : "\(prefix).\(path)" }
        } ?? [place]
    }

    func members(at place: String) -> [(parameter: MaterialLibrary.Parameter, indices: [Int])] {
        step(at: place).flatMap { step, path in library.storage.members(along: path, of: step.stage.name) } ?? []
    }

    static func scope(of place: String) -> (variant: String, path: String)? {
        let parts = place.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        return parts.count == 3 && parts[0] == "variants" && !parts[1].isEmpty && !parts[2].isEmpty ? (String(parts[1]), String(parts[2])) : nil
    }

    private func step(at address: String) -> (step: Step, path: Substring)? {
        let place = Self.scope(of: address)?.path ?? address
        let named = navigation.named
        let prefixes = sequence(first: place[...]) { path in path.lastIndex(of: ".").map { end in path[..<end] } }
        let malformed = place.last == "." || place.contains("..")
        return malformed
            ? nil
            : prefixes.firstNonNil { prefix -> (Step, Substring)? in
                let path = place[prefix.endIndex...].dropFirst()
                return named[String(prefix)].map { step in (step, path) }
            }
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
        let made = try unsafe library.made { design, error in unsafe library.runtime.design_lift(handle, place, design, error) }
        return unsafe MaterialDesign(made, in: library, relativeTo: directory, holding: held)
    }

    public func weavingFile(at place: String) throws(RenderingError) -> String {
        defer { extendLifetime(self) }
        return unsafe String(cString: try library.made { text, error in unsafe library.runtime.design_weave_read(handle, place, text, error) })
    }

    public func changes(from other: MaterialDesign) throws(RenderingError) -> [String] {
        try library.require(other.library)
        defer { extendLifetime((self, other)) }
        var count = 0
        try unsafe library.settled { error in unsafe library.runtime.design_changes_read(handle, other.handle, nil, 0, &count, error) }
        func changes() throws(RenderingError) -> [String] {
            var (named, places) = unsafe (0, [UnsafePointer<CChar>?](repeating: nil, count: count))
            try unsafe library.settled { error in unsafe library.runtime.design_changes_read(handle, other.handle, &places, count, &named, error) }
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
            return try unsafe library.made { design, error in unsafe library.runtime.design_edit(handle, records, records.count, design, error) }
        }
    }

    // --- [COMPILATION]

    public var compilationRevision: Revision { observed(at: library.freshIdentity) }

    @concurrent public func observedRevision() async -> Revision { compilationRevision }

    public var program: MaterialProgram {
        get async throws(RenderingError) {
            try RenderingError.checkCancellation()
            return try await program(for: observedRevision())
        }
    }

    @concurrent public func program(for revision: Revision) async throws(RenderingError) -> MaterialProgram {
        @Sendable func live() throws(RenderingError) -> MaterialProgram? { try compilation.withLock { held throws(RenderingError) in try held.live(for: revision) } }
        let program: MaterialProgram =
            switch try live() {
            case let match?: match
            case nil:
                try await compiling.value(for: revision) { [self] () async throws(RenderingError) in
                    switch try live() {
                    case let match?: match
                    case nil: try await MaterialProgram(self, showing: revision)
                    }
                }
            }
        try revision.requireCurrent()
        return try compilation.withLock { held throws(RenderingError) in try held.publish(program, for: revision) }
    }

    @discardableResult public func reloadImages() -> Revision {
        let order = compilation.withLock { held in
            let order = library.freshIdentity
            held.invalidate(at: order)
            return order
        }
        return observed(at: order)
    }

    private func observed(at order: UInt64) -> Revision {
        let versions = document.versions
        return compilation.withLock { held in held.commit(versions, from: order, of: document) }
    }

    // --- [SAVING]

    @concurrent public func write(to url: URL, gatheringPictures gathers: Bool = false) async throws(RenderingError) {
        try RenderingError.checkCancellation()
        let staysLinked = !gathers && held.isEmpty && url.deletingLastPathComponent() == directory
        let links = try links(including: staysLinked ? [] : variants)
        try await pictures(in: links).saved(beside: url, copies: gathers, by: library.ciContext) { paths throws(RenderingError) in ((), try moving(links, using: paths).text) }
    }

    private struct Link: Sendable {
        let place: String
        let value: JSONValue
        let paths: [String: String]

        func moved(using names: [String: String]) -> JSONValue? {
            let changes = paths.compactMapKeyedValues { _, old in names[old].flatMap { name in name == old ? nil : name } }
            func moved(_ value: JSONValue, at key: String) -> JSONValue {
                switch value {
                case .object(let members): .object(members.mapKeyedValues { name, member in moved(member, at: name.first == "[" ? key + name : "\(key).\(name)") })
                case .array(let rows): .array(rows.enumerated().map { index, row in moved(row, at: "\(key)[\(index)]") })
                case .string: changes[key].map(JSONValue.string) ?? value
                default: value
                }
            }
            return changes.isEmpty ? nil : moved(value, at: "")
        }
    }

    private func moving(_ links: [Link], using paths: [String: String]) throws(RenderingError) -> MaterialDesign {
        let moved = Dictionary(uniqueKeysWithValues: links.compactMap { link in link.moved(using: paths).map { value in (link.place, value) } })
        let edits = try moved.isEmpty ? nil : content["variants"]
        let ordered = Set(
            moved.compactMap { place, value -> String? in
                switch (Self.scope(of: place), value.entries) {
                case (let (name, key)?, nil):
                    let members = edits?[name]?["edits"]?.entries ?? [:]
                    return members.keys.contains { member in member.hasPrefix("\(key).") || member.hasPrefix("\(key)[") } ? name : nil
                default: return nil
                }
            })
        let direct = moved.compactMap { place, value -> Edit? in Self.scope(of: place).map { target in ordered.contains(target.variant) } == true ? nil : .write(place, value) }
        let places = try ordered.isEmpty ? [] : changes(from: applying(ordered.map { name in .create(variant: name) }))
        let variants = try ordered.map { name throws(RenderingError) -> Edit in
            let root = "variants.\(name)"
            let list = "\(root).edits"
            let members = edits?[name]?["edits"]?.entries ?? [:]
            let entries = try places.lazy.filter { path in path.hasPrefix("\(list).") }.map { path throws(RenderingError) in
                let key = String(path.dropFirst(list.count + 1))
                let value = moved["\(root).\(key)"] ?? members[key]
                let object = try RenderingError.bridging(as: RenderingError.unwritten) { try JSONEncoder().encode([key: value]) }
                return String(decoding: object.dropFirst().dropLast(), as: UTF8.self)
            }
            return .json(list, "{\(entries.joined(separator: ","))}")
        }
        return try moved.isEmpty ? self : applying(direct + variants)
    }

    private func links(including variants: [Variant]) throws(RenderingError) -> [Link] {
        let document = try content
        let base = (document.entries ?? [:]).lazy.filter { key, _ in key != "variants" }
        let paths = Array(base.flatMap { key, value in value.picturePaths(at: key) { _ in false } })
        let stated = paths.compactMap { place, path in path.isEmpty ? nil : Link(place: place, value: .string(path), paths: ["": path]) }
        let known = Set(paths.map { place, _ in String(place.dropLast(".path".count)) })
        let authored = variants.compactMap { variant in document["variants"]?[variant.name]?["edits"]?.entries.flatMap { edits in edits.isEmpty ? nil : (variant.name, edits) } }
        let added = try authored.map { name, edits throws(RenderingError) -> [Link] in
            try RenderingError.checkCancellation()
            let shown = try showing(variant: name)
            let places = known.union(shown.images.lazy.flatMap { image in shown.addresses(of: image.place) })
            return edits.compactMap { key, value in
                let found = value.picturePaths(at: "") { suffix in
                    let address = key + suffix
                    let slot = address.hasSuffix(".path") ? String(address.dropLast(".path".count)) : address
                    return places.contains(slot) || shown.members(at: slot).last?.parameter.kind == .picture
                }.filter { _, path in !path.isEmpty }
                return found.isEmpty ? nil : Link(place: "variants.\(name).\(key)", value: value, paths: Dictionary(uniqueKeysWithValues: found))
            }
        }
        return stated + added.flatMap(\.self)
    }

    private func pictures(in links: [Link]) -> [String: FieldPicture] {
        let shown = Dictionary(images.compactMap { image in image.picture.map { picture in (image.path, picture) } }) { first, _ in first }
        return Dictionary(
            uniqueKeysWithValues: Set(links.lazy.flatMap { link in link.paths.values }).map { path in
                (path, shown[path] ?? held[path] ?? .file(URL(filePath: path, directoryHint: .notDirectory, relativeTo: directory).absoluteURL))
            })
    }
}

extension JSONValue {
    fileprivate func picturePaths(at key: String, includes: (String) -> Bool) -> [(String, String)] {
        switch self {
        case .string(let path) where !path.isEmpty && includes(key): return [(key, path)]
        case .object(let entries):
            switch (entries["path"], entries["content"]) {
            case (.string(let path)?, .some): return [("\(key).path", path)]
            default: return entries.flatMap { name, value in value.picturePaths(at: name.first == "[" ? key + name : "\(key).\(name)", includes: includes) }
            }
        case .array(let rows): return rows.enumerated().flatMap { index, row in row.picturePaths(at: "\(key)[\(index)]", includes: includes) }
        default: return []
        }
    }
}

extension Optional {
    mutating func cached<Failure: Error>(_ make: () throws(Failure) -> Wrapped) throws(Failure) -> Wrapped {
        switch self {
        case let value?: return value
        case nil:
            let value = try make()
            self = value
            return value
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
            case empty(material_edit_kind)
            case text(String, as: material_edit_kind = .text)
            case value(any Encodable & Sendable)
            case numbers([Double])
            case design(MaterialDesign)
            case stated(@Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [Edit])
        }

        private let place: String
        private let content: Content

        public static func seed(_ value: UInt32) -> Self { write("seed", value) }
        public static func preset(_ place: String, _ name: String) -> Self { write("\(place).base", name) }
        public static func append(to place: String, preset: String? = nil) -> Self {
            stated(place) { statement, place throws(RenderingError) in [.write(try statement.nextRow(at: place), ["base": preset].compactMapValues(\.self))] }
        }
        public static func set(_ place: String, _ numbers: Double...) -> Self { set(place, numbers) }
        public static func set(_ place: String, _ numbers: [Double]) -> Self { Self(place: place, content: .numbers(numbers)) }

        public static func write(_ place: String, _ value: some Encodable & Sendable) -> Self { Self(place: place, content: .value(value)) }
        public static func json(_ place: String, _ text: String) -> Self { Self(place: place, content: .text(text)) }

        public static func follow(_ place: String, _ field: String, lane: field_lane = .x, reach: field_reach = .texel, response: FieldResponse = FieldResponse()) -> Self {
            keys(place) { statement, place throws(RenderingError) in
                let source: [String: JSONValue] = ["field": .string(field), "lane": lane.stated, "reach": reach.stated, "follows": .bool(true)]
                return try response.stated(lanes: statement.lanes(at: place), includingDefaults: true).merging(source) { _, source in source }
            }
        }

        public static func respond(_ place: String, _ response: FieldResponse) -> Self {
            keys(place) { statement, place throws(RenderingError) in try response.stated(lanes: statement.lanes(at: place), includingDefaults: true) }
        }

        public static func resume(_ place: String) -> Self {
            keys(place) { statement, place throws(RenderingError) in
                try RenderingError.require(statement.holdsFollower(at: place), .absent, at: place, stating: "\(place) holds no field to follow again")
                return ["follows": .bool(true)]
            }
        }

        public static func source(_ place: String, lane: field_lane) -> Self { keys(place) { _, _ in ["lane": lane.stated] } }
        public static func source(_ place: String, reach: field_reach) -> Self { keys(place) { _, _ in ["reach": reach.stated] } }
        public static func guide(_ place: String, field: String?) -> Self { keys(place) { _, _ in ["field": field.map(JSONValue.string) ?? .null] } }
        public static func guide(_ place: String, extent: SIMD2<Float>) -> Self { keys(place) { _, _ in ["extent": .array([.stated(extent.x), .stated(extent.y)])] } }
        public static func picture(_ place: String, linking url: URL) -> Self { keys(place) { statement, _ throws(RenderingError) in ["path": .string(try statement.link(.file(url)))] } }
        public static func picture(_ place: String, page: Int) -> Self { keys(place) { _, place throws(RenderingError) in ["page": try MaterialStatement.page(page, at: place)] } }
        public static func picture(_ place: String, layer: String?) -> Self { keys(place) { _, _ in ["layer": layer.map(JSONValue.string) ?? .null] } }
        public static func picture(_ place: String, content: field_picture_content) -> Self { keys(place) { _, _ in ["content": content.stated] } }

        public static func picture(_ place: String, _ picture: FieldPicture, layer: String? = nil) -> Self {
            keys(place) { statement, place throws(RenderingError) in try statement.picture(picture, layer: layer, at: place) }
        }

        private static func keys(_ place: String, _ keys: @escaping @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [String: JSONValue]) -> Self {
            stated(place) { statement, place throws(RenderingError) in [try statement.merged(keys(statement, place), at: place)] }
        }

        public static func change<Record: BitwiseCopyable>(_ place: String, storage: RecordStorage<Record>? = nil, _ members: MaterialMember<Record>...) -> Self {
            let layout = storage?.layout ?? RecordLayout(of: Record.self)
            return stated(place) { statement, place throws(RenderingError) in
                try members.forEach { member throws(RenderingError) in try statement.add(member.edits(statement, place, layout)) }
                return []
            }
        }

        public static func field(_ name: String, _ field: Field, of surface: String? = nil) -> Self {
            stated("fields.\(name)") { statement, place throws(RenderingError) in
                let value = try field.statement(by: statement.parts)
                let source = try statement.resolved(value.stating(["surface": surface.map(JSONValue.string)]), at: place)
                return [.write(place, source)]
            }
        }

        public static func lay(_ material: Material, at place: String = "formed") -> Self {
            laying(at: place) { root throws(RenderingError) in try MaterialDesign(material, in: root.library, relativeTo: root.directory) }
        }

        public static func lay(_ design: MaterialDesign, at place: String) -> Self { laying(at: place) { _ in design } }

        static func stated(_ place: String, _ edits: @escaping @Sendable (MaterialStatement, _ place: String) throws(RenderingError) -> [Self]) -> Self { Self(place: place, content: .stated(edits)) }

        private static func laying(at place: String, _ design: @escaping @Sendable (MaterialDesign) throws(RenderingError) -> MaterialDesign) -> Self {
            stated(place) { statement, place throws(RenderingError) in [Self(place: place, content: .design(try design(statement.design).rebased(by: statement)))] }
        }

        public static func move(_ source: String, to place: String) -> Self { Self(place: place, content: .text(source, as: .move)) }
        public static func copy(_ source: String, to place: String) -> Self { Self(place: place, content: .text(source, as: .copy)) }
        public static func update(_ place: String = "") -> Self { Self(place: place, content: .empty(.update)) }
        public static func keep(_ place: String = "") -> Self { Self(place: place, content: .empty(.keep)) }
        public static func restore(_ place: String) -> Self { Self(place: place, content: .empty(.restore)) }

        public static func create(variant name: String) -> Self { write("variants.\(name)", ["edits": JSONValue.object([:])]) }
        public static func take(variant name: String, at place: String = "") -> Self { Self(place: place, content: .text(name, as: .variant)) }
        public static func approve(variant name: String, at date: Date?) -> Self { write("variants.\(name)", ["approved": date?.timeIntervalSince1970 ?? 0]) }

        public func within(variant name: String) -> Self { Self(place: ["variants", name, place].filter { part in !part.isEmpty }.joined(separator: "."), content: content) }

        fileprivate func stated(by statement: MaterialStatement) throws(RenderingError) -> [Self] {
            switch content {
            case .numbers(let numbers) where !numbers.isEmpty && MaterialDesign.scope(of: place) != nil:
                let value: JSONValue = numbers.count == 1 ? .stated(numbers[0]) : .array(numbers.map(JSONValue.stated))
                return [try statement.merged(["value": value, "follows": .bool(false)], at: place)]
            case .empty, .text, .value, .numbers, .design: return [self]
            case .stated(let edits): return try edits(statement, place)
            }
        }

        @unsafe fileprivate func record(in arena: RecordArena) throws(RenderingError) -> material_edit {
            @unsafe func edit(_ kind: material_edit_kind, _ value: UnsafeRawPointer? = nil, _ count: Int = 0) -> material_edit {
                unsafe material_edit(place: arena.text(place), value: value, count: count, kind: kind, reserved: 0)
            }
            switch content {
            case .empty(let kind): return unsafe edit(kind)
            case .text(let text, let kind): return unsafe edit(kind, arena.text(text), text.utf8.count)
            case .value(let stated):
                let text = try RenderingError.bridging(as: { _ in .refused(.init(.unfit, at: place, stating: "\(place) was given a value no design can state")) }, { try JSONEncoder().encode(stated) })
                return unsafe edit(.text, arena.copy(text), text.count)
            case .numbers(let numbers): return unsafe edit(.lanes, arena.copy(numbers), numbers.count)
            case .design(let design): return unsafe edit(.design, unsafeBitCast(design.handle, to: UnsafeRawPointer.self), 1)
            case .stated: throw .refused(.init(.malformed, at: place, stating: "An edit at \(place) still needs its design"))
            }
        }
    }

    private func rebased(by root: MaterialStatement) throws(RenderingError) -> MaterialDesign {
        try root.design.library.require(library)
        let links = try links(including: [])
        let paths = try pictures(in: links).mapKeyedValues { _, picture throws(RenderingError) in try root.link(picture) }
        return try moving(links, using: paths)
    }
}

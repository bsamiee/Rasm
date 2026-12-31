internal import CasePathsCore
internal import CoreGraphics
package import Encoding
package import Foundation
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package protocol SharedPart: Codable, Hashable, Sendable {
    static var section: String { get }

    var stem: String { get }

    init(stating stated: JSONValue, by parts: DesignParts) throws(RenderingError)

    func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue
}

extension SharedPart {
    package init(stating stated: JSONValue, by parts: DesignParts) throws(RenderingError) { self = try parts.decoded(Self.self, from: stated, at: Self.section) }

    package func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue { try parts.encoded(self) }
}

package final class DesignParts: Sendable {
    private struct Named {
        var catalog: DesignCatalog
        var pictures: [String: FieldPicture] = [:]
        var added: [String: [String: JSONValue]] = [:]
        var read: [String: Result<any SharedPart, RenderingError>] = [:]
        var keys: Set<String> = ["stage"]
        var names: [AnyHashable: String] = [:]
    }

    private static let key = CodingUserInfoKey(rawValue: "design")

    private let content: JSONValue
    private let directory: URL?
    private let isShared: Bool
    private let mentions: Set<String>
    private let named: Mutex<Named>

    package init(knowing catalog: DesignCatalog = .fields, relativeTo directory: URL?, within content: JSONValue, holding held: [String: FieldPicture]) {
        (self.content, self.directory, isShared, mentions) = (content, directory, true, content.mentions)
        named = Mutex(Named(catalog: catalog + .fields, pictures: held))
    }

    private init() {
        (content, directory, isShared, mentions) = (.null, nil, false, [])
        named = Mutex(Named(catalog: .fields))
    }

    package var added: [String: [String: JSONValue]] { named.withLock { named in named.added } }
    package var held: [String: FieldPicture] { named.withLock { named in named.pictures } }

    package static func of(_ info: [CodingUserInfoKey: Any]) -> DesignParts { key.flatMap { key in info[key] as? DesignParts } ?? DesignParts() }

    package static func path(for keys: [any CodingKey], at place: String = "") -> String {
        keys.reduce(place) { path, key in key.intValue.map { index in "\(path)[\(index)]" } ?? DesignStep.inner(key.stringValue, of: path) }
    }

    // --- [VALUES]

    var catalog: DesignCatalog { named.withLock { named in named.catalog } }

    private var info: [CodingUserInfoKey: any Sendable] { Self.key.map { key -> [CodingUserInfoKey: any Sendable] in [key: self] } ?? [:] }

    package func encoded(_ value: some Encodable, at place: String = "") throws(RenderingError) -> JSONValue {
        let encoder = JSONEncoder(nonConformingFloatEncodingStrategy: .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan"))
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.userInfo = info
        return switch value as? JSONValue {
        case let tree?: tree
        case nil: try RenderingError.designing(place) { () throws(CodingError) in try JSONValue(encoding: value, using: encoder) }
        }
    }

    package func decoded<Value: Decodable>(_: Value.Type = Value.self, from stated: JSONValue, at place: String) throws(RenderingError) -> Value {
        let decoder = JSONDecoder(keyDecodingStrategy: .convertFromSnakeCase)
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        decoder.userInfo = info
        return try RenderingError.designing(place) { () throws(CodingError) in try stated.decoded(as: Value.self, using: decoder) }
    }

    package func choice<Choice: NativeChoice>(_ name: String, of stated: JSONValue) throws(RenderingError) -> Choice? {
        try stated[name].map { value throws(RenderingError) in try Choice(stated: value, at: name) }
    }

    package func opened<File>(_ path: String, as _: File.Type = File.self) throws(RenderingError) -> File {
        let file = try catalog.file(at: URL(naming: path, relativeTo: directory)) as? File
        return try RenderingError.require(file, or: .refused(.init(.absent, at: path, stating: "\(path) is not open, so nothing reads it")))
    }

    func shared(_ value: some Encodable, at place: String, along steps: [DesignStep]) throws(RenderingError) -> JSONValue {
        let isWhole = steps.isEmpty || steps.count == 2 && steps.first == .name(Field.section)
        return switch isWhole ? nil : value as? Field {
        case let field?: try Result { () throws(RenderingError) in try stated(field) }.mapError { error in error.under(place) }.get()
        case nil: try encoded(value, at: place)
        }
    }

    // --- [KINDS]

    package func know(_ catalog: DesignCatalog) { named.withLock { $0.catalog += catalog } }

    package func kind(of stated: JSONValue, by key: String) -> Any.Type? { stated[key]?.string.flatMap { catalog[$0] } }

    package func tagged(_ value: some Encodable, by key: String) throws(RenderingError) -> JSONValue {
        let tag = named.withLock { named in
            named.keys.insert(key)
            return named.catalog.tag(of: type(of: value))
        }
        let stated = try encoded(value)
        return (stated.entries == nil ? .object(["_0": stated]) : stated).stating([key: .string(tag)])
    }

    package func untagged<Kind>(_ stated: JSONValue, by key: String, as _: Kind.Type = Kind.self) throws(RenderingError) -> Kind {
        let name = stated[key]?.text ?? "nothing"
        func made<Value: Decodable>(_ type: Value.Type) throws(RenderingError) -> any Decodable {
            try decoded(type, from: stated["_0"] ?? .object((stated.entries ?? [:]).filter { name, _ in name != key }), at: name)
        }
        let value = try (kind(of: stated, by: key) as? any Decodable.Type).map { type throws(RenderingError) in try made(type) }
        return try RenderingError.require(value as? Kind, or: .refused(.init(.unknown, at: name, stating: "This build knows no \(key) named \(name)")))
    }

    package func record(_ stated: JSONValue, as expected: Any.Type? = nil) throws(RenderingError) -> AuthoredRecord {
        switch (kind(of: stated, by: "stage") as? any ListedRecord.Type, expected) {
        case (let record?, let expected?) where record != expected: throw .refused(.init(.unfit, at: stated["stage"]?.text, stating: "This part takes a \(expected), but the design gives a \(record)"))
        case (let record?, _): return try AuthoredRecord(stated.entries ?? [:], as: record, by: self)
        case (nil, _): throw .refused(.init(.unknown, at: stated["stage"]?.text, stating: "\(stated["stage"]?.text ?? "Nothing") names no record this build knows"))
        }
    }

    func isRetyped(from old: [String: JSONValue], to new: [String: JSONValue]) -> Bool {
        let (keys, catalog) = named.withLock { named in (named.keys, named.catalog) }
        return keys.contains { key in old[key] != new[key] && [old[key], new[key]].contains { tag in tag?.string.flatMap { name in catalog[name] } != nil } }
    }

    // --- [SHARED]

    package func stated<Part: SharedPart>(_ part: Part) throws(RenderingError) -> JSONValue {
        switch (isShared, named.withLock { named in named.names[AnyHashable(part)] }) {
        case (false, _): return try part.statement(by: self)
        case (true, let name?): return .string(name)
        case (true, nil):
            let statement = try part.statement(by: self)
            let known = content[Part.section]?.entries ?? [:]
            return named.withLock { named in
                let entries = known.merging(named.added[Part.section] ?? [:]) { _, added in added }
                let same = entries.filter { _, held in held == statement }.keys.min()
                let name = same ?? Self.unused(part.stem, among: mentions.union(entries.keys))
                named.added[Part.section, default: [:]].merge(same == nil ? [name: statement] : [:]) { _, added in added }
                named.names[AnyHashable(part)] = name
                return .string(name)
            }
        }
    }

    package func part<Part: SharedPart>(_ stated: JSONValue) throws(RenderingError) -> Part {
        switch stated.string {
        case let name?: try part(named: name)
        case nil: try Part(stating: stated, by: self)
        }
    }

    private func part<Part: SharedPart>(named name: String) throws(RenderingError) -> Part {
        let place = DesignStep.inner(name, of: Part.section)
        let circular = RenderingError.refused(.init(.circular, at: place, stating: "\(place) reads itself"))
        let (known, added) = named.withLock { named in (named.read.updateValue(named.read[place] ?? .failure(circular), forKey: place), named.added[Part.section]?[name]) }
        let read =
            known
            ?? Result { () throws(RenderingError) -> any SharedPart in
                let unknown = RenderingError.refused(.init(.unknown, at: place, stating: "\(Part.section) holds nothing named \(name)"))
                return try Part(stating: RenderingError.require(added ?? content[Part.section]?[name], or: unknown), by: self)
            }.mapError { error in error.under(place) }
        named.withLock { named in
            named.read[place] = read
            switch read {
            case .success(let part): named.names[AnyHashable(part)] = named.names[AnyHashable(part)] ?? name
            case .failure: break
            }
        }
        return try RenderingError.require(read.get() as? Part, or: .refused(.init(.unfit, at: place, stating: "\(place) holds another kind of part")))
    }

    func settled(_ written: JSONValue) -> JSONValue {
        let added = added.filter { _, statements in !statements.isEmpty }
        let whole = added.reduce(written) { whole, section in whole.stating([section.key: .object(section.value.merging(whole[section.key]?.entries ?? [:]) { _, held in held })]) }
        let read = named.withLock { named in named.read.keys.map { place in String(place.prefix { letter in letter != "." }) } }
        let sections = Set(read).union(added.keys).union([Field.section])
        let entries = Dictionary(uniqueKeysWithValues: sections.map { section in (section, whole[section]?.entries ?? [:]) })
        let live = whole.reachable(through: entries) { section, name in !mentions.contains(name) && added[section]?[name] == nil }
        func stem(_ name: String) -> String { name.replacing(/_\d+$/, with: "") }
        let heirs = entries.mapKeyedValues { section, parts -> [String: String] in
            let lost = Dictionary(grouping: parts.keys.filter { name in !live.contains(name) && mentions.contains(name) }.sorted(), by: stem)
            let made = Dictionary(grouping: (added[section] ?? [:]).keys.filter(live.contains).sorted(), by: stem)
            return Dictionary(uniqueKeysWithValues: made.flatMap { stem, names in zip(names, lost[stem] ?? []) })
        }
        let settled = entries.mapKeyedValues { section, parts -> JSONValue? in
            let kept = parts.filter { name, _ in live.contains(name) }.map { name, value -> (String, JSONValue) in
                heirs[section]?[name].map { heir in (heir, parts[heir].flatMap { held in restated(heir, in: section).map { read in value.keeping(held, readAs: read, by: self) } } ?? value) } ?? (
                    name, value
                )
            }
            return kept.isEmpty ? nil : .object(Dictionary(uniqueKeysWithValues: kept))
        }
        let names = heirs.values.reduce(into: [:]) { names, section in names.merge(section) { held, _ in held } }
        return .object((whole.entries ?? [:]).filter { name, _ in !sections.contains(name) }.merging(settled.compactMapValues(\.self)) { _, parts in parts }).replacing { _, text in names[text] ?? text
        }
    }

    private func restated(_ name: String, in section: String) -> JSONValue? {
        let part = named.withLock { named in named.read[DesignStep.inner(name, of: section)] }
        return try? part?.get().statement(by: self)
    }

    static func unused(_ stem: String, among taken: Set<String>) -> String {
        taken.contains(stem) ? (2...).lazy.map { count in "\(stem)_\(count)" }.first { name in !taken.contains(name) } ?? stem : stem
    }

    // --- [PICTURES]

    package func stated(_ picture: FieldPicture) throws(RenderingError) -> JSONValue {
        try RenderingError.require(picture.page >= 0, .invalid, at: "page", stating: "The page must be a nonnegative index")
        _ = try picture.region?.region(in: SIMD2(repeating: Int.max))
        let source: JSONValue =
            switch picture.source {
            case .content: .object(["path": .string("")])
            case .made(let source as any PictureSource & Encodable): try tagged(source, by: "source")
            case .file, .texture, .image, .made: .object(["path": .string(try name(of: picture))])
            }
        let region = picture.region.map { region in JSONValue.array([region.origin.x, region.origin.y, region.size.width, region.size.height].map { number in .stated(Double(number)) }) }
        return source.stating(["content": picture.holds.stated, "page": picture.page == 0 ? nil : .integer(Int128(picture.page)), "region": region])
    }

    private func name(of picture: FieldPicture) throws(RenderingError) -> String {
        try named.withLock { named throws(RenderingError) in
            switch picture.source {
            case .file(let url):
                let path = url.path(from: directory)
                let name = named.pictures[path].map { $0.source != picture.source } == true ? url.path(percentEncoded: false) : path
                var file = FieldPicture.file(url)
                file.region = picture.region
                named.pictures[name] = file
                return name
            default:
                try RenderingError.require(isShared, .unfit, stating: "A picture in memory has no path. A Design holds it under a name")
                let name =
                    named.pictures.compactMap { name, held in held.source == picture.source && held.page == picture.page ? name : nil }.min()
                    ?? Self.unused("picture", among: mentions.union(named.pictures.keys))
                named.pictures[name] = picture
                return name
            }
        }
    }

    package func picture(_ stated: JSONValue) throws(RenderingError) -> FieldPicture {
        let path = stated.entries == nil ? stated.text : stated["path"]?.text ?? ""
        let known = held[path]
        func made() throws(RenderingError) -> any PictureSource { try untagged(stated, by: "source") }
        let source: FieldPicture.Source =
            switch (known, stated["source"]) {
            case (let held?, _): held.source
            case (nil, .some): .made(try made())
            case (nil, nil): path.isEmpty ? .content : .file(URL(naming: path, relativeTo: directory))
            }
        var picture = FieldPicture(source, holds: try choice("content", of: stated) ?? known?.holds ?? .color)
        let page = stated["page"].map { page in page.whole.flatMap { number in Int(exactly: number) } ?? -1 } ?? known?.page ?? 0
        try RenderingError.require(page >= 0, .invalid, at: "page", stating: "The page must be a nonnegative index")
        let sides = stated["region"].map { region in region.list?.count == 4 ? region.list?.compactMap(\.stated) ?? [] : [] }
        try RenderingError.require(sides.map { sides in sides.count == 4 } ?? true, .malformed, at: "region", stating: "A picture region needs an origin and two dimensions")
        picture.page = page
        picture.region = sides.map { sides in CGRect(x: sides[0], y: sides[1], width: sides[2], height: sides[3]) }
        _ = try picture.region?.region(in: SIMD2(repeating: Int.max))
        return picture
    }

    package func path(of url: URL) -> String { url.path(from: directory) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Field: Codable, SharedPart {
    package static var section: String { "fields" }

    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).part(JSONValue(from: decoder)) }

    package init(stating stated: JSONValue, by parts: DesignParts) throws(RenderingError) {
        func made(_ design: any FieldDesign) -> Self { Self(design) }
        let isDesign = parts.kind(of: stated, by: "stage") is any FieldDesign.Type
        self = try isDesign ? made(parts.untagged(stated, by: "stage")) : Self(parts.record(stated))
    }

    package var stem: String {
        let files = record.pictures.lazy.compactMap { picture -> String? in
            switch picture.source {
            case .file(let url): url.deletingPathExtension().lastPathComponent
            case .content, .texture, .image, .made: nil
            }
        }
        return files.first?.replacing(/[.\[\]]/, with: "_") ?? record.name.split(separator: "_", maxSplits: 1).last.map { stem in String(stem) } ?? record.name
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        try (encoder.codingPath.isEmpty ? statement(by: parts) : parts.stated(self)).encode(to: encoder)
    }

    package func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue {
        switch design {
        case let design as any FieldDesign & Encodable: return try parts.tagged(design, by: "stage")
        case let design?: throw .refused(.init(.unfit, at: String(describing: type(of: design)), stating: "A design can state a field made for an extent once its type is Codable"))
        case nil: return .object(try record.stated(by: parts)).stating(["stage": .string(record.name)])
        }
    }
}

extension JSONValue {
    var mentions: Set<String> {
        let edited = (self["variants"]?.entries ?? [:]).values.flatMap { variant in (variant["edits"]?.entries ?? [:]).keys }
        let steps = edited.flatMap { place in (try? DesignStep.steps(to: place)) ?? [] }
        return Set(strings()).union(
            steps.compactMap { step in
                switch step {
                case .name(let name): name
                case .entry, .next: nil
                }
            })
    }

    fileprivate func reachable(through sections: [String: [String: Self]], keeping isRoot: (_ section: String, _ name: String) -> Bool) -> Set<String> {
        let parts = sections.flatMap { section, parts in parts.map { name, value in (name: name, isRoot: isRoot(section, name), mentions: value.mentions) } }
        let inner = Dictionary(parts.map { part in (part.name, part.mentions) }) { one, other in one.union(other) }
        let roots = Self.object((entries ?? [:]).filter { name, _ in sections[name] == nil }).mentions.union(parts.filter(\.isRoot).map(\.name))
        return sequence(first: (frontier: roots, seen: roots)) { level in
            let next = Set(level.frontier.flatMap { name in inner[name] ?? [] }).subtracting(level.seen)
            return next.isEmpty ? nil : (frontier: next, seen: level.seen.union(next))
        }.reduce(roots) { _, level in level.seen }
    }
}

extension URL {
    init(naming path: String, relativeTo directory: URL?) { self = URL(filePath: path, directoryHint: .notDirectory, relativeTo: directory).standardizedFileURL }

    package func path(from directory: URL?) -> String {
        let (parts, home) = (standardizedFileURL.pathComponents, directory?.standardizedFileURL.pathComponents ?? [])
        let shared = zip(parts, home).prefix { one, other in one == other }.count
        return shared > 1 ? (Array(repeating: "..", count: home.count - shared) + parts.dropFirst(shared)).joined(separator: "/") : path(percentEncoded: false)
    }
}

extension RenderingError {
    private init(design error: any Error, at place: String) {
        func path(_ keys: [any CodingKey]) -> String { DesignParts.path(for: keys, at: place) }
        self =
            switch error {
            case let refused as Self: refused.under(place)
            case DecodingError.keyNotFound(let key, let context): .refused(.init(.missing, at: path(context.codingPath + [key]), stating: "\(key.stringValue) is not stated"))
            case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
                .refused(.init(.malformed, at: path(context.codingPath), stating: context.debugDescription))
            case EncodingError.invalidValue(_, let context): .refused(.init(.unfit, at: path(context.codingPath), stating: context.debugDescription))
            default: .refused(.init(.malformed, at: place, stating: error.localizedDescription))
            }
    }

    func under(_ place: String) -> Self {
        switch self {
        case .refused(let refusal): .refused(refusal.under(place))
        case .unmet(let requirement): .refused(.init(.unfit, at: place, stating: requirement.description))
        default: self
        }
    }

    fileprivate static func designing<Value>(_ place: String, _ work: () throws(CodingError) -> Value) throws(Self) -> Value {
        do throws(CodingError) { return try work() } catch { throw Self(design: error.originalError, at: place) }
    }
}

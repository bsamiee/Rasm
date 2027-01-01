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

    init(stating stated: JSONValue, by parts: DesignParts, at place: String) throws(RenderingError)

    func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue
}

extension SharedPart {
    package init(stating stated: JSONValue, by parts: DesignParts, at place: String = "") throws(RenderingError) { self = try parts.decoded(from: stated, at: place) }

    package func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue { try parts.encoded(self) }
}

package final class DesignParts: Sendable {
    private struct Named {
        let content: JSONValue?
        lazy var mentions = content?.mentions ?? []
        var catalog: DesignCatalog
        var pictures: [String: FieldPicture] = [:]
        var added: [String: [String: JSONValue]] = [:]
        var read: [String: [String: any SharedPart]] = [:]
        var keys: Set<String> = ["stage"]
        var names: [AnyHashable: String] = [:]
        var replacements: [String: [String: JSONValue]] = [:]
    }

    private static let key = CodingUserInfoKey(rawValue: "design")

    private let directory: URL?
    private let named: Mutex<Named>
    private let reading = TaskLocal(wrappedValue: Set<String>())

    package init(knowing catalog: DesignCatalog = [:], relativeTo directory: URL?, within content: JSONValue, holding held: [String: FieldPicture]) {
        self.directory = directory
        named = Mutex(Named(content: content, catalog: catalog + .fields, pictures: held))
    }

    private init() {
        directory = nil
        named = Mutex(Named(content: nil, catalog: .fields))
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
        switch value {
        case let tree as JSONValue: return tree
        default:
            let tokens = JSONValue.nonfinite
            let floats = JSONEncoder.NonConformingFloatEncodingStrategy.convertToString(positiveInfinity: tokens.positive, negativeInfinity: tokens.negative, nan: tokens.nan)
            let encoder = JSONEncoder(nonConformingFloatEncodingStrategy: floats, keyEncodingStrategy: .convertToSnakeCase, userInfo: info)
            return try RenderingError.catching(JSONValue(encoding: value, using: encoder), as: { (error: CodingError) in .init(design: error, at: place) })
        }
    }

    package func decoded<Value: Decodable>(_: Value.Type = Value.self, from stated: JSONValue, at place: String) throws(RenderingError) -> Value {
        switch stated {
        case let tree as Value where Value.self == JSONValue.self: return tree
        case _ where Value.self == Double.self && stated.string == nil:
            let exact = Double(exactly: stated).flatMap { $0 as? Value }
            return try RenderingError.require(exact, or: .refused(.init(.unfit, at: place, stating: "\(stated.text) is not an exact Double")))
        default:
            let tokens = JSONValue.nonfinite
            let floats = JSONDecoder.NonConformingFloatDecodingStrategy.convertFromString(positiveInfinity: tokens.positive, negativeInfinity: tokens.negative, nan: tokens.nan)
            let decoder = JSONDecoder(nonConformingFloatDecodingStrategy: floats, keyDecodingStrategy: .convertFromSnakeCase, userInfo: info)
            return try RenderingError.catching(stated.decoded(as: Value.self, using: decoder), as: { (error: CodingError) in .init(design: error, at: place) })
        }
    }

    package func choice<Choice: NativeChoice>(_ name: String, of stated: JSONValue) throws(RenderingError) -> Choice? {
        try stated[name].map { value throws(RenderingError) in try Choice(stated: value, at: name) }
    }

    package func opened<File>(_ path: String, as _: File.Type = File.self) throws(RenderingError) -> File {
        let file = try catalog.file(at: URL(naming: path, relativeTo: directory)) as? File
        return try RenderingError.require(file, or: .refused(.init(.absent, at: path, stating: "\(path) is not open, so nothing reads it")))
    }

    func shared(_ value: some Encodable, at place: String, along steps: [DesignStep]) throws(RenderingError) -> JSONValue {
        switch value {
        case let field as Field where !steps.isEmpty && (steps.count != 2 || steps.first != .name(Field.section)):
            try RenderingError.catching(stated(field), as: { (error: RenderingError) in error.under(place) })
        default: try encoded(value, at: place)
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
        let value = try (kind(of: stated, by: key) as? any Decodable.Type).map { type throws(RenderingError) -> any Decodable in
            try decoded(type, from: stated["_0"] ?? .object((stated.entries ?? [:]).filter { name, _ in name != key }), at: name)
        }
        return try RenderingError.require(value as? Kind, or: .refused(.init(.unknown, at: name, stating: "This build knows no \(key) named \(name)")))
    }

    package func record(_ stated: JSONValue, as expected: Any.Type? = nil, at place: String = "") throws(RenderingError) -> AuthoredRecord {
        let stage = stated["stage"]?.text
        let path = place.isEmpty ? stage : RecordLayout.joined(place, "stage")
        return switch (kind(of: stated, by: "stage") as? any ListedRecord.Type, expected) {
        case (let record?, let expected?) where record != expected: throw .refused(.init(.unfit, at: path, stating: "This part takes a \(expected), but the design gives a \(record)"))
        case (let record?, _): try AuthoredRecord(stated.entries ?? [:], as: record, by: self, at: place)
        case (nil, _): throw .refused(.init(.unknown, at: path, stating: "\(stage ?? "Nothing") names no record this build knows"))
        }
    }

    func isRetyped(from old: [String: JSONValue], to new: [String: JSONValue]) -> Bool {
        let (keys, catalog) = named.withLock { named in (named.keys, named.catalog) }
        return keys.contains { key in old[key] != new[key] && [old[key], new[key]].contains { tag in tag?.string.flatMap { name in catalog[name] } != nil } }
    }

    // --- [SHARED]

    package func stated<Part: SharedPart>(_ part: Part) throws(RenderingError) -> JSONValue {
        switch named.withLock({ named in (named.content, named.names[AnyHashable(part)]) }) {
        case (nil, _): return try part.statement(by: self)
        case (_, let name?): return .string(name)
        case (let content?, nil):
            let statement = try part.statement(by: self)
            let known = content[Part.section]?.entries ?? [:]
            return named.withLock { named in
                let added = named.added[Part.section] ?? [:]
                let same = [known, added].joined().lazy.filter { $0.value == statement }.map(\.key).min()
                let name = same.value {
                    let taken = named.mentions.union(known.keys).union(named.added.values.flatMap(\.keys))
                    let name = Self.unused(part.stem, among: taken)
                    named.added[Part.section, default: [:]][name] = statement
                    return name
                }
                named.names[AnyHashable(part)] = name
                return .string(name)
            }
        }
    }

    package func part<Part: SharedPart>(_ stated: JSONValue, at place: String = "") throws(RenderingError) -> Part {
        switch stated {
        case .string(let name): try part(named: name)
        default: try Part(stating: stated, by: self, at: place)
        }
    }

    private func part<Part: SharedPart>(named name: String) throws(RenderingError) -> Part {
        let place = DesignStep.inner(name, of: Part.section)
        let (cached, statement) = named.withLock { named in (named.read[Part.section]?[name], named.added[Part.section]?[name] ?? named.content?[Part.section]?[name]) }
        let resolved = try cached.value { () throws(RenderingError) -> any SharedPart in
            let active = reading.get()
            try RenderingError.require(!active.contains(place), .circular, at: place, stating: "\(place) reads itself")
            let value = try RenderingError.require(statement, or: .refused(.init(.unknown, at: place, stating: "\(Part.section) holds nothing named \(name)")))
            let part = try reading.withValue(active.union([place])) { Result { () throws(RenderingError) in try Part(stating: value, by: self, at: place) } }.mapError { $0.under(place) }.get()
            return named.withLock { named in
                let first = named.read[Part.section]?[name] ?? part
                named.read[Part.section, default: [:]][name] = first
                named.names[AnyHashable(part)] = named.names[AnyHashable(part)] ?? name
                return first
            }
        }
        return try RenderingError.require(resolved as? Part, or: .refused(.init(.unfit, at: place, stating: "\(place) holds another kind of part")))
    }

    func replacing(_ name: String, with next: String) throws(RenderingError) -> JSONValue {
        let pair = named.withLock { named -> (JSONValue, JSONValue, any SharedPart)? in
            let section = named.added.first { $0.value[next] != nil }?.key
            return section.flatMap { section in
                switch (named.replacements[next]?[name], named.added[section]?[next], named.content?[section]?[name], named.read[section]?[name]) {
                case (nil, let made?, let held?, let part?):
                    named.replacements[next, default: [:]][name] = made
                    return (made, held, part)
                default: return nil
                }
            }
        }
        switch pair {
        case (let made, let held, let part)?:
            let kept = try made.keeping(held, readAs: part.statement(by: self), by: self)
            named.withLock { $0.replacements[next, default: [:]][name] = kept }
        case nil: break
        }
        return .string(next)
    }

    func settled(_ written: JSONValue) throws(RenderingError) -> JSONValue {
        let (content, added, read, replacements) = named.withLock { named in (named.content ?? .null, named.added, named.read, named.replacements) }
        let sections = Set(read.keys).union(added.keys).union([Field.section])
        func listed(in value: JSONValue) -> [String: [String: JSONValue]] {
            Dictionary(uniqueKeysWithValues: sections.compactMap { section in value[section]?.entries.map { entries in (section, entries) } })
        }
        let existing = listed(in: written)
        let candidates = existing.merging(added) { held, made in held.merging(made) { original, _ in original } }
        let used = content.reachable(through: listed(in: content))
        let live = written.reachable(through: candidates) { section, name in !used.contains(name) && added[section]?[name] == nil }
        let entries = candidates.filter { section, parts in existing[section]?.isEmpty == false || !live.isDisjoint(with: parts.keys) }
        let occupied = entries.keys.filter { section in written[section] != nil && existing[section] == nil }.min()
        try occupied.map { section in RenderingError.refused(.init(.unfit, at: section, stating: "A shared part needs a named entry in \(section)")) }?.raise()
        let heirs = replacements.compactMap { next, candidates -> (String, String)? in
            let prior = candidates.keys.filter { !live.contains($0) }
            return live.contains(next) && prior.count == 1 ? prior.first.map { (next, $0) } : nil
        }
        let names = Dictionary(uniqueKeysWithValues: Dictionary(grouping: heirs, by: \.1).values.compactMap { group in group.count == 1 ? group.first : nil })
        let sectionsToKeep = try entries.compactMapKeyedValues { section, parts throws(RenderingError) -> JSONValue? in
            let kept = try parts.filter { name, _ in live.contains(name) }.map { name, value throws(RenderingError) -> (String, JSONValue) in
                let heir = names[name]
                try RenderingError.require(added[section]?[name].map { $0 == value } ?? true, .repeated, at: DesignStep.inner(name, of: section), stating: "Another part is named \(name)")
                return (heir ?? name, heir.flatMap { replacements[name]?[$0] } ?? value)
            }
            return kept.isEmpty ? nil : .object(Dictionary(uniqueKeysWithValues: kept))
        }
        let settled = JSONValue.object((written.entries ?? [:]).filter { section, _ in entries[section] == nil }.merging(sectionsToKeep) { _, value in value })
        return names.isEmpty ? settled : settled.replacing { _, text in names[text] ?? text }
    }

    static func unused(_ stem: String, among taken: some Collection<String>) -> String {
        taken.contains(stem) ? (2...).lazy.map { count in "\(stem)_\(count)" }.first { name in !taken.contains(name) } ?? stem : stem
    }

    // --- [PICTURES]

    package func stated(_ picture: FieldPicture) throws(RenderingError) -> JSONValue {
        try RenderingError.require(picture.page >= 0, .invalid, at: "page", stating: "The page must be a nonnegative index")
        _ = try RenderingError.catching(picture.region?.region(in: SIMD2(repeating: Int.max)), as: { (error: RenderingError) in error.under("region") })
        let source: JSONValue =
            switch picture.source {
            case .content: .object(["path": .string("")])
            case .made(let source as any PictureSource & Encodable): try tagged(source, by: "source")
            case .file, .texture, .image, .made: .object(["path": .string(try name(of: picture))])
            }
        let region = picture.region.map { region in JSONValue.array([region.origin.x, region.origin.y, region.size.width, region.size.height].map(JSONValue.stated)) }
        let inherited = source["source"] == nil ? source["path"]?.string.flatMap { path in held[path]?.page } ?? 0 : 0
        let page: JSONValue? = picture.page == 0 && inherited == 0 ? nil : .integer(Int128(picture.page))
        return source.stating(["content": picture.holds.stated, "page": page, "region": region])
    }

    private func name(of picture: FieldPicture) throws(RenderingError) -> String {
        try named.withLock { named throws(RenderingError) in
            switch picture.source {
            case .file(let url):
                let path = url.path(from: directory)
                let name = named.pictures[path].map { $0.source != picture.source } == true ? url.path(percentEncoded: false) : path
                try RenderingError.require(named.pictures[name].map { $0.source == picture.source } ?? true, .repeated, at: "path", stating: "Another picture is already held at \(name)")
                named.pictures[name] = named.pictures[name] ?? FieldPicture(.file(url), holds: .color, region: picture.region)
                return name
            default:
                try RenderingError.require(named.content != nil, .unfit, stating: "A picture in memory has no path. A Design holds it under a name")
                let name = named.pictures.compactMap { name, held in held == picture ? name : nil }.min() ?? Self.unused("picture", among: named.mentions.union(named.pictures.keys))
                named.pictures[name] = picture
                return name
            }
        }
    }

    package func picture(_ stated: JSONValue, at place: String = "") throws(RenderingError) -> FieldPicture {
        do throws(RenderingError) {
            let reference: JSONValue =
                switch stated {
                case .object(let entries): entries["source"] == nil ? entries["path"] ?? .string("") : .string("")
                default: stated
                }
            let path = try RenderingError.require(reference.string, or: .refused(.init(.malformed, at: "path", stating: "A picture path must be text")))
            let known = path.isEmpty ? nil : held[path]
            let source: FieldPicture.Source =
                try stated["source"].map { _ throws(RenderingError) -> FieldPicture.Source in .made(try untagged(stated, by: "source")) } ?? known?.source
                ?? (path.isEmpty ? .content : .file(URL(naming: path, relativeTo: directory)))
            let holds: field_picture_content = try choice("content", of: stated) ?? known?.holds ?? .color
            let page: Int? = stated["page"].map { value in value.whole(as: Int.self) ?? value.string.flatMap { Int($0) } } ?? (known?.page ?? 0)
            let index = try RenderingError.require(page.flatMap { $0 >= 0 ? $0 : nil }, or: .refused(.init(.invalid, at: "page", stating: "The page must be a nonnegative index")))
            let region = try stated["region"].map { value throws(RenderingError) in
                let entries = value.list ?? []
                let sides = entries.compactMap { coordinate -> CGFloat? in
                    let number = coordinate.string.flatMap { text in Double(text) == nil ? nil : Decimal(string: text) }.map(JSONValue.decimal) ?? coordinate
                    return number.whole(as: Int.self).flatMap { CGFloat(exactly: $0) }
                }
                try RenderingError.require(
                    entries.count == 4 && sides.count == entries.count, .malformed, at: "region", stating: "A picture region needs an integral origin and two integral dimensions")
                let region = CGRect(x: sides[0], y: sides[1], width: sides[2], height: sides[3])
                _ = try RenderingError.catching(region.region(in: SIMD2(repeating: Int.max)), as: { (error: RenderingError) in error.under("region") })
                return region
            }
            return FieldPicture(source, holds: holds, page: index, region: region)
        } catch { throw error.under(place) }
    }

    package func path(of url: URL) -> String { url.path(from: directory) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Field: Codable, SharedPart {
    package static var section: String { "fields" }

    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).part(JSONValue(from: decoder), at: DesignParts.path(for: decoder.codingPath)) }

    package init(stating stated: JSONValue, by parts: DesignParts, at place: String = "") throws(RenderingError) {
        switch parts.kind(of: stated, by: "stage") {
        case is any FieldDesign.Type:
            let design: any FieldDesign = try parts.untagged(stated, by: "stage")
            self.init(design)
        default: self.init(try parts.record(stated, at: place))
        }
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
        let edited = (self["variants"]?.entries ?? [:]).values.lazy.flatMap { variant in (variant["edits"]?.entries ?? [:]).keys }
        let steps = edited.flatMap { place in DesignStep.parsed(place) ?? [] }
        return Set(strings()).union(
            steps.compactMap { step in
                switch step {
                case .name(let name): name
                case .entry, .next: nil
                }
            })
    }

    fileprivate func reachable(through sections: [String: [String: Self]], keeping isRoot: (_ section: String, _ name: String) -> Bool = { _, _ in false }) -> Set<String> {
        let parts = sections.flatMap { section, parts in parts.map { name, value in (name: name, isRoot: isRoot(section, name), mentions: value.mentions) } }
        let inner = Dictionary(parts.map { part in (part.name, part.mentions) }) { one, other in one.union(other) }
        let roots: Set<String> = parts.isEmpty ? [] : Self.object((entries ?? [:]).filter { name, _ in sections[name] == nil }).mentions.union(parts.filter(\.isRoot).map(\.name))
        let levels = sequence(state: (pending: roots, seen: Set<String>())) { state -> Set<String>? in
            let level = state.pending
            state.seen.formUnion(level)
            state.pending = Set(level.flatMap { name in inner[name] ?? [] }).subtracting(state.seen)
            return level.isEmpty ? nil : level
        }
        return Set(levels.joined())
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
    fileprivate init(design error: CodingError, at place: String) {
        let path = DesignParts.path(for: error.codingPath ?? [], at: place)
        self =
            switch error.originalError {
            case let refused as Self: refused.under(place)
            case DecodingError.keyNotFound(let key, _): .refused(.init(.missing, at: path, stating: "\(key.stringValue) is not stated"))
            case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
                .refused(.init(.malformed, at: path, stating: context.debugDescription))
            case EncodingError.invalidValue(_, let context): .refused(.init(.unfit, at: path, stating: context.debugDescription))
            case let failure: .refused(.init(.malformed, at: path, stating: failure.localizedDescription))
            }
    }

    func under(_ place: String) -> Self {
        switch self {
        case .refused(let refusal): .refused(refusal.under(place))
        case .unmet(let requirement): .refused(.init(.unfit, at: place, stating: requirement.description))
        default: self
        }
    }
}

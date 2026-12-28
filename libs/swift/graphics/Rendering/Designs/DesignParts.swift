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

package final class DesignParts: Sendable {
    private struct Named {
        var catalog: DesignCatalog
        var pictures: [String: FieldPicture] = [:]
        var added: [String: [String: JSONValue]] = [:]
        var read: [String: any SharedPart] = [:]
        var names: [AnyHashable: String] = [:]
        var open: Set<String> = []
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
        (content[Field.section]?.entries ?? [:]).keys.sorted().forEach { name in _ = Result { () throws(RenderingError) -> Field in try part(.string(name)) } }
    }

    private init() {
        (content, directory, isShared, mentions) = (.null, nil, false, [])
        named = Mutex(Named(catalog: .fields))
    }

    package static func of(_ info: [CodingUserInfoKey: Any]) -> DesignParts { key.flatMap { key in info[key] as? DesignParts } ?? DesignParts() }

    package var added: [String: [String: JSONValue]] { named.withLock { named in named.added } }
    package var held: [String: FieldPicture] { named.withLock { named in named.pictures } }

    // --- [VALUES]

    private var catalog: DesignCatalog { named.withLock { named in named.catalog } }

    private var info: [CodingUserInfoKey: any Sendable] { Self.key.map { key -> [CodingUserInfoKey: any Sendable] in [key: self] } ?? [:] }

    package func encoded(_ value: some Encodable) throws(RenderingError) -> JSONValue {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        encoder.userInfo = info
        return try RenderingError.designing(String(describing: type(of: value))) { try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value)) }
    }

    func encoded(_ value: some Encodable, at place: String) throws(RenderingError) -> JSONValue {
        let steps = DesignStep.steps(to: place)
        switch value {
        case let field as Field where steps.count != 2 || steps.first != .name(Field.section): return try stated(field)
        case let value: return try encoded(value)
        }
    }

    package func decoded<Value: Decodable>(_: Value.Type = Value.self, from stated: JSONValue, at place: String) throws(RenderingError) -> Value {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        decoder.userInfo = info
        return try RenderingError.designing(place) { try decoder.decode(Value.self, from: JSONEncoder().encode(stated)) }
    }

    package func choice<Choice: NativeChoice>(_ name: String, of stated: JSONValue) throws(RenderingError) -> Choice? {
        try stated[name].map { value throws(RenderingError) in try Choice(stated: value) }
    }

    package func opened<File>(_ path: String, as _: File.Type = File.self) throws(RenderingError) -> File {
        switch try catalog.file(at: URL(naming: path, relativeTo: directory)) as? File {
        case let file?: return file
        case nil: throw .refused(.init(.absent, at: path, stating: "\(path) is not open, so nothing reads it"))
        }
    }

    // --- [KINDS]

    package func know(_ catalog: DesignCatalog) { named.withLock { named in named.catalog += catalog } }

    package func kind(of stated: JSONValue, by key: String) -> Any.Type? { catalog[stated[key]?.text ?? ""] ?? stated["swift"].flatMap { type in _typeByName(type.text) } }

    package func tagged(_ value: some Encodable, by key: String) throws(RenderingError) -> JSONValue {
        let tag = catalog.tag(of: type(of: value))
        let stated = try encoded(value)
        return (stated.entries == nil ? .object(["_0": stated]) : stated).stating([key: .string(tag.name), "swift": tag.type.map(JSONValue.string)])
    }

    package func untagged<Kind>(_ stated: JSONValue, by key: String, as _: Kind.Type = Kind.self) throws(RenderingError) -> Kind {
        let name = stated[key]?.text ?? "nothing"
        func made<Value: Decodable>(_ type: Value.Type) throws(RenderingError) -> any Decodable {
            try decoded(type, from: stated["_0"] ?? .object((stated.entries ?? [:]).filter { name, _ in name != key && name != "swift" }), at: name)
        }
        switch try (kind(of: stated, by: key) as? any Decodable.Type).map({ type throws(RenderingError) in try made(type) }) as? Kind {
        case let value?: return value
        case nil: throw .refused(.init(.unknown, at: name, stating: "This build knows no \(key) named \(name)"))
        }
    }

    package func record(_ stated: JSONValue, as expected: Any.Type? = nil) throws(RenderingError) -> AuthoredRecord {
        switch (kind(of: stated, by: "stage") as? any ListedRecord.Type, expected) {
        case (let record?, let expected?) where record != expected: throw .refused(.init(.unfit, at: stated["stage"]?.text, stating: "This part takes a \(expected), but the design gives a \(record)"))
        case (let record?, _): return try AuthoredRecord(stated.entries ?? [:], as: record, by: self)
        case (nil, _): throw .refused(.init(.unknown, at: stated["stage"]?.text, stating: "\(stated["stage"]?.text ?? "Nothing") names no record this build knows"))
        }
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
        let name = stated.entries == nil ? stated.text : nil
        let place = "\(Part.section).\(name ?? "")"
        let (known, added, isOpen) = named.withLock { named in (named.read[place] as? Part, named.added[Part.section]?[name ?? ""], name != nil && !named.open.insert(place).inserted) }
        defer { named.withLock { named in named.open = isOpen ? named.open : named.open.subtracting([place]) } }
        switch (name, known, added ?? content[Part.section]?[name ?? ""]) {
        case (nil, _, _): return try Part(stating: stated, by: self)
        case (_, let part?, _): return part
        case (_, nil, _) where isOpen: throw .refused(.init(.circular, at: place, stating: "\(place) reads itself"))
        case (_, nil, nil): throw .refused(.init(.unknown, at: place, stating: "The \(Part.section) of this design hold nothing named \(name ?? "")"))
        case (let name?, nil, let statement?):
            let part = try Part(stating: statement, by: self)
            named.withLock { named in (named.read[place], named.names[AnyHashable(part)]) = (part, named.names[AnyHashable(part)] ?? name) }
            return part
        }
    }

    func settled(_ written: JSONValue) -> JSONValue {
        let added = added.filter { _, statements in !statements.isEmpty }
        let whole = added.reduce(written) { whole, section in whole.stating([section.key: .object(section.value.merging(whole[section.key]?.entries ?? [:]) { _, held in held })]) }
        let read = named.withLock { named in named.read.keys.map { place in String(place.prefix { letter in letter != "." }) } }
        return swept(whole, in: Set(read).union(added.keys).union([Field.section]).sorted(), adding: added)
    }

    private func swept(_ whole: JSONValue, in sections: [String], adding added: [String: [String: JSONValue]]) -> JSONValue {
        func stem(_ name: String) -> String { name.replacing(/_\d+$/, with: "") }
        let mentioned = whole.mentions
        let named: [(section: String, name: String)] = sections.flatMap { section in (whole[section]?.entries ?? [:]).keys.sorted().map { name in (section: section, name: name) } }
        let left = named.first { part in !mentioned.contains(part.name) && (mentions.contains(part.name) || added[part.section]?[part.name] != nil) }
        switch left {
        case nil: return whole
        case (let section, let name)?:
            var entries = whole[section]?.entries ?? [:]
            let held = entries.removeValue(forKey: name)
            let alike = (added[section] ?? [:]).keys.sorted().first { other in entries[other] != nil && stem(other) == stem(name) }
            let heir = mentions.contains(name) ? alike : nil
            entries[name] = heir.flatMap { heir in entries.removeValue(forKey: heir) }.map { made -> JSONValue in
                let read = held.flatMap { held in restated("\(section).\(name)").map { read in made.keeping(held, readAs: read) } }
                return read ?? made
            }
            let others = (whole.entries ?? [:]).filter { key, _ in key != section }
            let changed = JSONValue.object(others).stating([section: entries.isEmpty ? nil : .object(entries)])
            return swept(changed.replacing { _, text in text == heir ? name : text }, in: sections, adding: added)
        }
    }

    private func restated(_ place: String) -> JSONValue? {
        let part = named.withLock { named in named.read[place] }
        return part.flatMap { part in try? part.statement(by: self) }
    }

    private static func unused(_ stem: String, among taken: Set<String>) -> String {
        taken.contains(stem) ? (2...).lazy.map { count in "\(stem)_\(count)" }.first { name in !taken.contains(name) } ?? stem : stem
    }

    // --- [PICTURES]

    package func stated(_ picture: FieldPicture) throws(RenderingError) -> JSONValue {
        let source: JSONValue =
            switch picture.source {
            case .content: .object(["path": .string("")])
            case .file(let url): .object(["path": .string(url.path(from: directory))])
            case .made(let source as any PictureSource & Encodable): try tagged(source, by: "source")
            case .texture, .image, .made: .object(["path": .string(try name(of: picture))])
            }
        let region = picture.region.map { region in JSONValue.array([region.minX, region.minY, region.width, region.height].map { number in .stated(Double(number)) }) }
        return source.stating(["content": picture.holds.stated, "page": picture.page == 0 ? nil : .stated(Double(picture.page)), "region": region])
    }

    private func name(of picture: FieldPicture) throws(RenderingError) -> String {
        try RenderingError.require(isShared, .unfit, stating: "A picture in memory has no path. A Design holds it under a name")
        return named.withLock { named in
            let name = named.pictures.first { _, held in held.source == picture.source }?.key ?? Self.unused("picture", among: Set(named.pictures.keys))
            named.pictures[name] = picture
            return name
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
        picture.page = stated["page"]?.stated.flatMap { value in Int(exactly: value) } ?? known?.page ?? 0
        let region = stated["region"]?.list?.compactMap(\.stated) ?? []
        picture.region = region.count == 4 ? CGRect(x: region[0], y: region[1], width: region[2], height: region[3]) : nil
        return picture
    }

    package func path(of url: URL) -> String { url.path(from: directory) }
}

extension SharedPart {
    package init(stating stated: JSONValue, by parts: DesignParts) throws(RenderingError) { self = try parts.decoded(Self.self, from: stated, at: Self.section) }

    package func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue { try parts.encoded(self) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Field: Codable, SharedPart {
    package static var section: String { "fields" }

    package var stem: String {
        let files = record.pictures.lazy.compactMap { picture -> String? in
            switch picture.source {
            case .file(let url): url.deletingPathExtension().lastPathComponent
            case .content, .texture, .image, .made: nil
            }
        }
        return files.first?.replacing(/[.\[\]]/, with: "_") ?? record.name.split(separator: "_", maxSplits: 1).last.map { stem in String(stem) } ?? record.name
    }

    package init(stating stated: JSONValue, by parts: DesignParts) throws(RenderingError) {
        func made(_ design: any FieldDesign) -> Self { Self(design) }
        let isDesign = parts.kind(of: stated, by: "stage") is any FieldDesign.Type
        self = try isDesign ? made(parts.untagged(stated, by: "stage")) : Self(parts.record(stated))
    }

    package func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue {
        switch design {
        case let design as any FieldDesign & Encodable: return try parts.tagged(design, by: "stage")
        case let design?: throw .refused(.init(.unfit, at: String(describing: type(of: design)), stating: "A design can state a field made for an extent once its type is Codable"))
        case nil: return .object(try record.stated(by: parts)).stating(["stage": .string(record.name)])
        }
    }

    public init(from decoder: any Decoder) throws(any Error) { self = try DesignParts.of(decoder.userInfo).part(JSONValue(from: decoder)) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        try (encoder.codingPath.isEmpty ? statement(by: parts) : parts.stated(self)).encode(to: encoder)
    }
}

extension JSONValue {
    var mentions: Set<String> {
        leaves().reduce(into: []) { (held: inout Set<String>, leaf: (place: String, value: JSONValue)) in
            let steps: [Substring] = leaf.place.hasPrefix("variants.") ? leaf.place.split { (letter: Character) in ".[]".contains(letter) } : []
            held.formUnion(steps.map { (step: Substring) in String(step) })
            leaf.value.string.map { (text: String) in _ = held.insert(text) }
        }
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
    fileprivate static func designing<Value>(_ place: String, _ work: () throws(any Error) -> Value) throws(Self) -> Value { do { return try work() } catch { throw Self(design: error, at: place) } }

    private init(design error: any Error, at place: String) {
        func path(_ keys: [any CodingKey]) -> String { keys.reduce(place) { path, key in key.intValue.map { index in "\(path)[\(index)]" } ?? DesignStep.inner(key.stringValue, of: path) } }
        self =
            switch error {
            case let refused as Self: refused
            case DecodingError.keyNotFound(let key, let context): .refused(.init(.missing, at: path(context.codingPath + [key]), stating: "\(key.stringValue) is not stated"))
            case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
                .refused(.init(.malformed, at: path(context.codingPath), stating: context.debugDescription))
            case EncodingError.invalidValue(_, let context): .refused(.init(.unfit, at: path(context.codingPath), stating: context.debugDescription))
            default: .refused(.init(.malformed, at: place, stating: error.localizedDescription))
            }
    }
}

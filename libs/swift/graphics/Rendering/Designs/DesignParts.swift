internal import CoreGraphics
package import Encoding
package import Foundation
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class DesignParts: Sendable {
    private struct Section {
        var added: [String: JSONValue] = [:]
        var names: [AnyHashable: String] = [:]
        var read: [String: any SharedPart] = [:]
    }

    private struct Shared {
        var catalog: DesignCatalog = .fields
        var sections: [String: Section] = [:]
        var open: Set<String> = []
        var held: [String: FieldPicture] = [:]
    }

    private static let key = CodingUserInfoKey(rawValue: "design")

    private let content: JSONValue
    private let directory: URL?
    private let isShared: Bool
    private let shared: Mutex<Shared>

    package init(knowing catalog: DesignCatalog = .fields, relativeTo directory: URL?, within content: JSONValue, holding held: [String: FieldPicture]) {
        (self.content, self.directory, isShared) = (content, directory, true)
        shared = Mutex(Shared(catalog: catalog + .fields, sections: [Field.section: Section()], held: held))
        (content[Field.section]?.entries ?? [:]).keys.sorted().forEach { name in _ = Result { () throws(RenderingError) in try field(.string(name)) } }
    }

    private init() {
        (content, directory, isShared) = (.null, nil, false)
        shared = Mutex(Shared())
    }

    package static func of(_ info: [CodingUserInfoKey: Any]) -> DesignParts { key.flatMap { key in info[key] as? DesignParts } ?? DesignParts() }

    package var added: [String: [String: JSONValue]] { shared.withLock { shared in shared.sections.mapValues(\.added) } }
    package var held: [String: FieldPicture] { shared.withLock { shared in shared.held } }

    private var info: [CodingUserInfoKey: any Sendable] {
        switch Self.key {
        case let key?: [key: self]
        case nil: [:]
        }
    }

    // --- [VALUES]

    package func encoded(_ value: some Encodable) throws(RenderingError) -> JSONValue {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        encoder.userInfo = info
        return try RenderingError.designing(String(describing: type(of: value))) { try JSONDecoder().decode(JSONValue.self, from: encoder.encode(value)) }
    }

    package func decoded<Value: Decodable>(_: Value.Type = Value.self, from stated: JSONValue, at place: String) throws(RenderingError) -> Value {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        decoder.userInfo = info
        return try RenderingError.designing(place) { try decoder.decode(Value.self, from: JSONEncoder().encode(stated)) }
    }

    // --- [KINDS]

    private var catalog: DesignCatalog { shared.withLock { shared in shared.catalog } }

    package func know(_ catalog: DesignCatalog) { shared.withLock { shared in shared.catalog = shared.catalog + catalog } }

    package func kind(of stated: [String: JSONValue], by key: String) -> Any.Type? {
        catalog[stated[key]?.text ?? ""] ?? stated["swift"].flatMap { type in _typeByName(type.text) }
    }

    package func tagged(_ value: some Encodable, by key: String) throws(RenderingError) -> [String: JSONValue] {
        let own = type(of: value)
        let tag = catalog.name(of: own).map { name in (name: name, type: String?.none) } ?? DesignCatalog.tag(of: own)
        let kind: [String: JSONValue] = [key: .string(tag.name), "swift": tag.type.map(JSONValue.string)].compactMapValues(\.self)
        let stated = try encoded(value)
        return (stated.entries ?? ["_0": stated]).merging(kind) { _, kind in kind }
    }

    package static func untagged(_ stated: [String: JSONValue], by key: String) -> JSONValue { stated["_0"] ?? .object(stated.filter { name, _ in name != key && name != "swift" }) }

    // --- [SHARED]

    package func stated<Part: SharedPart>(_ part: Part) throws(RenderingError) -> JSONValue {
        switch (shared.withLock { shared in shared.sections[Part.section]?.names[AnyHashable(part)] }, isShared) {
        case (let name?, _): return .string(name)
        case (nil, false): return try part.statement(by: self)
        case (nil, true):
            let statement = try part.statement(by: self)
            return .string(shared.withLock { shared in name(statement, of: part, in: &shared) })
        }
    }

    private func name<Part: SharedPart>(_ statement: JSONValue, of part: Part, in shared: inout Shared) -> String {
        var section = shared.sections[Part.section] ?? Section()
        let entries = (content[Part.section]?.entries ?? [:]).merging(section.added) { _, added in added }
        let same = entries.filter { _, held in held == statement }.keys.min()
        let name = same ?? Self.unused(part.stem, among: content.mentions.union(entries.keys))
        section.added[name] = same == nil ? statement : section.added[name]
        section.names[AnyHashable(part)] = name
        shared.sections[Part.section] = section
        return name
    }

    package func part<Part: SharedPart>(_ stated: JSONValue) throws(RenderingError) -> Part {
        switch stated {
        case .string(let name): return try part(named: name)
        case .null, .bool, .integer, .unsignedInteger, .number, .array, .object: return try Part(stating: stated, by: self)
        }
    }

    private func part<Part: SharedPart>(named name: String) throws(RenderingError) -> Part {
        let place = "\(Part.section).\(name)"
        let (known, added, isOpen) = shared.withLock { shared in
            (shared.sections[Part.section]?.read[name] as? Part, shared.sections[Part.section]?.added[name], !shared.open.insert(place).inserted)
        }
        defer { shared.withLock { shared in shared.open = isOpen ? shared.open : shared.open.subtracting([place]) } }
        switch (known, added ?? content[Part.section]?[name], isOpen) {
        case (let part?, _, _): return part
        case (nil, _, true): throw .refused(.init(.circular, at: place, stating: "\(place) reads itself"))
        case (nil, nil, _): throw .refused(.init(.unknown, at: place, stating: "The \(Part.section) of this design hold nothing named \(name)"))
        case (nil, let statement?, false):
            let part = try Part(stating: statement, by: self)
            shared.withLock { shared in
                var section = shared.sections[Part.section] ?? Section()
                (section.read[name], section.names[AnyHashable(part)]) = (part, section.names[AnyHashable(part)] ?? name)
                shared.sections[Part.section] = section
            }
            return part
        }
    }

    func restated(_ name: String, in section: String) -> JSONValue? {
        let part = shared.withLock { shared in shared.sections[section]?.read[name] }
        return part.flatMap { part in try? part.statement(by: self) }
    }

    func releasing(_ stated: JSONValue) -> JSONValue {
        switch stated {
        case .string(let name):
            let read = restated(name, in: Field.section)
            return shared.withLock { shared in
                var section = shared.sections[Field.section] ?? Section()
                let statement = section.added[name] ?? read ?? content[Field.section]?[name] ?? stated
                section.added[name] = nil
                section.names = section.names.filter { _, known in known != name }
                shared.sections[Field.section] = section
                return statement
            }
        case .null, .bool, .integer, .unsignedInteger, .number, .array, .object: return stated
        }
    }

    // --- [FIELDS]

    package func field(_ stated: JSONValue) throws(RenderingError) -> Field { try part(stated) }

    package func record(_ stated: [String: JSONValue]) throws(RenderingError) -> AuthoredRecord {
        switch kind(of: stated, by: "stage") {
        case let record as any ListedRecord.Type: return try AuthoredRecord(stated.filter { name, _ in name != "stage" }, as: record, by: self)
        case .some, nil: throw .refused(.init(.unknown, at: stated["stage"]?.text, stating: "\(stated["stage"]?.text ?? "Nothing") names no record this build knows"))
        }
    }

    // --- [PICTURES]

    package func stated(_ picture: FieldPicture) throws(RenderingError) -> JSONValue {
        let region = picture.region.map { region in JSONValue.array([region.minX, region.minY, region.width, region.height].map { number in .stated(Double(number)) }) }
        let source: [String: JSONValue] =
            switch picture.source {
            case .content: ["path": .string("")]
            case .file(let url): ["path": .string(path(of: url))]
            case .made(let source as any PictureSource & Encodable): try tagged(source, by: "source")
            case .texture, .image, .made: ["path": .string(try held(picture))]
            }
        return .object(source.merging(["content": picture.holds.stated, "region": region].compactMapValues(\.self)) { source, _ in source })
    }

    package func path(of url: URL) -> String {
        let (parts, home) = (url.standardizedFileURL.pathComponents, directory?.standardizedFileURL.pathComponents ?? [])
        let shared = zip(parts, home).prefix { one, other in one == other }.count
        return shared > 1 ? (Array(repeating: "..", count: home.count - shared) + parts.dropFirst(shared)).joined(separator: "/") : url.path(percentEncoded: false)
    }

    private func held(_ picture: FieldPicture) throws(RenderingError) -> String {
        switch isShared {
        case false: throw .refused(.init(.unfit, stating: "A picture in memory has no path. A Design holds it under a name"))
        case true:
            shared.withLock { shared in
                let known = shared.held.first { _, held in held.source == picture.source }?.key
                let name = known ?? Self.unused("picture", among: Set(shared.held.keys))
                shared.held[name] = picture
                return name
            }
        }
    }

    package func picture(_ stated: JSONValue) throws(RenderingError) -> FieldPicture {
        let entries = stated.entries ?? ["path": stated]
        let path = entries["path"]?.text ?? ""
        let known = held[path]
        func made<Source: PictureSource & Decodable>(_: Source.Type) throws(RenderingError) -> FieldPicture.Source { .made(try decoded(Source.self, from: Self.untagged(entries, by: "source"), at: path)) }
        let source: FieldPicture.Source =
            switch (known, entries["source"], kind(of: entries, by: "source")) {
            case (let held?, _, _): held.source
            case (nil, nil, _): path.isEmpty ? .content : .file(URL(naming: path, relativeTo: directory))
            case (nil, .some, let source as any (PictureSource & Decodable).Type): try made(source)
            case (nil, let name?, _): throw .refused(.init(.unknown, at: name.text, stating: "\(name.text) names no source of pictures this build knows"))
            }
        var picture = FieldPicture(source, holds: try choice("content", of: entries) ?? known?.holds ?? .color)
        let region = entries["region"]?.list?.compactMap(\.stated) ?? []
        picture.region = region.count == 4 ? CGRect(x: region[0], y: region[1], width: region[2], height: region[3]) : nil
        return picture
    }

    // --- [FILES]

    package func opened<File>(_ path: String, as _: File.Type = File.self) throws(RenderingError) -> File {
        switch try catalog.file(at: URL(naming: path, relativeTo: directory)) as? File {
        case let file?: return file
        case nil: throw .refused(.init(.absent, at: path, stating: "\(path) is not open, so nothing reads it"))
        }
    }

    // --- [NAMES]

    package func choice<Choice: NativeChoice>(_ name: String, of stated: [String: JSONValue]) throws(RenderingError) -> Choice? { try stated[name].map { value throws(RenderingError) in try Choice(stated: value) } }

    private static func unused(_ stem: String, among taken: Set<String>) -> String { taken.contains(stem) ? (2...).lazy.map { count in "\(stem)_\(count)" }.first { name in !taken.contains(name) } ?? stem : stem }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL { internal init(naming path: String, relativeTo directory: URL?) { self = URL(filePath: path, directoryHint: .notDirectory, relativeTo: directory).standardizedFileURL } }

extension Field: SharedPart {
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
        func made<Design: FieldDesign & Decodable>(_: Design.Type, from entries: [String: JSONValue]) throws(RenderingError) -> Self {
            Self(try parts.decoded(Design.self, from: DesignParts.untagged(entries, by: "stage"), at: entries["stage"]?.text ?? ""))
        }
        switch (stated.entries, parts.kind(of: stated.entries ?? [:], by: "stage")) {
        case (nil, _): throw .refused(.init(.malformed, stating: "\(stated.text) is no field, which goes by its name or states its stage"))
        case (let entries?, let design as any (FieldDesign & Decodable).Type): self = try made(design, from: entries)
        case (let entries?, _): self = Self(try parts.record(entries))
        }
    }

    package func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue {
        switch design {
        case let design as any FieldDesign & Encodable: return .object(try parts.tagged(design, by: "stage"))
        case let design?: throw .refused(.init(.unfit, at: String(describing: type(of: design)), stating: "A design can state a field made for an extent once its type is Codable"))
        case nil: return .object(try record.stated(by: parts).merging(["stage": .string(record.name)]) { _, stage in stage })
        }
    }
}

extension RenderingError {
    fileprivate static func designing<Value>(_ place: String, _ work: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try work() } catch { throw Self(design: error, at: place) }
    }

    private init(design error: any Error, at place: String) {
        func path(_ keys: [any CodingKey]) -> String { keys.reduce(place) { path, key in key.intValue.map { index in "\(path)[\(index)]" } ?? DesignPlace.inner(key.stringValue, of: path) } }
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

package import Encoding
package import Foundation
internal import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class DesignParts: Sendable {
    private struct Shared {
        var catalog: DesignCatalog = .fields
        var fields: [String: JSONValue] = [:]
        var names: [Field: String] = [:]
        var read: [String: Field] = [:]
        var open: Set<String> = []
        var held: [String: FieldPicture] = [:]
    }

    private static let key = CodingUserInfoKey(rawValue: "design")

    private let directory: URL?
    private let isShared: Bool
    private let shared: Mutex<Shared>

    init(knowing catalog: DesignCatalog, relativeTo directory: URL?, fields: [String: JSONValue], holding held: [String: FieldPicture]) {
        (self.directory, isShared) = (directory, true)
        shared = Mutex(Shared(catalog: catalog + .fields, fields: fields, held: held))
        fields.keys.sorted().forEach { name in
            switch Result(catching: { () throws(RenderingError) in try field(.string(name)) }) {
            case .success(let field): shared.withLock { shared in shared.names[field] = shared.names[field] ?? name }
            case .failure: ()
            }
        }
    }

    private init() {
        (directory, isShared) = (nil, false)
        shared = Mutex(Shared())
    }

    package static func of(_ info: [CodingUserInfoKey: Any]) -> DesignParts { key.flatMap { key in info[key] as? DesignParts } ?? DesignParts() }

    var fields: [String: JSONValue] { shared.withLock { shared in shared.fields } }
    var held: [String: FieldPicture] { shared.withLock { shared in shared.held } }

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

    // --- [FIELDS]

    package func stated(_ field: Field) throws(RenderingError) -> JSONValue {
        switch (shared.withLock { shared in shared.names[field] }, isShared) {
        case (let name?, _): return .string(name)
        case (nil, false): return .object(try statement(of: field))
        case (nil, true):
            let statement = try statement(of: field)
            return .string(
                shared.withLock { shared in
                    let name = Self.unused(field.stem, among: Set(shared.fields.keys))
                    (shared.names[field], shared.fields[name]) = (name, .object(statement))
                    return name
                })
        }
    }

    func releasing(_ stated: JSONValue) -> JSONValue {
        switch stated {
        case .string(let name):
            return shared.withLock { shared in
                let statement = shared.fields[name] ?? stated
                shared.fields[name] = nil
                shared.names = shared.names.filter { _, known in known != name }
                return statement
            }
        case .null, .bool, .integer, .unsignedInteger, .number, .array, .object: return stated
        }
    }

    private func statement(of field: Field) throws(RenderingError) -> [String: JSONValue] {
        switch field.design {
        case let design as any FieldDesign & Encodable: return try tagged(design, by: "stage")
        case let design?: throw .refused(.init(.unfit, at: String(describing: type(of: design)), stating: "A design can state a field made for an extent once its type is Codable"))
        case nil: return try field.record.stated(by: self).merging(["stage": .string(field.record.name)]) { _, stage in stage }
        }
    }

    package func field(_ stated: JSONValue) throws(RenderingError) -> Field {
        switch stated {
        case .object(let entries): return try field(entries)
        case .string(let name):
            let (known, statement, isOpen) = shared.withLock { shared in (shared.read[name], shared.fields[name]?.entries, !shared.open.insert(name).inserted) }
            defer { shared.withLock { shared in shared.open = isOpen ? shared.open : shared.open.subtracting([name]) } }
            switch (known, statement, isOpen) {
            case (let field?, _, _): return field
            case (nil, _, true): throw .refused(.init(.circular, at: "fields.\(name)", stating: "The field \(name) reads itself"))
            case (nil, nil, _): throw .refused(.init(.unknown, at: "fields.\(name)", stating: "No field of this design is named \(name)"))
            case (nil, let statement?, false):
                let field = try field(statement)
                shared.withLock { shared in shared.read[name] = field }
                return field
            }
        case .null, .bool, .integer, .unsignedInteger, .number, .array: throw .refused(.init(.malformed, stating: "\(stated.text) is no field, which goes by its name or states its stage"))
        }
    }

    package func record(_ stated: [String: JSONValue]) throws(RenderingError) -> AuthoredRecord {
        switch kind(of: stated, by: "stage") {
        case let record as any ListedRecord.Type: return try AuthoredRecord(stated.filter { name, _ in name != "stage" }, as: record, by: self)
        case .some, nil: throw .refused(.init(.unknown, at: stated["stage"]?.text, stating: "\(stated["stage"]?.text ?? "Nothing") names no record this build knows"))
        }
    }

    private func field(_ stated: [String: JSONValue]) throws(RenderingError) -> Field {
        func made<Design: FieldDesign & Decodable>(_: Design.Type) throws(RenderingError) -> Field { Field(try decoded(Design.self, from: Self.untagged(stated, by: "stage"), at: stated["stage"]?.text ?? "")) }
        switch kind(of: stated, by: "stage") {
        case let design as any (FieldDesign & Decodable).Type: return try made(design)
        case .some, nil: return Field(try record(stated))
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

extension Field {
    fileprivate var stem: String {
        let files = record.pictures.lazy.compactMap { picture -> String? in
            switch picture.source {
            case .file(let url): url.deletingPathExtension().lastPathComponent
            case .content, .texture, .image, .made: nil
            }
        }
        return files.first?.replacing(/[.\[\]]/, with: "_") ?? record.name.split(separator: "_", maxSplits: 1).last.map { stem in String(stem) } ?? record.name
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

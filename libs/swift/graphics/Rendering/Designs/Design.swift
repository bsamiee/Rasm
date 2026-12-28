public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct Design: Equatable, Sendable {
    public struct Edit: Sendable {
        fileprivate enum Change: Sendable {
            case value(any Encodable & Sendable)
            case copy(String)
            case move(String)
            case remove
        }

        fileprivate let place: String
        fileprivate let change: Change
    }

    public struct Picture: Hashable, Sendable {
        public let place: String
        public let path: String
        public let picture: FieldPicture
    }

    public let content: JSONValue
    public let directory: URL?
    public let held: [String: FieldPicture]

    private init(_ content: JSONValue, relativeTo directory: URL?, holding held: [String: FieldPicture]) { (self.content, self.directory, self.held) = (content, directory, held) }

    public init(_ value: some Encodable, knowing catalog: DesignCatalog = [:], relativeTo directory: URL? = nil) throws(RenderingError) {
        let blank = Self(.object([:]), relativeTo: directory, holding: [:])
        self = try blank.gathering(blank.parts(knowing: catalog)) { parts throws(RenderingError) in
            let stated = try parts.encoded(value)
            switch stated.entries {
            case .some: return stated
            case nil: throw .refused(.init(.malformed, stating: "A design states its parts by name, and \(String(describing: type(of: value))) has none"))
            }
        }
    }

    public init(_ text: String, relativeTo directory: URL? = nil, holding held: [String: FieldPicture] = [:]) throws(RenderingError) {
        let read = Result { () throws(any Error) in try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
        switch read {
        case .success(let content) where content.entries != nil: self.init(content, relativeTo: directory, holding: held)
        case .success: throw .refused(.init(.malformed, stating: "A design is one JSON object"))
        case .failure(let error): throw .refused(.init(.malformed, stating: "The design is no JSON: \(error)"))
        }
    }

    public init(contentsOf url: URL) throws(RenderingError) {
        let text = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a design") }, { () throws(any Error) in try String(contentsOf: url, encoding: .utf8) })
        try self.init(text, relativeTo: url.deletingLastPathComponent())
    }

    public var text: String {
        let encoder = JSONEncoder(outputFormatting: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return (try? encoder.encode(content)).map { data in String(decoding: data, as: UTF8.self) } ?? "{}"
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

extension Design {
    private func parts(knowing catalog: DesignCatalog) -> DesignParts { DesignParts(knowing: catalog, relativeTo: directory, within: content, holding: held) }

    private func gathering(_ parts: DesignParts, _ write: (DesignParts) throws(RenderingError) -> JSONValue) throws(RenderingError) -> Self {
        let written = try write(parts)
        let whole: JSONValue = parts.added.reduce(written) { whole, added -> JSONValue in
            let entries: [String: JSONValue] = whole[added.key]?.entries ?? [:]
            return whole.stating(added.key, entries.merging(added.value) { held, _ in held })
        }
        let settled = whole.settled(since: content, by: parts)
        let named = settled.mentions
        return Self(settled, relativeTo: directory, holding: parts.held.filter { name, _ in named.contains(name) })
    }

    private func encoded(_ value: some Encodable, at place: String, by parts: DesignParts) throws(RenderingError) -> JSONValue {
        let steps = DesignPlace(place).steps
        let stated = try parts.encoded(value)
        return steps.count == 2 && steps.first == .name(Field.section) ? parts.releasing(stated) : stated
    }

    public func value<Value: Decodable>(_ type: Value.Type = Value.self, at place: String = "", knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Value {
        try parts(knowing: catalog).decoded(type, from: stated(at: place), at: place)
    }

    public func setting<Value: Codable>(_ place: String = "", to value: Value, knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self {
        try requireOpen(place)
        return try gathering(parts(knowing: catalog)) { parts throws(RenderingError) in
            let earlier = content.value(at: DesignPlace(place).steps[...])
            let read = earlier.flatMap { earlier in try? encoded(parts.decoded(Value.self, from: earlier, at: place), at: place, by: parts) }
            let made = try encoded(value, at: place, by: parts)
            let kept = earlier.flatMap { earlier in read.map { read in made.keeping(earlier, readAs: read) } } ?? made
            return try writing(kept, at: place, in: content)
        }
    }

    private func stated(at place: String) throws(RenderingError) -> JSONValue {
        switch content.value(at: DesignPlace(place).steps[...]) {
        case let stated?: return stated
        case nil: throw .refused(.init(.absent, at: place, stating: "The design states nothing at \(place)"))
        }
    }

    private func writing(_ value: JSONValue?, at place: String, in content: JSONValue) throws(RenderingError) -> JSONValue {
        try Result { () throws(DesignPlace.Absent) in try content.setting(value, at: DesignPlace(place).steps[...]) ?? .object([:]) }.mapError { absent in
            RenderingError.refused(.init(.absent, at: place, stating: "The design has no \(absent.name) to write at \(place)"))
        }.get()
    }

    private func requireOpen(_ place: String) throws(RenderingError) {
        let steps = DesignPlace(place).steps
        switch (steps.first, steps.dropFirst().first, steps.dropFirst(2).first) {
        case (.name("variants")?, .name(let name)?, let part) where part != .name("approved") && content["variants"]?[name]?["approved"] == .bool(true):
            throw .refused(.init(.approved, at: place, stating: "The variant \(name) is approved, and takes no edit until that is cleared"))
        default: ()
        }
    }
}

// --- [EDITS]

extension Design.Edit {
    public static func write(_ place: String, _ value: some Encodable & Sendable) -> Self { Self(place: place, change: .value(value)) }

    public static func copy(_ source: String, to place: String) -> Self { Self(place: place, change: .copy(source)) }

    public static func move(_ source: String, to place: String) -> Self { Self(place: place, change: .move(source)) }

    public static func remove(_ place: String) -> Self { Self(place: place, change: .remove) }
}

extension Design {
    public func applying(_ edits: Edit..., knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self { try applying(edits, knowing: catalog) }

    public func applying(_ edits: [Edit], knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self {
        switch edits.first {
        case nil: return self
        case let edit?: return try applied(edit, knowing: catalog).applying(Array(edits.dropFirst()), knowing: catalog)
        }
    }

    private func applied(_ edit: Edit, knowing catalog: DesignCatalog) throws(RenderingError) -> Self {
        try requireOpen(edit.place)
        return try gathering(parts(knowing: catalog)) { parts throws(RenderingError) in
            switch edit.change {
            case .value(let value): return try writing(encoded(value, at: edit.place, by: parts), at: edit.place, in: content)
            case .copy(let source): return try writing(stated(at: source), at: edit.place, in: content)
            case .move(let source): return try writing(stated(at: source), at: edit.place, in: writing(nil, at: source, in: content))
            case .remove: return try writing(nil, at: edit.place, in: content)
            }
        }
    }

    public func changes(from earlier: Self) -> [String: JSONValue] { content.changes(from: earlier.content) }
}

// --- [VARIANTS]

extension Design {
    public var variants: [String] { (content["variants"]?.entries ?? [:]).keys.sorted() }

    public func keeping(_ changed: Self, asVariant name: String) throws(RenderingError) -> Self {
        let edits = changed.changes(from: self).filter { place, _ in !place.hasPrefix("variants") }
        let variants = (content["variants"]?.entries ?? [:]).merging([name: .object(["edits": .object(edits)])]) { _, variant in variant }
        try requireOpen("variants.\(name)")
        return Self(content.stating("variants", variants), relativeTo: directory, holding: held.merging(changed.held) { held, _ in held })
    }

    public func showing(variant name: String) throws(RenderingError) -> Self {
        let edits = try stated(at: "variants.\(name)")["edits"]?.entries ?? [:]
        return try applying(edits.sorted { one, other in one.key < other.key }.map { place, value in .write(place, value) })
    }
}

// --- [PICTURES]

extension Design {
    public var pictures: [Picture] {
        content.files(under: "path").compactMap { place, path in
            let picture = try? parts(knowing: [:]).picture(content.value(at: DesignPlace(place).steps[...]) ?? .null)
            return picture.map { picture in Picture(place: place, path: path, picture: picture) }
        }
    }

    public var clips: [String: URL] {
        Dictionary(content.files(under: "clip").map { file in (file.path, URL(naming: file.path, relativeTo: directory)) }) { first, _ in first }
    }

    package func naming(_ paths: [String: String], relativeTo directory: URL) throws(RenderingError) -> Self {
        func moved(_ key: String) -> [(place: String, path: String)] {
            content.files(under: key).compactMap { file in paths[file.path].map { path in (place: DesignPlace.inner(key, of: file.place), path: path) } }
        }
        let moves: [(place: String, path: String)] = moved("path") + moved("clip")
        let content = try moves.reduce(Result<JSONValue, RenderingError>.success(content)) { held, move in
            held.flatMap { held in Result { () throws(RenderingError) in try writing(.string(move.path), at: move.place, in: held) } }
        }.get()
        return Self(content, relativeTo: directory, holding: held.filter { path, _ in paths[path] == nil })
    }
}

// --- [WORDS]

extension Design {
    public func matches(_ query: String) -> Bool {
        let words = content.words.joined(separator: " ").replacing("_", with: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in words.localizedStandardContains(word) }
    }
}

extension JSONValue {
    fileprivate func files(under key: String, at place: String = "") -> [(place: String, path: String)] {
        switch self {
        case .object(let entries):
            let own: [(place: String, path: String)] =
                switch entries[key] {
                case .string(let path)? where !path.isEmpty && (key != "path" || entries["content"] != nil): [(place, path)]
                case .some, nil: []
                }
            return own + entries.sorted { one, other in one.key < other.key }.flatMap { name, value in value.files(under: key, at: DesignPlace.inner(name, of: place)) }
        case .array(let list): return list.enumerated().flatMap { index, value in value.files(under: key, at: "\(place)[\(index)]") }
        case .null, .bool, .integer, .unsignedInteger, .number, .string: return []
        }
    }

    fileprivate var words: [String] {
        switch self {
        case .string(let text): [text]
        case .object(let entries): entries.flatMap { name, value in [name] + value.words }
        case .array(let list): list.flatMap(\.words)
        case .null, .bool, .integer, .unsignedInteger, .number: []
        }
    }
}

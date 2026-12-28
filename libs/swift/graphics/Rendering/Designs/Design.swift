internal import CasePathsCore
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct Design: Equatable, Sendable {
    public enum Edit: Sendable {
        case write(String, any Codable & Sendable)
        case copy(String, to: String)
        case move(String, to: String)
        case remove(String)

        public static func approve(variant name: String, at date: Date?) -> Self { .write("variants.\(name).approved", date?.timeIntervalSince1970 ?? 0) }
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
        let parts = blank.parts(knowing: catalog)
        let stated = try parts.encoded(value)
        try RenderingError.require(stated.entries != nil, .malformed, stating: "A design states its parts by name, and \(String(describing: type(of: value))) has none")
        self = blank.settled(stated, by: parts)
    }

    public init(_ text: String, relativeTo directory: URL? = nil, holding held: [String: FieldPicture] = [:]) throws(RenderingError) {
        let content = try RenderingError.bridging(as: { error in .refused(.init(.malformed, stating: "The design is no JSON: \(error)")) }) {
            try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        }
        try RenderingError.require(content.entries != nil, .malformed, stating: "A design is one JSON object")
        self.init(content, relativeTo: directory, holding: held)
    }

    public init(contentsOf url: URL) throws(RenderingError) {
        let text = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a design") }) { try String(contentsOf: url, encoding: .utf8) }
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
    private func parts(knowing catalog: DesignCatalog = [:]) -> DesignParts { DesignParts(knowing: catalog, relativeTo: directory, within: content, holding: held) }

    private func settled(_ written: JSONValue, by parts: DesignParts) -> Self {
        let content = parts.settled(written)
        let mentions = content.mentions
        return Self(content, relativeTo: directory, holding: parts.held.filter { name, _ in mentions.contains(name) })
    }

    private func stated(at place: String) throws(RenderingError) -> JSONValue {
        switch content.value(at: place) {
        case let stated?: return stated
        case nil: throw .refused(.init(.absent, at: place, stating: "The design states nothing at \(place)"))
        }
    }

    public func value<Value: Decodable>(_: Value.Type = Value.self, at place: String = "", knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Value {
        try parts(knowing: catalog).decoded(from: stated(at: place), at: place)
    }
}

// --- [EDITS]

extension Design {
    public func setting<Value: Codable>(_ place: String = "", to value: Value, knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self {
        try changed(at: place, knowing: catalog) { parts throws(RenderingError) in
            let earlier = content.value(at: place)
            let read = earlier.flatMap { earlier in try? parts.encoded(parts.decoded(Value.self, from: earlier, at: place), at: place) }
            let made = try parts.encoded(value, at: place)
            let kept = earlier.flatMap { earlier in read.map { read in made.keeping(earlier, readAs: read) } }
            return try content.setting(kept ?? made, at: place)
        }
    }

    public func applying(_ edits: Edit..., knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self { try applying(edits, knowing: catalog) }

    public func applying(_ edits: [Edit], knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self {
        try edits.first.map { edit throws(RenderingError) in try applied(edit, knowing: catalog).applying(Array(edits.dropFirst()), knowing: catalog) } ?? self
    }

    private func applied(_ edit: Edit, knowing catalog: DesignCatalog) throws(RenderingError) -> Self {
        switch edit {
        case .write(let place, let value): try setting(place, to: value, knowing: catalog)
        case .copy(let source, let place): try changed(at: place, knowing: catalog) { _ throws(RenderingError) in try content.setting(stated(at: source), at: place) }
        case .move(let source, let place):
            try changed(at: place, knowing: catalog) { _ throws(RenderingError) in
                try requireOpen(source)
                return try content.setting(nil, at: source)?.setting(stated(at: source), at: place)
            }
        case .remove(let place): try changed(at: place, knowing: catalog) { _ throws(RenderingError) in try content.setting(nil, at: place) }
        }
    }

    private func changed(at place: String, knowing catalog: DesignCatalog, _ change: (DesignParts) throws(RenderingError) -> JSONValue?) throws(RenderingError) -> Self {
        try requireOpen(place)
        let parts = parts(knowing: catalog)
        let next = settled(try change(parts) ?? .object([:]), by: parts)
        switch (content["variants"], next.content["variants"]) {
        case let (before, after) where before != after:
            let locked = variants.first { name in before?[name] != after?[name] && place != "variants.\(name).approved" && approval(of: name) != nil }
            let invalid = next.variants.first { name in
                let date = after?[name]?["approved"]
                return date != nil && date != before?[name]?["approved"] && date?.double.map { $0.isFinite && $0 >= 0 } != true
            }
            switch (locked, invalid) {
            case (let name?, _): try requireOpen("variants.\(name)")
            case (nil, let name?): throw .refused(.init(.unfit, at: "variants.\(name).approved", stating: "Approval takes seconds since 1970 in UTC, and 0 clears it"))
            case (nil, nil): ()
            }
        case _: ()
        }
        return next
    }

    public func changes(from earlier: Self) -> [String: JSONValue] { content.changes(from: earlier.content) }
}

// --- [VARIANTS]

extension Design {
    public var variants: [String] { (content["variants"]?.entries ?? [:]).keys.sorted() }

    public func approval(of variant: String) -> Date? {
        content["variants"]?[variant]?["approved"]?.double.flatMap { seconds in seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil }
    }

    public func keeping(_ changed: Self, asVariant name: String) throws(RenderingError) -> Self {
        try requireOpen("variants.\(name)")
        let edits = changed.changes(from: self).filter { place, _ in !place.hasPrefix("variants") }
        let variants = (content["variants"] ?? .object([:])).stating([name: .object(["edits": .object(edits)])])
        return Self(content.stating(["variants": variants]), relativeTo: directory, holding: held.merging(changed.held) { held, _ in held })
    }

    public func showing(variant name: String) throws(RenderingError) -> Self {
        let edits = try stated(at: "variants.\(name)")["edits"]?.entries ?? [:]
        return try applying(edits.sorted { one, other in one.key < other.key }.map { place, value in .write(place, value) })
    }

    private func requireOpen(_ place: String) throws(RenderingError) {
        let steps = place.split(separator: ".")
        let isVariant = steps.count > 1 && steps[0] == "variants" && steps.dropFirst(2).first != "approved"
        try RenderingError.require(
            !isVariant || approval(of: String(steps[1])) == nil, .approved, at: place,
            stating: "The variant \(steps[1]) is approved, and takes no edit until that is cleared")
    }
}

// --- [FILES]

extension Design {
    public var pictures: [Picture] {
        let parts = parts()
        let stated = content.leaves { _, value in value["content"] != nil && value["path"] != nil }
        return stated.compactMap { place, value -> Picture? in
            let path = value["path"]?.text ?? ""
            let picture = path.isEmpty ? nil : try? parts.picture(value)
            return picture.map { picture in Picture(place: place, path: path, picture: picture) }
        }
    }

    public var clips: [String: URL] {
        let named = content.leaves().compactMap { place, value in place.split(separator: ".").last == "clip" ? value.string : nil }.map { path in (path, URL(naming: path, relativeTo: directory)) }
        return Dictionary(named) { first, _ in first }
    }

    package func naming(_ paths: [String: String], relativeTo directory: URL) -> Self {
        let named = content.replacing { key, text in ["path", "clip"].contains(key) ? paths[text] ?? text : text }
        return Self(named, relativeTo: directory, holding: held.filter { path, _ in paths[path] == nil })
    }

    public func matches(_ query: String) -> Bool {
        let words = content.leaves().map { place, value in "\(place) \(value.string ?? "")" }.joined(separator: " ").replacing("_", with: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in words.localizedStandardContains(word) }
    }
}

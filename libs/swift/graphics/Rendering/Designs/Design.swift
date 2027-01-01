internal import Algorithms
internal import CasePathsCore
public import Encoding
internal import Files
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct Design: Equatable, Sendable {
    public enum Edit: Sendable {
        case write(String, any Codable & Sendable)
        case copy(String, to: String)
        case move(String, to: String)
        case remove(String)

        public static func approve(variant name: String, at date: Date?) -> Self { .write(DesignStep.inner(name, of: "variants") + ".approved", date?.timeIntervalSince1970 ?? 0) }
    }

    public struct Picture: Hashable, Sendable {
        public let place: String
        public let path: String
        public let picture: FieldPicture
    }

    public let content: JSONValue
    public let directory: URL?
    public let held: [String: FieldPicture]

    private let registrations: DesignCatalog
}

extension Design {
    public init(_ value: some Encodable, knowing catalog: DesignCatalog = [:], relativeTo directory: URL? = nil) throws(RenderingError) {
        let blank = Self(content: .object([:]), directory: directory, held: [:], registrations: [:])
        let parts = blank.parts(knowing: catalog)
        self = try blank.settled(parts.encoded(value), by: parts, at: [])
    }

    public init(_ text: String, relativeTo directory: URL? = nil, holding held: [String: FieldPicture] = [:]) throws(RenderingError) {
        let content = try RenderingError.bridging(
            as: { error in .refused(.init(.malformed, stating: error.localizedDescription)) }, { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) })
        try RenderingError.require(content.entries != nil, .malformed, stating: "A design is one JSON object")
        self.init(content: content, directory: directory, held: held, registrations: [:])
    }

    public init(contentsOf url: URL) throws(RenderingError) {
        let text = try RenderingError.bridging(as: { _ in .unreadable(url, as: "a design") }, { try [url].withSecurityScope { try String(contentsOf: url, encoding: .utf8) } })
        try self.init(text, relativeTo: url.deletingLastPathComponent())
    }

    public var text: String {
        get throws(RenderingError) {
            let encoder = JSONEncoder(outputFormatting: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return try RenderingError.bridging(as: { .refused(.init(.unfit, stating: $0.localizedDescription)) }, { String(decoding: try encoder.encode(content), as: UTF8.self) })
        }
    }

    public static func == (left: Self, right: Self) -> Bool { left.content == right.content && left.directory == right.directory && left.held == right.held }

    public func value<Value: Decodable>(_: Value.Type = Value.self, at place: String = "", knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Value {
        try parts(knowing: catalog).decoded(from: stated(at: place).value, at: place)
    }

    public func matches(_ query: String) -> Bool {
        let words = content.leaves().map { place, value in "\(place) \(value.string ?? "")" }.joined(separator: " ").replacing("_", with: " ")
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { word in words.localizedStandardContains(word) }
    }

    private func parts(knowing catalog: DesignCatalog = [:]) -> DesignParts { DesignParts(knowing: catalog + registrations, relativeTo: directory, within: content, holding: held) }

    private func settled(_ written: JSONValue, by parts: DesignParts, at steps: [DesignStep]) throws(RenderingError) -> Self {
        try RenderingError.require(written.entries != nil, .malformed, stating: "A design is one JSON object")
        let settled = try parts.settled(written)
        try requireChange(to: settled["variants"], at: steps)
        let held = parts.held
        let mentions = held.isEmpty ? [] : settled.mentions
        return Self(content: settled, directory: directory, held: held.filter { name, _ in mentions.contains(name) }, registrations: parts.catalog.registrations)
    }

    private func stated(at place: String) throws(RenderingError) -> (steps: [DesignStep], value: JSONValue) {
        let steps = try DesignStep.steps(to: place)
        return (steps, try RenderingError.require(content.value(along: steps[...]), or: .refused(.init(.absent, at: place, stating: "The design states nothing at \(place)"))))
    }

    // --- [EDITS]

    public func setting<Value: Codable>(_ place: String = "", to value: Value, knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self {
        let steps = try DesignStep.steps(to: place)
        let parts = parts(knowing: catalog)
        let earlier = Value.self == JSONValue.self ? nil : content.value(along: steps[...])
        let projection = try earlier.flatMap { earlier throws(RenderingError) -> JSONValue? in
            do throws(RenderingError) { return try parts.shared(parts.decoded(Value.self, from: earlier, at: place), at: place, along: steps) } catch .refused { return nil }
        }
        let made = try parts.shared(value, at: place, along: steps)
        let kept = try earlier.map { original throws(RenderingError) in try made.keeping(original, readAs: projection, by: parts) }
        return try settled(content.setting(kept ?? made, along: steps[...], to: place) ?? .object([:]), by: parts, at: steps)
    }

    public func applying(_ edits: Edit..., knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self { try applying(edits, knowing: catalog) }

    public func applying(_ edits: [Edit], knowing catalog: DesignCatalog = [:]) throws(RenderingError) -> Self {
        try edits.folded(from: self) { design, edit throws(RenderingError) in try design.applying(edit, knowing: catalog) }
    }

    private func applying(_ edit: Edit, knowing catalog: DesignCatalog) throws(RenderingError) -> Self {
        switch edit {
        case .write(let place, let value): return try setting(place, to: value, knowing: catalog)
        case .copy(let source, let place): return try changing(content, at: place, to: stated(at: source).value, by: parts(knowing: catalog))
        case .move(let source, let place):
            let moved = try stated(at: source)
            let base = try content.setting(nil, along: moved.steps[...], to: source) ?? .object([:])
            return try changing(base, at: place, to: moved.value, by: parts(knowing: catalog))
        case .remove(let place): return try changing(content, at: place, to: nil, by: parts(knowing: catalog))
        }
    }

    private func changing(_ base: JSONValue, at place: String, to value: JSONValue?, by parts: DesignParts) throws(RenderingError) -> Self {
        let steps = try DesignStep.steps(to: place)
        try RenderingError.require(value != nil || base.value(along: steps[...]) != nil, .absent, at: place, stating: "The design states nothing at \(place)")
        return try settled(base.setting(value, along: steps[...], to: place) ?? .object([:]), by: parts, at: steps)
    }

    // --- [VARIANTS]

    public var variants: [String] { (content["variants"]?.entries ?? [:]).keys.sorted() }

    public func changes(from earlier: Self) -> [String: JSONValue] { base.changes(from: earlier.base) }

    public func approval(of variant: String) -> Date? {
        content["variants"]?[variant]?["approved"].flatMap { Double(exactly: $0) }.flatMap { seconds in seconds.isFinite && seconds > 0 ? Date(timeIntervalSince1970: seconds) : nil }
    }

    public func keeping(_ changed: Self, asVariant name: String) throws(RenderingError) -> Self {
        let conflicts = changed.held.filter { name, picture in held[name].map { held in held != picture } == true }
        let taken = conflicts.isEmpty ? [] : Set(held.keys).union(changed.held.keys).union(content.mentions).union(changed.content.mentions)
        let names = conflicts.mapKeyedValues { name, _ in DesignParts.unused(name, among: taken) }
        let rewritten = names.isEmpty ? changed.base : changed.base.replacing { key, text in key == "path" ? names[text] ?? text : text }
        let pictures = Dictionary(uniqueKeysWithValues: changed.held.map { name, picture in (names[name] ?? name, picture) })
        let listed = content["variants"] ?? .object([:])
        try RenderingError.require(
            listed.entries != nil && (listed[name] == nil || listed[name]?.entries != nil), .unfit, at: DesignStep.inner(name, of: "variants"), stating: "A variant needs an object")
        let variant = (listed[name] ?? .object([:])).stating(["edits": .object(rewritten.changes(from: base))])
        let variants = listed.stating([name: variant])
        try requireChange(to: variants, at: [.name("variants"), .name(name)])
        return Self(content: content.stating(["variants": variants]), directory: directory, held: held.merging(pictures) { held, _ in held }, registrations: registrations + changed.registrations)
    }

    public func showing(variant name: String) throws(RenderingError) -> Self {
        let path = DesignStep.inner(name, of: "variants")
        let variant = try RenderingError.require(content["variants"]?[name], or: .refused(.init(.absent, at: path, stating: "The design states nothing at \(path)")))
        let edits = variant["edits"]?.entries ?? [:]
        let shown = try edits.sorted { one, other in one.key < other.key }.folded(from: base) { shown, edit throws(RenderingError) in try shown.setting(edit.value, at: edit.key) ?? .object([:]) }
        try RenderingError.require(shown.entries != nil && shown["variants"] == nil, .invalid, at: path, stating: "The edits of a variant leave a design and its variants in place")
        return Self(content: shown.stating(["variants": content["variants"]]), directory: directory, held: held, registrations: registrations)
    }

    private var base: JSONValue { .object((content.entries ?? [:]).filter { name, _ in name != "variants" }) }

    private func requireChange(to variants: JSONValue?, at steps: [DesignStep]) throws(RenderingError) {
        let previous = content["variants"]
        let changed = Set((previous?.entries ?? [:]).keys).union((variants?.entries ?? [:]).keys).filter { name in previous?[name] != variants?[name] }
        func isApproval(_ name: String) -> Bool {
            let (before, after) = (previous?[name]?.entries, variants?[name]?.entries)
            return steps == [.name("variants"), .name(name), .name("approved")] && before?.filter { key, _ in key != "approved" } == after?.filter { key, _ in key != "approved" }
        }
        let refusal = changed.sorted().firstNonNil { name -> RenderingError.Refusal? in
            let place = DesignStep.inner(name, of: "variants")
            let date = variants?[name]?["approved"]
            return switch (approval(of: name), date) {
            case (let held?, _) where !isApproval(name): .init(.approved, at: place, value: held.timeIntervalSince1970, stating: "Clear the approval of \(name) before editing it")
            case (_, let value?) where value != previous?[name]?["approved"] && Double(exactly: value).map({ $0.isFinite && $0 >= 0 }) != true:
                .init(.unfit, at: "\(place).approved", stating: "Approval takes positive seconds since 1970 in UTC, and zero clears it")
            default: nil
            }
        }
        try refusal.map(RenderingError.refused)?.raise()
    }

    // --- [FILES]

    public var pictures: [Picture] {
        let parts = parts()
        let stated = content.leaves { _, value in value["source"] == nil && value["content"] != nil && value["path"] != nil }
        return stated.compactMap { place, value -> Picture? in
            let path = value["path"]?.string ?? ""
            return path.isEmpty ? nil : Result { () throws(RenderingError) in Picture(place: place, path: path, picture: try parts.picture(value, at: place)) }.success
        }
    }

    public var clips: [String: URL] { Dictionary(uniqueKeysWithValues: Set(content.strings(named: "clip")).map { path in (path, URL(naming: path, relativeTo: directory)) }) }

    package func naming(_ paths: [String: String], relativeTo directory: URL) -> Self {
        let named = content.replacing { key, text in ["path", "clip"].contains(key) ? paths[text] ?? text : text }
        let linked = held.compactMap { path, picture -> (String, FieldPicture)? in
            switch (paths[path], picture.source) {
            case (nil, _): (path, picture)
            case (let name?, .file(let file)) where URL(naming: name, relativeTo: directory) == file.standardizedFileURL: (name, picture)
            default: nil
            }
        }
        return Self(content: named, directory: directory, held: Dictionary(linked) { first, _ in first }, registrations: registrations)
    }
}

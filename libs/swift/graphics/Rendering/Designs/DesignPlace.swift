internal import Algorithms
internal import CasePathsCore
package import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

enum DesignStep: Hashable {
    case name(String)
    case entry(Int)
    case next

    static func steps(to place: String) throws(RenderingError) -> [Self] {
        let tokens = place.matches(of: /\.?(?<name>(?:[^.\[\]\\]|\\[.\[\]\\])+)|\[(?<entry>[0-9]*)\]/)
        let steps = tokens.enumerated().compactMap { index, token -> Self? in
            switch (token.output.name, token.output.entry) {
            case (let name?, _): token.output.0.hasPrefix(".") == (index > 0) ? .name(String(name.replacing(/\\(.)/) { escaped in String(escaped.output.1) })) : nil
            case (nil, let digits?): digits.isEmpty ? .next : Int(digits).map(Self.entry)
            case (nil, nil): nil
            }
        }
        let isWhole = steps.count == tokens.count && tokens.lazy.map { token in token.output.0.utf8 }.joined().elementsEqual(place.utf8)
        try RenderingError.require(isWhole, .malformed, at: place, stating: "The design path \(place) has an invalid name or index")
        return steps
    }

    static func inner(_ name: String, of place: String) -> String {
        let escaped = name.replacing(/[.\[\]\\]/) { letter in "\\\(letter.output)" }
        return place.isEmpty ? escaped : "\(place).\(escaped)"
    }

    fileprivate func index(in list: [JSONValue]) -> Int? {
        switch self {
        case .name(let name): list.firstIndex { entry in entry["name"] == .string(name) }
        case .entry(let index): (0...list.count).contains(index) ? index : nil
        case .next: list.count
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

extension JSONValue {
    package static func stated(_ number: Double) -> Self {
        switch (number.isFinite, Int64(exactly: number)) {
        case (false, _): .string(number.description)
        case (true, let whole?): .integer(Int128(whole))
        case (true, nil): .number(number)
        }
    }

    package static func stated(_ number: Float) -> Self { stated(Double(number.description) ?? Double(number)) }
    static func stated(_ lanes: [Self]) -> Self { lanes.count == 1 ? lanes[0] : .array(lanes) }

    package var entries: [String: Self]? { self.object }
    package var list: [Self]? { self.array }
    package var stated: Double? { double ?? self.string.flatMap { text in Double(text) } }
    package var text: String { self.string ?? (try? JSONEncoder().encode(self)).map { data in String(decoding: data, as: UTF8.self) } ?? "null" }

    var whole: Int128? {
        switch self {
        case .integer(let number): number
        case .unsignedInteger(let number): Int128(exactly: number)
        case .number(let number): Int128(exactly: number)
        case .string(let text): Int128(text)
        case .null, .bool, .array, .object: nil
        }
    }

    package func stating(_ entries: [String: Self?]) -> Self { .object((self.object ?? [:]).merging(entries.compactMapValues(\.self)) { _, stated in stated }) }
}

// --- [PLACES]

extension JSONValue {
    func strings(named key: String? = nil, under parent: String? = nil) -> [String] {
        switch self {
        case .object(let entries): entries.flatMap { name, value in value.strings(named: key, under: name) }
        case .array(let list): list.flatMap { value in value.strings(named: key) }
        case .string(let text) where key == nil || key == parent: [text]
        default: []
        }
    }

    func leaves(at place: String = "", endingAt isWhole: (_ place: String, _ value: Self) -> Bool = { _, _ in false }) -> [(place: String, value: Self)] {
        let inner: [(place: String, value: Self)] =
            switch self {
            case .object(let entries) where !isWhole(place, self):
                entries.sorted { one, other in one.key < other.key }.flatMap { name, value in value.leaves(at: DesignStep.inner(name, of: place), endingAt: isWhole) }
            case .array(let list) where !isWhole(place, self): list.enumerated().flatMap { index, value in value.leaves(at: "\(place)[\(index)]", endingAt: isWhole) }
            case .null, .bool, .integer, .unsignedInteger, .number, .string, .array, .object: []
            }
        return inner.isEmpty ? [(place: place, value: self)] : inner
    }

    func replacing(under key: String = "", _ change: (_ key: String, _ text: String) -> String) -> Self {
        switch self {
        case .string(let text): .string(change(key, text))
        case .object(let entries): .object(entries.mapKeyedValues { name, value in value.replacing(under: name, change) })
        case .array(let list): .array(list.map { value in value.replacing(under: key, change) })
        case .null, .bool, .integer, .unsignedInteger, .number: self
        }
    }

    func value(along steps: ArraySlice<DesignStep>) -> Self? {
        steps.reduce(Optional(self)) { value, step in
            switch (value, step) {
            case (.object(let entries)?, .name(let name)): entries[name]
            case (.array(let list)?, _): step.index(in: list).flatMap { index in index < list.count ? list[index] : nil }
            case (_, _): nil
            }
        }
    }

    func setting(_ value: Self?, at place: String) throws(RenderingError) -> Self? { try setting(value, along: DesignStep.steps(to: place)[...], to: place) }

    func setting(_ value: Self?, along steps: ArraySlice<DesignStep>, to place: String) throws(RenderingError) -> Self? {
        let rest = steps.dropFirst()
        func made(_ held: Self?) throws(RenderingError) -> Self? {
            switch rest.first {
            case nil: value
            case .name?: try (held ?? .object([:])).setting(value, along: rest, to: place)
            case .entry?, .next?: try (held ?? .array([])).setting(value, along: rest, to: place)
            }
        }
        switch (steps.first, self, list.flatMap { entries in steps.first?.index(in: entries) }) {
        case (nil, _, _): return value
        case (.name(let name)?, .object(var entries), _):
            entries[name] = try made(entries[name])
            return .object(entries)
        case (_, .array(var list), let index?):
            let changed = try made(index < list.count ? list[index] : nil)
            list.replaceSubrange(index..<min(index + 1, list.count), with: changed.map { [$0] } ?? [])
            return .array(list)
        case (_, _, _): throw .refused(.init(.absent, at: place, stating: "The design has nothing to write into at \(place)"))
        }
    }
}

// --- [CHANGES]

extension JSONValue {
    func changes(from earlier: Self) -> [String: Self] {
        func differences(_ before: Self?, _ after: Self, at place: String) -> [(String, Self)] {
            switch (before, after) {
            case _ where before == after: []
            case (.object(let old)?, .object(let new)) where old.keys.allSatisfy { name in new[name] != nil }:
                new.flatMap { name, value in differences(old[name], value, at: DesignStep.inner(name, of: place)) }
            case (.array(let old)?, .array(let new)) where old.count == new.count: new.indices.flatMap { index in differences(old[index], new[index], at: "\(place)[\(index)]") }
            case (_, _): [(place, after)]
            }
        }
        return Dictionary(differences(earlier, self, at: "")) { _, change in change }
    }

    func keeping(_ original: Self, readAs known: Self, by parts: DesignParts) -> Self {
        switch (original, known, self) {
        case _ where known == self: original
        case (.object(let old), .object(let read), .object(let made)) where !parts.isRetyped(from: read, to: made):
            .object(
                old.filter { key, _ in read[key] == nil && made[key] == nil }.merging(
                    made.mapKeyedValues { key, value in old[key].flatMap { held in read[key].map { projection in value.keeping(held, readAs: projection, by: parts) } } ?? value }
                ) { _, stated in stated })
        case (.array(let old), .array(let read), .array(let made)) where old.count == read.count:
            .array(zip(made, made.sources(in: read)).map { value, source in source.map { index in value.keeping(old[index], readAs: read[index], by: parts) } ?? value })
        default: self
        }
    }
}

extension [JSONValue] {
    fileprivate func sources(in read: Self) -> [Int?] {
        let keys: [(Element) -> Element?] = [{ row in row["name"]?.string.map(Element.string) }, { row in row }] + (count == read.count ? [{ _ in .null }] : [])
        return keys.reduce([Int?](repeating: nil, count: count)) { sources, key in
            let claimed = Set(sources.compactMap(\.self))
            let open = Dictionary(grouping: read.indices.filter { index in !claimed.contains(index) }) { index in key(read[index]) }
            let wanted = Dictionary(grouping: indices.filter { index in sources[index] == nil }) { index in key(self[index]) }
            let found = Dictionary(uniqueKeysWithValues: wanted.filter { key, _ in key != nil }.flatMap { key, rows in zip(rows, open[key] ?? []) })
            return sources.indexed().map { index, source in source ?? found[index] }
        }
    }
}

internal import CasePathsCore
package import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

enum DesignStep: Hashable {
    case name(String)
    case entry(Int)
    case next

    static func steps(to place: String) throws(RenderingError) -> [Self] {
        try RenderingError.require(parsed(place), or: .refused(.init(.malformed, at: place, stating: "The design path \(place) has an invalid name or index")))
    }

    static func parsed(_ place: String) -> [Self]? {
        let tokens = place.matches(of: /\.?(?<name>(?:[^.\[\]\\]|\\[.\[\]\\])+)|\[(?<entry>[0-9]*)\]/)
        let steps = tokens.enumerated().compactMap { index, token -> Self? in
            switch (token.output.name, token.output.entry) {
            case (let name?, _): token.output.0.hasPrefix(".") == (index > 0) ? .name(String(name.replacing(/\\(.)/) { escaped in String(escaped.output.1) })) : nil
            case (nil, let digits?): digits.isEmpty ? .next : Int(digits).map(Self.entry)
            case (nil, nil): nil
            }
        }
        let isWhole = steps.count == tokens.count && tokens.lazy.map { token in token.output.0.utf8 }.joined().elementsEqual(place.utf8)
        return isWhole ? steps : nil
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
    static let nonfinite = (positive: "inf", negative: "-inf", nan: "nan")

    package static func stated(_ number: some BinaryFloatingPoint) -> Self {
        switch number.floatingPointClass {
        case .positiveInfinity: .string(nonfinite.positive)
        case .negativeInfinity: .string(nonfinite.negative)
        case .quietNaN, .signalingNaN: .string(nonfinite.nan)
        default: Int128(exactly: number).map(Self.integer) ?? UInt128(exactly: number).map(Self.unsignedInteger) ?? .number(Double(number))
        }
    }

    static func stated(_ lanes: [Self]) -> Self { lanes.count == 1 ? lanes[0] : .array(lanes) }

    package var entries: [String: Self]? { self.object }
    package var list: [Self]? { self.array }
    package var stated: Double? { self.number ?? Double(exactly: self) ?? self.string.flatMap { Double($0) } }

    package var text: String {
        switch self {
        case .string(let text): return text
        default: do { return String(decoding: try JSONEncoder().encode(self), as: UTF8.self) } catch { return error.localizedDescription }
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
            case .null, .bool, .integer, .unsignedInteger, .number, .decimal, .string, .array, .object: []
            }
        return inner.isEmpty ? [(place: place, value: self)] : inner
    }

    func replacing(under key: String = "", _ change: (_ key: String, _ text: String) -> String) -> Self {
        switch self {
        case .string(let text): .string(change(key, text))
        case .object(let entries): .object(entries.mapKeyedValues { name, value in value.replacing(under: name, change) })
        case .array(let list): .array(list.map { value in value.replacing(under: key, change) })
        case .null, .bool, .integer, .unsignedInteger, .number, .decimal: self
        }
    }

    func value(along steps: ArraySlice<DesignStep>) -> Self? {
        switch (steps.first, self) {
        case (nil, _): self
        case (.name(let name)?, .object(let entries)): entries[name]?.value(along: steps.dropFirst())
        case (let step?, .array(let list)): step.index(in: list).flatMap { index in index < list.count ? list[index].value(along: steps.dropFirst()) : nil }
        default: nil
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
            case (.object(let old)?, .object(let new)) where old[""] == new[""] && old.keys.allSatisfy { name in new[name] != nil }:
                new.flatMap { name, value in differences(old[name], value, at: DesignStep.inner(name, of: place)) }
            case (.array(let old)?, .array(let new)) where old.count == new.count: new.indices.flatMap { index in differences(old[index], new[index], at: "\(place)[\(index)]") }
            case (_, _): [(place, after)]
            }
        }
        return Dictionary(differences(earlier, self, at: "")) { _, change in change }
    }

    func keeping(_ original: Self, readAs known: Self?, by parts: DesignParts) throws(RenderingError) -> Self {
        switch (original, known, self) {
        case _ where known == self: return original
        case (.string(let name), _, .string(let next)): return try parts.replacing(name, with: next)
        case (.object(let old), _, .object(let made)) where (known != nil || !made.isEmpty) && !parts.isRetyped(from: known?.entries ?? old, to: made):
            let read = known?.entries ?? [:]
            let entries = try made.compactMapKeyedValues { key, value throws(RenderingError) -> Self? in
                switch old[key] {
                case let held?: try value.keeping(held, readAs: read[key], by: parts)
                case nil: read[key] == value ? nil : value
                }
            }
            return .object(old.filter { key, _ in read[key] == nil }.merging(entries) { _, stated in stated })
        case (.array(let old), _, .array(let made)):
            let read = known?.list.flatMap { list in list.count == old.count ? list : nil }
            let sources = made.sources(in: read ?? old)
            return .array(
                try made.enumerated().map { row, value throws(RenderingError) in
                    try sources[row].map { index throws(RenderingError) in try value.keeping(old[index], readAs: read?[index], by: parts) } ?? value
                })
        default: return self
        }
    }
}

extension [JSONValue] {
    fileprivate func sources(in read: Self) -> [Int: Int] {
        let fixed = indices.prefix(read.count).filter { index in self[index] == read[index] }
        func matched<Key: Hashable>(_ sources: [Int: Int], by key: (Element) -> Key) -> [Int: Int] {
            let claimed = Set(sources.values)
            let open = Dictionary(grouping: read.indices.filter { index in !claimed.contains(index) }) { index in key(read[index]) }
            let wanted = Dictionary(grouping: indices.filter { index in sources[index] == nil }) { index in key(self[index]) }
            return sources.merging(wanted.flatMap { key, rows in zip(rows, open[key] ?? []) }) { held, _ in held }
        }
        let exact = matched(Dictionary(uniqueKeysWithValues: zip(fixed, fixed))) { $0 }
        return matched(exact) { row in row["name"]?.string }
    }
}

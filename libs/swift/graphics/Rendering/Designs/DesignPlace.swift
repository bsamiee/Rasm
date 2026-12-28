internal import CasePaths
package import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

internal enum DesignStep: Hashable {
    case name(String)
    case entry(Int)
    case next

    static func steps(to place: String) -> [Self] {
        place.split(separator: ".").flatMap { part -> [Self] in
            let pieces: [Substring] = part.split(separator: "[", omittingEmptySubsequences: false)
            let name: [Self] = pieces[0].isEmpty ? [] : [.name(String(pieces[0]))]
            let entries: [Self] = pieces.dropFirst().map { piece in Int(piece.dropLast()).map { index in .entry(index) } ?? .next }
            return name + entries
        }
    }

    static func inner(_ name: String, of place: String) -> String { place.isEmpty ? name : "\(place).\(name)" }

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

    internal static func stated(_ lanes: [Self]) -> Self { lanes.count == 1 ? lanes[0] : .array(lanes) }

    package var entries: [String: Self]? { self.object }

    package var list: [Self]? { self.array }

    package var stated: Double? { double ?? self.string.flatMap { text in Double(text) } }

    package var text: String { self.string ?? (try? JSONEncoder().encode(self)).map { data in String(decoding: data, as: UTF8.self) } ?? "null" }

    package func stating(_ entries: [String: Self?]) -> Self { .object((self.object ?? [:]).merging(entries.compactMapValues(\.self)) { _, stated in stated }) }
}

// --- [PLACES]

extension JSONValue {
    internal func leaves(at place: String = "", endingAt isWhole: (_ place: String, _ value: Self) -> Bool = { _, _ in false }) -> [(place: String, value: Self)] {
        let inner: [(place: String, value: Self)] =
            switch self {
            case .object(let entries) where !isWhole(place, self):
                entries.sorted { one, other in one.key < other.key }.flatMap { name, value in value.leaves(at: DesignStep.inner(name, of: place), endingAt: isWhole) }
            case .array(let list) where !isWhole(place, self): list.enumerated().flatMap { index, value in value.leaves(at: "\(place)[\(index)]", endingAt: isWhole) }
            case .null, .bool, .integer, .unsignedInteger, .number, .string, .array, .object: []
            }
        return inner.isEmpty ? [(place: place, value: self)] : inner
    }

    internal func replacing(under key: String = "", _ change: (_ key: String, _ text: String) -> String) -> Self {
        switch self {
        case .string(let text): .string(change(key, text))
        case .object(let entries): .object(entries.mapKeyedValues { name, value in value.replacing(under: name, change) })
        case .array(let list): .array(list.map { value in value.replacing(under: key, change) })
        case .null, .bool, .integer, .unsignedInteger, .number: self
        }
    }

    internal func value(at place: String) -> Self? { value(along: DesignStep.steps(to: place)[...]) }

    private func value(along steps: ArraySlice<DesignStep>) -> Self? {
        switch (steps.first, self) {
        case (nil, _): self
        case (.name(let name)?, .object(let entries)): entries[name]?.value(along: steps.dropFirst())
        case (let step?, .array(let list)): step.index(in: list).flatMap { index in index < list.count ? list[index].value(along: steps.dropFirst()) : nil }
        case (_, _): nil
        }
    }

    internal func setting(_ value: Self?, at place: String) throws(RenderingError) -> Self? { try setting(value, along: DesignStep.steps(to: place)[...], to: place) }

    private func setting(_ value: Self?, along steps: ArraySlice<DesignStep>, to place: String) throws(RenderingError) -> Self? {
        let rest = steps.dropFirst()
        func made(_ held: Self?) throws(RenderingError) -> Self? {
            switch (held, rest.first) {
            case (let held?, _): try held.setting(value, along: rest, to: place)
            case (nil, nil): value
            case (nil, .name?): try Self.object([:]).setting(value, along: rest, to: place)
            case (nil, .entry?), (nil, .next?): try Self.array([]).setting(value, along: rest, to: place)
            }
        }
        switch (steps.first, self, list.flatMap { list in steps.first?.index(in: list) }) {
        case (nil, _, _): return value
        case (.name(let name)?, .object(let entries), _):
            var changed = entries
            changed[name] = try made(entries[name])
            return .object(changed)
        case (_, .array(let list), let index?):
            let changed = try made(index < list.count ? list[index] : nil)
            return .array(Array(list.prefix(index)) + [changed].compactMap(\.self) + list.dropFirst(index + 1))
        case (_, _, _): throw .refused(.init(.absent, at: place, stating: "The design has nothing to write into at \(place)"))
        }
    }
}

// --- [CHANGES]

extension JSONValue {
    internal func changes(from earlier: Self, at place: String = "") -> [String: Self] {
        let inner: [[String: Self]]? =
            switch (earlier, self) {
            case _ where earlier == self: []
            case (.object(let old), .object(let new)) where old.keys.allSatisfy { name in new[name] != nil }:
                new.map { name, value -> [String: Self] in
                    let inner = DesignStep.inner(name, of: place)
                    return old[name].map { old in value.changes(from: old, at: inner) } ?? [inner: value]
                }
            case (.array(let old), .array(let new)) where old.count == new.count: new.indices.map { index in new[index].changes(from: old[index], at: "\(place)[\(index)]") }
            case (_, _): nil
            }
        return inner?.reduce([:]) { held, changes in held.merging(changes) { _, change in change } } ?? [place: self]
    }

    internal func keeping(_ held: Self, readAs read: Self) -> Self {
        func kept(_ made: Self, _ held: Self?, _ read: Self?) -> Self { held.flatMap { held in read.map { read in made.keeping(held, readAs: read) } } ?? made }
        switch (held, read, self) {
        case _ where read == self: return held
        case (.object(let old), .object(let known), .object(let made)) where ["effect", "stage", "source", "kind"].allSatisfy { tag in old[tag] == made[tag] }:
            let unread: [String: Self] = old.filter { name, _ in known[name] == nil && made[name] == nil }
            return .object(unread.merging(made.mapKeyedValues { name, value in kept(value, old[name], known[name]) }) { _, stated in stated })
        case (.array(let old), .array(let known), .array(let made)) where old.count == known.count:
            let isAlike: Bool = made.count == old.count
            return .array(
                made.enumerated().map { index, value -> Self in
                    let same: Int? = known.firstIndex(of: value)
                    return same.map { same in old[same] } ?? (isAlike ? kept(value, old[index], known[index]) : value)
                })
        case (_, _, _): return self
        }
    }
}

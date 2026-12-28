internal import Encoding
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

internal struct DesignPlace {
    enum Step: Hashable {
        case name(String)
        case entry(Int)
        case next
    }

    struct Absent: Error { let name: String }

    let steps: [Step]

    init(_ text: String) {
        steps = text.split(separator: ".").flatMap { part in
            let pieces = part.split(separator: "[", omittingEmptySubsequences: false)
            return (pieces[0].isEmpty ? [] : [.name(String(pieces[0]))]) + pieces.dropFirst().map { piece in Int(piece.dropLast()).map(Step.entry) ?? .next }
        }
    }

    static func inner(_ name: String, of place: String) -> String { place.isEmpty ? name : "\(place).\(name)" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONValue {
    internal init(_ rows: [(steps: ArraySlice<DesignPlace.Step>, value: Self)]) {
        let groups = OrderedDictionary(grouping: rows) { row in row.steps.first }
        let inner = groups.mapValues { rows in rows.map { row in (steps: row.steps.dropFirst(), value: row.value) } }
        self =
            switch rows.first?.steps.first {
            case nil: rows.last?.value ?? .object([:])
            case .name?:
                .object(
                    Dictionary(
                        uniqueKeysWithValues: inner.compactMap { step, rows in
                            switch step {
                            case .name(let name)?: (name, Self(rows))
                            case .entry?, .next?, nil: nil
                            }
                        }))
            case .entry?, .next?: .array(inner.values.map { rows in Self(rows) })
            }
    }

    private static func blank(before step: DesignPlace.Step?) -> Self {
        switch step {
        case .name?: .object([:])
        case .entry?, .next?: .array([])
        case nil: .null
        }
    }

    private func index(of name: String) -> Int? { list?.firstIndex { entry in entry["name"] == .string(name) } }

    internal func value(at steps: ArraySlice<DesignPlace.Step>) -> Self? {
        let rest = steps.dropFirst()
        return switch (steps.first, self) {
        case (nil, _): self
        case (.name(let name)?, .object(let entries)): entries[name]?.value(at: rest)
        case (.name(let name)?, .array(let list)): index(of: name).flatMap { index in list[index].value(at: rest) }
        case (.entry(let index)?, .array(let list)): list.indices.contains(index) ? list[index].value(at: rest) : nil
        case (.name?, _), (.entry?, _), (.next?, _): nil
        }
    }

    internal func setting(_ value: Self?, at steps: ArraySlice<DesignPlace.Step>) throws(DesignPlace.Absent) -> Self? {
        let rest = steps.dropFirst()
        switch (steps.first, self) {
        case (nil, _): return value
        case (.name(let name)?, .object(let entries)):
            var changed = entries
            changed[name] = try (entries[name] ?? .blank(before: rest.first)).setting(value, at: rest)
            return .object(changed)
        case (.name(let name)?, .array):
            switch index(of: name) {
            case let index?: return try setting(value, at: [.entry(index)] + rest)
            case nil: throw DesignPlace.Absent(name: name)
            }
        case (.next?, .array(let list)): return try setting(value, at: [.entry(list.count)] + rest)
        case (.entry(let index)?, .array(let list)) where index <= list.count:
            let changed = try (index < list.count ? list[index] : .blank(before: rest.first)).setting(value, at: rest)
            return .array(Array(list.prefix(index)) + [changed].compactMap(\.self) + list.dropFirst(index + 1))
        case (.name(let name)?, _): throw DesignPlace.Absent(name: name)
        case (.entry(let index)?, _): throw DesignPlace.Absent(name: "entry \(index)")
        case (.next?, _): throw DesignPlace.Absent(name: "list")
        }
    }

    internal func changes(from earlier: Self, at place: String = "") -> [String: Self] {
        switch (earlier, self) {
        case _ where earlier == self: [:]
        case (.object(let old), .object(let new)) where old.keys.allSatisfy { name in new[name] != nil }:
            new.map { name, value in
                let inner = DesignPlace.inner(name, of: place)
                return old[name].map { old in value.changes(from: old, at: inner) } ?? [inner: value]
            }.reduce([:]) { held, changes in held.merging(changes) { _, change in change } }
        case (.array(let old), .array(let new)) where old.count == new.count:
            zip(old, new).enumerated().map { index, pair in pair.1.changes(from: pair.0, at: "\(place)[\(index)]") }.reduce([:]) { held, changes in held.merging(changes) { _, change in change } }
        case (_, _): [place: self]
        }
    }

    internal func keeping(_ held: Self, readAs read: Self) -> Self {
        switch (held, read, self) {
        case _ where read == self: held
        case (.object(let held), .object(let read), .object(let made)):
            .object(
                held.filter { name, _ in read[name] == nil && made[name] == nil }.merging(
                    made.mapKeyedValues { name, value in held[name].flatMap { held in read[name].map { read in value.keeping(held, readAs: read) } } ?? value }
                ) { _, made in made })
        case (.array(let held), .array(let read), .array(let made)) where held.count == read.count:
            .array(
                made.enumerated().map { index, value in
                    let isInPlace = made.count == held.count
                    return read.firstIndex(of: value).map { same in held[same] } ?? (isInPlace ? value.keeping(held[index], readAs: read[index]) : value)
                })
        case (_, _, _): self
        }
    }
}

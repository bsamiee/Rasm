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
        steps = text.split(separator: ".").flatMap { part -> [Step] in
            let pieces: [Substring] = part.split(separator: "[", omittingEmptySubsequences: false)
            let name: [Step] = pieces[0].isEmpty ? [] : [.name(String(pieces[0]))]
            let entries: [Step] = pieces.dropFirst().map { piece in Int(piece.dropLast()).map { index in .entry(index) } ?? .next }
            return name + entries
        }
    }

    var names: [String] {
        steps.compactMap { step in
            switch step {
            case .name(let name): name
            case .entry, .next: nil
            }
        }
    }

    static func inner(_ name: String, of place: String) -> String { place.isEmpty ? name : "\(place).\(name)" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension JSONValue {
    internal init(_ rows: [(steps: ArraySlice<DesignPlace.Step>, value: Self)]) {
        let groups: OrderedDictionary<DesignPlace.Step?, [(steps: ArraySlice<DesignPlace.Step>, value: Self)]> = OrderedDictionary(grouping: rows) { row in row.steps.first }
        let inner: [(step: DesignPlace.Step?, value: Self)] = groups.map { step, rows in (step: step, value: step == nil ? rows[0].value : Self(rows.map { row in (steps: row.steps.dropFirst(), value: row.value) })) }
        let named: [(String, Self)] = inner.compactMap { row in
            switch row.step {
            case .name(let name)?: (name, row.value)
            case .entry?, .next?, nil: nil
            }
        }
        self =
            switch inner.first?.step {
            case .name?: .object(Dictionary(uniqueKeysWithValues: named))
            case .entry?, .next?: .array(inner.map(\.value))
            case nil: inner.first?.value ?? .object([:])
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
            Self.joined(
                new.map { name, value -> [String: Self] in
                    let inner = DesignPlace.inner(name, of: place)
                    return old[name].map { old in value.changes(from: old, at: inner) } ?? [inner: value]
                })
        case (.array(let old), .array(let new)) where old.count == new.count:
            Self.joined(new.indices.map { index in new[index].changes(from: old[index], at: "\(place)[\(index)]") })
        case (_, _): [place: self]
        }
    }

    private static func joined(_ changes: [[String: Self]]) -> [String: Self] { changes.reduce([:]) { held, changes in held.merging(changes) { _, change in change } } }

    internal func keeping(_ held: Self, readAs read: Self) -> Self {
        switch (held, read, self) {
        case _ where read == self: held
        case (.object(let held), .object(let read), .object(let made)) where ["effect", "stage", "source", "kind"].allSatisfy { tag in held[tag] == made[tag] }: .object(Self.kept(held, read, made))
        case (.array(let held), .array(let read), .array(let made)) where held.count == read.count:
            .array(
                made.indices.map { index -> Self in
                    let same: Self? = read.firstIndex(of: made[index]).map { same in held[same] }
                    return same ?? (made.count == held.count ? made[index].keeping(held[index], readAs: read[index]) : made[index])
                })
        case (_, _, _): self
        }
    }

    private static func kept(_ held: [String: Self], _ read: [String: Self], _ made: [String: Self]) -> [String: Self] {
        let unread: [String: Self] = held.filter { name, _ in read[name] == nil && made[name] == nil }
        let stated: [String: Self] = made.mapKeyedValues { name, value -> Self in
            switch (held[name], read[name]) {
            case (let held?, let read?): value.keeping(held, readAs: read)
            case (_, _): value
            }
        }
        return unread.merging(stated) { _, stated in stated }
    }
}

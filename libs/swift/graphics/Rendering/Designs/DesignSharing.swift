package import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

package protocol SharedPart: Codable, Hashable, Sendable {
    static var section: String { get }

    var stem: String { get }

    init(stating stated: JSONValue, by parts: DesignParts) throws(RenderingError)

    func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SharedPart {
    package init(stating stated: JSONValue, by parts: DesignParts) throws(RenderingError) { self = try parts.decoded(Self.self, from: stated, at: Self.section) }

    package func statement(by parts: DesignParts) throws(RenderingError) -> JSONValue { try parts.encoded(self) }
}

// --- [NAMES]

extension JSONValue {
    internal var mentions: Set<String> {
        switch self {
        case .string(let text): [text]
        case .object(let entries): entries.reduce(into: []) { held, entry in held.formUnion(entry.value.mentions.union(entry.key.contains(".") ? DesignPlace(entry.key).names : [])) }
        case .array(let list): list.reduce(into: []) { held, value in held.formUnion(value.mentions) }
        case .null, .bool, .integer, .unsignedInteger, .number: []
        }
    }

    internal func stating(_ name: String, _ entries: [String: Self]) -> Self {
        .object((self.entries ?? [:]).filter { held, _ in held != name }.merging(entries.isEmpty ? [:] : [name: .object(entries)]) { _, stated in stated })
    }

    private func renaming(_ name: String, to other: String) -> Self {
        switch self {
        case .string(name): .string(other)
        case .object(let entries): .object(entries.mapValues { value in value.renaming(name, to: other) })
        case .array(let list): .array(list.map { value in value.renaming(name, to: other) })
        case .null, .bool, .integer, .unsignedInteger, .number, .string: self
        }
    }

    internal func settled(since earlier: Self, by parts: DesignParts) -> Self {
        let (before, after) = (earlier.mentions, mentions)
        let left = parts.added.sorted { one, other in one.key < other.key }.flatMap { section, _ -> [(section: String, name: String)] in
            let names = (earlier[section]?.entries ?? [:]).keys.filter { name in before.contains(name) && !after.contains(name) && self[section]?[name] != nil }
            return names.sorted().map { name in (section: section, name: name) }
        }
        return left.first.map { left in replacing(left.name, in: left.section, by: parts).settled(since: earlier, by: parts) } ?? self
    }

    private func replacing(_ name: String, in section: String, by parts: DesignParts) -> Self {
        let (entries, stem) = (self[section]?.entries ?? [:], name.replacing(/_\d+$/, with: ""))
        let next: String? = (parts.added[section] ?? [:]).keys.sorted().first { added in entries[added] != nil && added.replacing(/_\d+$/, with: "") == stem }
        let kept: [String: Self] = entries.filter { other, _ in other != name && other != next }
        switch (next, next.flatMap { next in entries[next] }) {
        case (let next?, let made?):
            let held: Self? = parts.restated(name, in: section).flatMap { read in entries[name].map { held in made.keeping(held, readAs: read) } }
            return stating(section, kept.merging([name: held ?? made]) { _, made in made }).renaming(next, to: name)
        case (_, _): return stating(section, kept)
        }
    }
}

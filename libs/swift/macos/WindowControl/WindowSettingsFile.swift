internal import CasePathsCore
internal import Encoding
internal import Files
internal import Foundation
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

struct WindowSettingsFile: Sendable {
    private struct Field: Hashable {
        let value: JSONValue

        static func == (lhs: Self, rhs: Self) -> Bool { equal(lhs.value, rhs.value) }

        static func equal(_ lhs: JSONValue, _ rhs: JSONValue) -> Bool { compare(lhs, rhs, allowingReorder: false) }

        static func compare(_ lhs: JSONValue, _ rhs: JSONValue, allowingReorder: Bool) -> Bool {
            switch (lhs, rhs) {
            case (.string(let a), .string(let b)): UTF8Key(a) == UTF8Key(b)
            case (.array(let a), .array(let b)):
                a.count == b.count && (a.elementsEqual(b) { first, second in compare(first, second, allowingReorder: allowingReorder) } || allowingReorder && a != b && counts(a) == counts(b))
            case (.object(let a), .object(let b)):
                a.count == b.count && a.allSatisfy { key, field in
                    b.index(forKey: key).map { index in
                        UTF8Key(key) == UTF8Key(b[index].key) && compare(field, b[index].value, allowingReorder: allowingReorder)
                    } == true
                }
            default: lhs == rhs
            }
        }

        static func counts(_ values: [JSONValue]) -> [Self: Int] { Dictionary(grouping: values, by: Self.init).mapValues(\.count) }

        static func changesCase(from previous: [String: JSONValue], to edits: [String: JSONValue], over base: JSONValue?) -> Bool {
            let fields = base?.object ?? [:]
            return switch (edits["_tag"] ?? fields["_tag"], fields.first) {
            case (let tag?, _): tag != (previous["_tag"] ?? fields["_tag"]) || (previous["action"] ?? fields["action"]) != (edits["action"] ?? fields["action"])
            case (nil, let (key, value)?) where fields.count == 1 && value.object != nil && (previous[key] == .null || edits[key] == .null):
                !edits.contains { name, value in value.object != nil && previous[name]?.object != nil }
            default: false
            }
        }
    }

    struct Revision: Sendable {
        fileprivate let file: WindowSettingsFile
        fileprivate let base: JSONValue
        fileprivate let previous: JSONValue
        fileprivate let written: JSONValue
        let diagnostic: WindowControlError?

        func rollback() throws(WindowControlError) {
            let restoration = try file.storing {
                try file.stored().flatMap { current -> JSONValue? in
                    let restored = undoingChanges(in: current)
                    return Field.equal(restored, current) ? nil : restored
                }
            }
            try restoration.flatMap(file.write)?.raise()
        }

        private func undoingChanges(in current: JSONValue) -> JSONValue {
            func restored(_ value: JSONValue?, over before: JSONValue?, replacing after: JSONValue?, base: JSONValue?) -> JSONValue? {
                let previous = before?.object ?? [:]
                let applied = after?.object ?? [:]
                let written = after.map(Field.init)
                switch value {
                case _ where value.map(Field.init) == written: return before
                case .object(let current)? where before.map(Field.init) != written && (before == nil || before?.object != nil) && (after == nil || after?.object != nil)
                    && !Field.changesCase(from: previous, to: applied, over: base):
                    let keys = Set(current.keys).union(previous.keys).union(applied.keys)
                    return .object(Dictionary(uniqueKeysWithValues: keys.compactMap { key in
                        restored(current[key], over: previous[key], replacing: applied[key], base: base?[key]).map { (key, $0) }
                    }))
                default: return value
                }
            }
            return restored(current, over: previous, replacing: written, base: base) ?? .object([:])
        }
    }

    let path: FilePath
    let defaults: WindowSettings

    func load() throws(WindowControlError) -> (settings: WindowSettings, refused: JSONValue?)? {
        try storing { try stored().map { try readable($0, over: document(defaults)) } }
    }

    @discardableResult func save(_ settings: WindowSettings, excludingDisplays ids: Set<UUID> = []) throws(WindowControlError) -> Revision {
        let (base, previous, written) = try storing {
            let (diskDefaults, updated) = ids.isEmpty ? (defaults, settings) : (defaults.excludingDisplays(ids), settings.excludingDisplays(ids))
            let base = try document(diskDefaults)
            let current = try stored()
            let loaded = try current.map { try readable($0, over: base) }
            let prior = try loaded.flatMap { loaded in loaded.refused == nil ? nil : try document(loaded.settings) }
            func tree(_ value: WindowSettings) throws(any Error) -> JSONValue {
                let updated = try document(value)
                let patch = try base.patch(to: updated, comparingValuesBy: Field.equal).flatMap { changes(in: $0, from: base, over: base, defaults: diskDefaults, within: \.self) }
                return switch (loaded?.refused, patch) {
                case (nil, let edits): edits ?? .object([:])
                case (.object(let fields)?, let edits):
                    try joined(fields, with: edits, over: prior, previous: current, changes: prior?.patch(to: updated, comparingValuesBy: Field.equal)) ?? .object([:])
                case (let refused?, nil): refused
                case (.some, .some):
                    throw DecodingError.typeMismatch([String: JSONValue].self, .init(codingPath: [], debugDescription: "The stored settings cannot contain object edits."))
                }
            }
            let previous: JSONValue
            switch loaded?.settings {
            case let prior? where !ids.isEmpty:
                let persistable = prior.excludingDisplays(ids)
                previous = persistable == prior ? current ?? .object([:]) : try tree(persistable)
            default: previous = current ?? .object([:])
            }
            return try (base, previous, tree(updated))
        }
        return try Revision(file: self, base: base, previous: previous, written: written, diagnostic: write(written))
    }

    // --- [PERSISTENCE]

    private func stored() throws(FileError) -> JSONValue? { try JSONFile<JSONValue>(path.url, decoder: JSONDecoder(allowsJSON5: true)).read() }

    private func write(_ value: JSONValue) throws(WindowControlError) -> WindowControlError? {
        let bytes = try storing { try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encodeLine(value) }
        return try WindowControlError.replacing(path) { () throws(FileError) in try path.url.writeAtomically(bytes) }
    }

    private func storing<Value>(_ body: () throws(any Error) -> Value) throws(WindowControlError) -> Value {
        try WindowControlError.catching(body()) { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }
    }

    // --- [PATCHES]

    private func document(_ settings: WindowSettings) throws(CodingError) -> JSONValue { try JSONValue.object([:]).applying(JSONValue(encoding: settings)) }

    private func settings(from value: JSONValue) throws(CodingError) -> WindowSettings { try clamped(value.decoded()) }

    private func clamped(_ stated: WindowSettings) -> WindowSettings {
        var settings = stated
        settings.clamp()
        return settings
    }

    private func changes(in patch: JSONValue, from original: JSONValue?, over base: JSONValue, defaults: WindowSettings, within wrap: (JSONValue) -> JSONValue) -> JSONValue? {
        switch patch {
        case .object(let fields) where !fields.isEmpty:
            object(containing: fields.compactMapKeyedValues { key, value in
                changes(in: value, from: original?[key], over: base, defaults: defaults) { inner in wrap(.object([key: inner])) }
            })
        case .array where original.map({ Field.compare($0, patch, allowingReorder: true) }) == true
            && (try? settings(from: base.applying(wrap(patch)))) == defaults: nil
        default: patch
        }
    }

    private func joined(_ fields: [String: JSONValue], with patch: JSONValue?, over prior: JSONValue?, previous: JSONValue?, changes: JSONValue?) -> JSONValue? {
        switch (patch, changes) {
        case (nil, nil): return .object(fields)
        case (_, .null): return patch
        case (_, .object(let delta)) where Field.changesCase(from: previous?.object ?? [:], to: delta, over: prior): return patch
        case (.object, _), (nil, _):
            let edits = patch?.object ?? [:]
            let retained = fields.compactMapKeyedValues { key, field in
                switch field {
                case .object(let nested): joined(nested, with: edits[key], over: prior?[key], previous: previous?[key], changes: changes?[key])
                default: edits[key] ?? field
                }
            }
            return object(containing: edits.merging(retained) { _, value in value }) ?? patch
        default: return patch
        }
    }

    private func readable(_ patch: JSONValue, over base: JSONValue) throws(CodingError) -> (settings: WindowSettings, refused: JSONValue?) {
        func partition(_ patch: JSONValue, over held: JSONValue?, at path: [String]) -> (accepted: JSONValue?, refused: JSONValue?, decoded: WindowSettings?) {
            func read(_ candidate: JSONValue) -> (accepted: JSONValue?, refused: JSONValue?, decoded: WindowSettings?)? {
                let wrapped = path.reversed().reduce(candidate) { inner, key in .object([key: inner]) }
                do throws(CodingError) {
                    let stated: WindowSettings = try base.applying(wrapped).decoded()
                    let projected = try document(stated)
                    let (accepted, refused) = recognized(candidate, over: held, as: path.reduce(Optional(projected)) { value, key in value?[key] })
                    return (accepted, refused, path.isEmpty && refused == nil ? clamped(stated) : nil)
                } catch { return nil }
            }
            switch (read(patch), patch) {
            case (let result?, _): return result
            case (nil, .object(let fields)) where !fields.isEmpty:
                let removed = held?.object?.filter { fields[$0.key] == nil } ?? [:]
                let replaced = removed.mapValues { _ in JSONValue.null }.merging(fields) { _, stated in stated }
                switch removed.isEmpty ? nil : read(.object(replaced)) {
                case let result?: return (result.accepted, result.refused, nil)
                case nil where !path.isEmpty && (fields["_tag"] != nil || held?["_tag"] != nil): return (nil, patch, nil)
                case nil:
                    let parts = fields.mapKeyedValues { key, value in partition(value, over: held?[key], at: path + [key]) }
                    return (object(containing: parts.compactMapValues(\.accepted)), object(containing: parts.compactMapValues(\.refused)), nil)
                }
            case (nil, _): return (nil, patch, nil)
            }
        }
        let (accepted, refused, decoded) = partition(patch, over: base, at: [])
        return switch decoded {
        case let original?: (original, nil)
        case nil: (try settings(from: accepted.map(base.applying) ?? base), refused)
        }
    }

    private func object(containing fields: [String: JSONValue]) -> JSONValue? { fields.isEmpty ? nil : .object(fields) }

    private func recognized(_ patch: JSONValue, over base: JSONValue?, as value: JSONValue?, withinPayload: Bool = false) -> (accepted: JSONValue?, refused: JSONValue?) {
        switch (value, patch) {
        case (.object(let held)?, .object(let fields)):
            let payload = withinPayload || held["_tag"] != nil
            let parts = fields.mapKeyedValues { key, field in recognized(field, over: base?[key], as: held[key], withinPayload: payload) }
            let incomplete = payload && parts.contains { key, part in held[key] != nil && part.accepted == nil }
            let accepted = fields.isEmpty ? patch : object(containing: parts.compactMapValues(\.accepted))
            return incomplete ? (nil, patch) : (accepted, object(containing: parts.compactMapValues(\.refused)))
        case (.array(let held)?, .array(let fields))
        where held.count == fields.count
            && (zip(held, fields).allSatisfy { observed, field in recognized(field, over: nil, as: observed).refused == nil }
                || Field.counts(held) == Field.counts(fields)):
            return (patch, nil)
        case (_, .null) where base != nil || value == .null: return (patch, nil)
        case (_, .object), (_, .array), (_, .null), (nil, _), (.null?, _), (.object?, _), (.array?, _): return (nil, patch)
        default: return (patch, nil)
        }
    }
}

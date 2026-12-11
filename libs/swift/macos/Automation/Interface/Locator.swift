internal import Errors
package import AppKit
internal import Encoding
package import Foundation
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

package struct Locator: Codable, Hashable, Sendable {
    // --- [STEP]

    package struct Step: Codable, Hashable, Sendable {
        package enum Key: Codable, Hashable, Sendable {
            case identifier(value: String)
            case document(type: String, url: URL?)
            case label(value: String)
            case sole
            case members
            indirect case offset(from: Step?, by: Int)

            var isDocument: Bool {
                if case .document = self { true } else { false }
            }

            fileprivate var level: Int {
                switch self {
                    case .identifier: 0
                    case .document: 1
                    case .label: 2
                    case .sole: 3
                    case .members: 4
                    case .offset: 5
                }
            }

            package static func document(at url: URL) -> Self {
                .document(type: (UTType(filenameExtension: url.pathExtension, conformingTo: .item) ?? .item).identifier, url: url)
            }

            package static func label(folding text: String) -> Self? {
                let folded: String =
                    text
                    .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                    .filter { character in character.unicodeScalars.allSatisfy { scalar in !scalar.properties.isWhitespace } }
                return folded.isEmpty ? nil : .label(value: folded)
            }

            static func label(folding text: String, withholding withheld: (String) -> URL?) -> Self? {
                withheld(text).map(document(at:)) ?? label(folding: text)
            }
        }

        package enum Role: Codable, Hashable, Sendable {
            case element(NSAccessibility.Role)
            case pasteboard

            private static let pasteboardToken = String(describing: NSPasteboard.self)

            var token: String {
                switch self {
                    case .element(let role): role.rawValue
                    case .pasteboard: Self.pasteboardToken
                }
            }

            package init(from decoder: any Decoder) throws {
                let token: String = try decoder.singleValueContainer().decode(String.self)
                self = token == Self.pasteboardToken ? .pasteboard : .element(NSAccessibility.Role(rawValue: token))
            }

            package func encode(to encoder: any Encoder) throws {
                var token = encoder.singleValueContainer()
                try token.encode(self.token)
            }
        }

        package let role: Role
        package let key: Key

        package init(role: Role, key: Key) {
            self.role = role
            self.key = key
        }

        var stored: Self {
            let normalizedKey: Key =
                switch key {
                    case .document(let type, _): .document(type: type, url: nil)
                    case .offset(let from, let by): .offset(from: from?.stored, by: by)
                    case .identifier, .label, .sole, .members: key
                }
            return Self(role: role, key: normalizedKey)
        }
    }

    // --- [CONSTANTS]

    private static let encoder: JSONEncoder = JSONLines.encoder(sortedKeys: true)
    private static let decoder = JSONDecoder()

    // --- [PROPERTIES]

    package let steps: [Step]

    package init(steps: [Step]) {
        self.steps = steps
    }

    var positional: Bool {
        if case .offset = steps.last?.key { true } else { false }
    }

    var stored: Self {
        Self(steps: steps.map(\.stored))
    }

    // --- [OPERATIONS]

    func appending(_ step: Step) -> Self {
        Self(steps: steps + CollectionOfOne(step))
    }

    func text() throws(DomainError<AutomationReason>) -> String {
        do {
            return String(decoding: try Self.encoder.encode(stored.steps), as: UTF8.self)
        } catch {
            throw DomainError<AutomationReason>(subject: String(describing: Self.self), cause: error)
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var text = encoder.singleValueContainer()
        do {
            try text.encode(self.text())
        } catch {
            throw EncodingError.invalidValue(self, EncodingError.Context(codingPath: encoder.codingPath, debugDescription: error.localizedDescription, underlyingError: error))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Locator {
    package init(from decoder: any Decoder) throws {
        steps = try Self.decoder.decode([Step].self, from: Data(decoder.singleValueContainer().decode(String.self).utf8))
    }
}

extension Locator.Step {
    package static func distinguish(_ siblings: [(role: NSAccessibility.Role, keys: [Key])]) -> [Self] {
        let uniquelyKeyed: [Int: Self] = (0...4).reduce(into: (remaining: Array(siblings.indices), resolved: [Int: Self]())) { state, priority in
            guard !state.remaining.isEmpty else { return }
            let open: [(index: Int, step: Self)] = state.remaining.compactMap { index in
                siblings[index].keys
                    .first { key in key.level == priority }
                    .map { key in (index, Self(role: .element(siblings[index].role), key: key)) }
            }
            let counts: [Self: Int] = Dictionary(open.map { entry in (entry.step, 1) }, uniquingKeysWith: +)
            let matched = Dictionary(
                uniqueKeysWithValues: open.compactMap { entry in
                    counts[entry.step] == 1 ? (entry.index, entry.step) : nil
                }
            )
            state.resolved.merge(matched) { first, _ in first }
            state.remaining = state.remaining.filter { index in matched[index] == nil }
        }.resolved
        return Array(
            sequence(state: (index: siblings.startIndex, offsets: [NSAccessibility.Role: Int](), reference: Optional<Self>.none)) { state in
                guard state.index < siblings.endIndex else { return nil }
                defer { state.index += 1 }
                if let unique = uniquelyKeyed[state.index] {
                    state.reference = unique
                    state.offsets = [:]
                    return unique
                }
                let role = siblings[state.index].role
                let offset = (state.offsets[role] ?? 0) + 1
                state.offsets[role] = offset
                return Self(role: .element(role), key: .offset(from: state.reference, by: offset))
            }
        )
    }
}

internal import Errors
package import AppKit
internal import CasePaths
internal import Encoding
package import Foundation
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

package struct Locator: Codable, Hashable, Sendable {
    // --- [STEP]

    package struct Step: Codable, Hashable, Sendable {
        @CasePathable package enum Key: Codable, Hashable, Sendable {
            case identifier(value: String)
            case document(type: String, url: URL?)
            case label(value: String)
            case sole
            case members
            indirect case offset(from: Step?, by: Int)

            static func document(at url: URL) -> Self { .document(type: (UTType(filenameExtension: url.pathExtension, conformingTo: .item) ?? .item).identifier, url: url) }

            static func label(folding text: String) -> Self? {
                let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).filter { character in !character.isWhitespace }
                return folded.isEmpty ? nil : .label(value: folded)
            }

            static func label(folding text: String, withholding withheld: (String) -> URL?) -> Self? { withheld(text).map(document(at:)) ?? label(folding: text) }
        }

        package enum Role: RawRepresentable, Codable, Hashable, Sendable {
            case element(NSAccessibility.Role)
            case pasteboard

            private static let pasteboardName = String(describing: NSPasteboard.self)

            package init(rawValue: String) { self = rawValue == Self.pasteboardName ? .pasteboard : .element(NSAccessibility.Role(rawValue: rawValue)) }

            package var rawValue: String {
                switch self {
                case .element(let role): role.rawValue
                case .pasteboard: Self.pasteboardName
                }
            }
        }

        package let role: Role
        package let key: Key

        var stored: Self {
            let normalized: Key =
                switch key {
                case .document(let type, _): .document(type: type, url: nil)
                case .offset(let from, let by): .offset(from: from?.stored, by: by)
                case .identifier, .label, .sole, .members: key
                }
            return Self(role: role, key: normalized)
        }

        static func distinguish(_ siblings: [(role: NSAccessibility.Role, keys: [Key])]) -> [Self] {
            let unique: [Int: Self] = Key.allCasePaths.reduce(into: [:]) { resolved, path in
                let open: [(Self, Int?)] = siblings.indices.filter { index in resolved[index] == nil }.compactMap { index in
                    siblings[index].keys.first { key in key.case == path }.map { key in (Self(role: .element(siblings[index].role), key: key), index) }
                }
                resolved.merge(Dictionary(open) { _, _ in nil }.compactMap { step, index in index.map { position in (position, step) } }) { first, _ in first }
            }
            return siblings.indices.reduce(into: (steps: [Self](), reference: Self?.none, offsets: [NSAccessibility.Role: Int]())) { walk, index in
                let role = siblings[index].role
                (walk.reference, walk.offsets) =
                    switch unique[index] {
                    case let step?: (step, [:])
                    case nil: (walk.reference, walk.offsets.merging([role: 1], uniquingKeysWith: +))
                    }
                walk.steps.append(unique[index] ?? Self(role: .element(role), key: .offset(from: walk.reference, by: walk.offsets[role, default: 0])))
            }.steps
        }
    }

    // --- [CONSTANTS]

    private static let encoder: JSONEncoder = JSONLines.encoder(keyOrder: .sorted)
    private static let decoder = JSONDecoder()

    // --- [PROPERTIES]

    package let steps: [Step]

    var positional: Bool { steps.last?.key.is(\.offset) == true }

    var stored: Self { Self(steps: steps.map(\.stored)) }

    private var json: String { get throws { String(decoding: try Self.encoder.encode(stored.steps), as: UTF8.self) } }

    // --- [OPERATIONS]

    func appending(_ step: Step) -> Self { Self(steps: steps + CollectionOfOne(step)) }

    func text() throws(DomainError<AutomationReason>) -> String { try DomainError<AutomationReason>.catching(subject: String(describing: Self.self)) { try json } }

    package func encode(to encoder: any Encoder) throws { try json.encode(to: encoder) }
}

extension Locator { package init(from decoder: any Decoder) throws { steps = try Self.decoder.decode([Step].self, from: Data(String(from: decoder).utf8)) } }

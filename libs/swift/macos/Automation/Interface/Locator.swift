import AppKit
import CasePaths
import Encoding
import Foundation
import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

package struct Locator: Codable, Hashable, Sendable {
    struct Step: Codable, Hashable, Sendable {
        @CasePathable
        enum Key: Codable, Hashable, Sendable {
            case identifier(value: String)
            case document(type: String, url: URL?)
            case label(value: String)
            case sole
            case members
            indirect case offset(from: Step?, by: Int)

            static func document(at url: URL) -> Self { .document(type: (UTType(filenameExtension: url.pathExtension, conformingTo: .item) ?? .item).identifier, url: url) }

            static func label(folding text: String) -> Self? {
                let folded: String = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).filter { character in
                    !character.isPunctuation && !character.isWhitespace
                }
                return folded.isEmpty ? nil : .label(value: folded)
            }

            func redacting(_ named: [(name: String, url: URL)]) -> Self {
                let text: String? =
                    switch self {
                        case .identifier(let value): Self.label(folding: value)?[case: \.label]
                        case .label(let value): value
                        case .document, .sole, .members, .offset: nil
                    }
                let held: URL? = text.flatMap { (text: String) -> URL? in named.first { (entry: (name: String, url: URL)) -> Bool in text.contains(entry.name) }?.url }
                return held.map(Self.document(at:)) ?? self
            }
        }

        enum Role: Codable, Hashable, Sendable {
            case element(NSAccessibility.Role)
            case pasteboard

            private static let pasteboardToken = String(describing: NSPasteboard.self)

            var token: String {
                switch self {
                    case .element(let role): role.rawValue
                    case .pasteboard: Self.pasteboardToken
                }
            }

            init(from decoder: any Decoder) throws {
                let token: String = try decoder.singleValueContainer().decode(String.self)
                self = token == Self.pasteboardToken ? .pasteboard : .element(NSAccessibility.Role(rawValue: token))
            }

            func encode(to encoder: any Encoder) throws {
                var token = encoder.singleValueContainer()
                try token.encode(self.token)
            }
        }

        let role: Role
        let key: Key

        var stored: Self {
            switch key {
                case .document(let type, _): Self(role: role, key: .document(type: type, url: nil))
                case .offset(let from, let by): Self(role: role, key: .offset(from: from?.stored, by: by))
                case .identifier, .label, .sole, .members: self
            }
        }

        static func distinguish(_ siblings: [(role: NSAccessibility.Role, keys: [Key])]) -> [Self] {
            let keyed: [Int: Self] = Key.allCasePaths.reduce(into: [:]) { keyed, level in
                let open: [(index: Int, step: Self)] = siblings.indices.compactMap { (index: Int) -> (index: Int, step: Self)? in
                    guard keyed[index] == nil, let key = siblings[index].keys.first(where: { (key: Key) -> Bool in key.is(level) }) else { return nil }
                    return (index: index, step: Self(role: .element(siblings[index].role), key: key))
                }
                let counts: [Self: Int] = Dictionary(open.map { entry in (entry.step, 1) }, uniquingKeysWith: +)
                for entry in open where counts[entry.step] == 1 { keyed[entry.index] = entry.step }
            }
            return siblings.indices.reduce(into: (steps: [Self](), reference: Self?.none, offsets: [NSAccessibility.Role: Int]())) { walk, index in
                let role: NSAccessibility.Role = siblings[index].role
                switch keyed[index] {
                    case .some(let step):
                        walk.steps.append(step)
                        walk.reference = step
                        walk.offsets = [:]
                    case .none:
                        walk.offsets[role, default: 0] += 1
                        walk.steps.append(Self(role: .element(role), key: .offset(from: walk.reference, by: walk.offsets[role, default: 0])))
                }
            }.steps
        }
    }

    private static let encoder: JSONEncoder = .jsonLines
    private static let decoder = JSONDecoder()

    let steps: [Step]

    var positional: Bool { if case .offset = steps.last?.key { true } else { false } }

    var stored: Self { Self(steps: steps.map(\.stored)) }

    func appending(_ step: Step) -> Self { Self(steps: steps + CollectionOfOne(step)) }

    func text() throws(ApplicationFailure) -> String {
        do {
            return String(decoding: try Self.encoder.encode(stored.steps), as: UTF8.self)
        } catch {
            throw ApplicationFailure(subject: "Address of \(steps.map(\.role.token).joined(separator: " > "))", reason: .foundation(error as NSError))
        }
    }

    package func encode(to encoder: any Encoder) throws {
        var text = encoder.singleValueContainer()
        try text.encode(self.text())
    }
}

extension Locator {
    package init(from decoder: any Decoder) throws { steps = try Self.decoder.decode([Step].self, from: Data(decoder.singleValueContainer().decode(String.self).utf8)) }
}

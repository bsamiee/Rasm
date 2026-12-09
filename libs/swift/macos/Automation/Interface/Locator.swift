import AppKit
import Encoding
import Foundation
import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

package struct Locator: Codable, Hashable, Sendable {
    struct Step: Codable, Hashable, Sendable {
        enum Key: Codable, Hashable, Sendable {
            case identifier(value: String)
            case document(type: String, url: URL?)
            case label(value: String)
            case sole
            case members
            indirect case offset(from: Step?, by: Int)

            var isDocument: Bool { if case .document = self { true } else { false } }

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

            static func document(at url: URL) -> Self { .document(type: (UTType(filenameExtension: url.pathExtension, conformingTo: .item) ?? .item).identifier, url: url) }

            static func label(folding text: String) -> Self? {
                let folded: String = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).filter { character in
                    !character.isPunctuation && !character.isWhitespace
                }
                return folded.isEmpty ? nil : .label(value: folded)
            }

            static func label(folding text: String, withholding withheld: (String) -> URL?) -> Self? { withheld(text).map(document(at:)) ?? label(folding: text) }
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
            var keyed: [Int: Self] = [:]
            keyed.reserveCapacity(siblings.count)
            for level in 0..<5 {
                var open: [(index: Int, step: Self)] = []
                for index in siblings.indices where keyed[index] == nil {
                    guard let key = siblings[index].keys.first(where: { key in key.level == level }) else { continue }
                    open.append((index: index, step: Self(role: .element(siblings[index].role), key: key)))
                }
                if open.isEmpty { continue }
                let counts: [Self: Int] = Dictionary(open.map { entry in (entry.step, 1) }, uniquingKeysWith: +)
                for entry in open where counts[entry.step] == 1 { keyed[entry.index] = entry.step }
                if keyed.count == siblings.count { break }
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

    private static let encoder: JSONEncoder = JSONLines.encoder(sortedKeys: true)
    private static let decoder = JSONDecoder()

    let steps: [Step]

    var positional: Bool { if case .offset = steps.last?.key { true } else { false } }

    var stored: Self { Self(steps: steps.map(\.stored)) }

    func appending(_ step: Step) -> Self { Self(steps: steps + CollectionOfOne(step)) }

    func text() throws(AutomationError) -> String {
        do {
            return String(decoding: try Self.encoder.encode(stored.steps), as: UTF8.self)
        } catch {
            throw AutomationError(subject: "Address of \(steps.map(\.role.token).joined(separator: " > "))", reason: .foundation(error as NSError))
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

internal import Algorithms
public import AppKit
internal import CasePaths
internal import Encoding
internal import Foundation
internal import UniformTypeIdentifiers
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct Locator: Codable, Hashable, Sendable {
    public enum Selector: Sendable {
        case identifier(String)
        case label(String)
        case sole
        case occurrence(Int)
    }

    struct PrivateNames: Sendable {
        static var account: [(name: String, owner: URL)] {
            let user = ApplicationSession.Account.current
            let home = URL(filePath: user.homedir, directoryHint: .isDirectory)
            return [home.lastPathComponent, user.username, user.fullName].map { name in (name, home) }
        }

        private let names: [(words: [Substring], owner: URL)]

        init(_ names: [(name: String, owner: URL)]) {
            self.names = names.map { name, owner in (name.comparableWords, owner) }.filter { name in !name.words.isEmpty }.sorted { first, second in first.words.count > second.words.count }
        }

        init(documents: some Sequence<URL>, account: [(name: String, owner: URL)]) {
            self.init(documents.filter(\.isFileURL).map { url in (url.deletingPathExtension().lastPathComponent, url) } + account)
        }

        func owner(in text: String) -> URL? {
            let shown = text.comparableWords
            return names.first { name in shown.contains(name.words) }?.owner
        }
    }

    struct Step: Codable, Hashable, Sendable {
        @CasePathable @dynamicMemberLookup enum Key: Codable, Hashable, Sendable {
            case attribute(name: String)
            case identifier(value: String)
            case document(type: String, url: URL?)
            case label(value: String)
            case sole
            case members
            indirect case offset(from: Step?, by: Int)

            static func document(at url: URL) -> Self { .document(type: (UTType(filenameExtension: url.pathExtension, conformingTo: .item) ?? .item).identifier, url: url) }

            static func label(folding text: String, withholding names: PrivateNames = PrivateNames([])) -> Self? {
                let folded = text.comparable.filter { character in !character.isWhitespace }
                return names.owner(in: text).map(document(at:)) ?? (folded.isEmpty ? nil : Self.label(value: folded))
            }
        }

        enum Role: RawRepresentable, Codable, Hashable, Sendable {
            case element(NSAccessibility.Role)
            case pasteboard

            private static let pasteboardName = String(describing: NSPasteboard.self)

            init(rawValue: String) { self = rawValue == Self.pasteboardName ? .pasteboard : .element(NSAccessibility.Role(rawValue: rawValue)) }

            var rawValue: String {
                switch self {
                case .element(let role): role.rawValue
                case .pasteboard: Self.pasteboardName
                }
            }
        }

        let role: Role
        let key: Key

        var stored: Self {
            let normalized: Key =
                switch key {
                case .document(let type, _): .document(type: type, url: nil)
                case .offset(let from, let by): .offset(from: from?.stored, by: by)
                case .attribute, .identifier, .label, .sole, .members: key
                }
            return Self(role: role, key: normalized)
        }

        static func distinguish(_ siblings: [(role: NSAccessibility.Role, keys: [Key])], reserved: Set<Self> = []) -> [Self] {
            let unique: [Int: Self] = Key.allCasePaths.reduce(into: [:]) { (resolved: inout [Int: Self], path: PartialCaseKeyPath<Key>) in
                let open: [Self: Int?] = Dictionary(
                    siblings.indices.filter { index in resolved[index] == nil }.compactMap { index in
                        siblings[index].keys.first { key in key.case == path }.flatMap { key in
                            let step = Self(role: .element(siblings[index].role), key: key)
                            return reserved.contains(step) ? nil : (step, Int?.some(index))
                        }
                    }
                ) { _, _ in nil }
                resolved.merge(open.compactMap { step, index in index.map { index in (index, step) } }) { first, _ in first }
            }
            let walks = siblings.indices.reductions((reference: Self?.none, offsets: [NSAccessibility.Role: Int]())) {
                (walk: (reference: Self?, offsets: [NSAccessibility.Role: Int]), index: Int) -> (reference: Self?, offsets: [NSAccessibility.Role: Int]) in
                switch unique[index] {
                case let step?: return (step, [:])
                case nil:
                    let role = siblings[index].role
                    let next =
                        sequence(first: walk.offsets[role, default: 0] + 1) { count in count + 1 }.first { count in
                            !reserved.contains(Self(role: .element(role), key: .offset(from: walk.reference, by: count)))
                        } ?? (walk.offsets[role, default: 0] + 1)
                    return (walk.reference, walk.offsets.merging([role: next]) { _, updated in updated })
                }
            }
            return zip(siblings.indices, walks.dropFirst()).map { index, walk in
                unique[index] ?? Self(role: .element(siblings[index].role), key: .offset(from: walk.reference, by: walk.offsets[siblings[index].role, default: 0]))
            }
        }
    }

    private static let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
    private static let decoder = JSONDecoder()

    let steps: [Step]

    public init() { steps = [] }

    init(steps: [Step]) { self.steps = steps }

    init(text: String) throws(any Error) { steps = try Self.decoder.decode([Step].self, from: Data(text.utf8)) }

    public init(from decoder: any Decoder) throws(any Error) { try self.init(text: String(from: decoder)) }

    var positional: Bool { steps.last?.key.offset != nil }

    var stored: Self { Self(steps: steps.map(\.stored)) }

    private var json: String { get throws(any Error) { String(decoding: try Self.encoder.encode(stored.steps), as: UTF8.self) } }

    public func appending(_ role: NSAccessibility.Role, matching selector: Selector) throws(AutomationError) -> Self {
        let key: Step.Key =
            switch selector {
            case .identifier(let identifier): .identifier(value: identifier)
            case .label(let label):
                switch Step.Key.label(folding: label) {
                case let label?: label
                case nil: throw .invalidValue(.text(label))
                }
            case .sole: .sole
            case .occurrence(let index) where index > 0: .offset(from: nil, by: index)
            case .occurrence(let index): throw .invalidValue(.number(Double(index)))
            }
        return appending(Step(role: .element(role), key: key))
    }

    func appending(_ step: Step) -> Self { Self(steps: steps + CollectionOfOne(step)) }

    func text() throws(AutomationError) -> String { try AutomationError.catching { try json } }

    public func encode(to encoder: any Encoder) throws(any Error) { try json.encode(to: encoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension String {
    fileprivate var comparable: String { folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }

    fileprivate var comparableWords: [Substring] { comparable.split { character in !character.isLetter && !character.isNumber } }
}

internal import Algorithms
internal import AppIntents
internal import Concurrency
internal import Encoding
internal import Files
internal import Foundation
internal import OrderedCollections
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension Installation {
    public struct AppIntent: Encodable, Hashable, Sendable {
        public struct Parameter: Codable, Hashable, Sendable {
            public let name: String
            public let isOptional: Bool
        }

        public enum Mode: String, CaseIterable, Encodable, Sendable {
            case background
            case immediate
            case deferred
            case dynamic

            var option: IntentModes {
                switch self {
                case .background: .background
                case .immediate: .foreground(.immediate)
                case .deferred: .foreground(.deferred)
                case .dynamic: .foreground(.dynamic)
                }
            }
        }

        public let identifier: String
        public let title: String?
        public let openAppWhenRun: Bool?
        public let supportedModes: [Mode]?
        public let parameters: [Parameter]
    }
}

extension Installation.AppIntent {
    private init(_ action: Extract.Action, of owner: Bundle) {
        let modes = action.supportedModes.map(IntentModes.init(rawValue:))
        self.init(
            identifier: action.identifier, title: action.title.map { title in owner.localizedString(forKey: title.key, value: title.defaultValue, table: title.table) },
            openAppWhenRun: action.openAppWhenRun, supportedModes: modes.map { modes in Mode.allCases.filter { mode in modes.isSuperset(of: mode.option) } }, parameters: action.parameters)
    }

    static func declared(by application: Bundle) throws(ApplicationError) -> [Self] {
        let decoder = JSONDecoder()
        let folders = [application.builtInPlugInsURL, application.bundleURL.appending(components: "Contents", "Extensions", directoryHint: .isDirectory)].compactMap(\.self)
        let extensions = try folders.map { folder throws(ApplicationError) in try applicationExtensions(in: folder) }.joined()
        let owners = OrderedDictionary(([application] + extensions).map { owner in (location(of: owner), owner) }) { first, _ in first }
        let batches = sequence(state: (owners: owners, next: 0)) { state -> Result<[Self], ApplicationError>? in
            state.owners.values.elements.dropFirst(state.next).first.map { owner in
                state.next += 1
                return Result { () throws(ApplicationError) in
                    try ApplicationError.checkCancellation()
                    let extracts = try Extract.read(owner, by: decoder)
                    let folders = [owner, application].flatMap { bundle in [bundle.privateFrameworksURL, bundle.sharedFrameworksURL].compactMap(\.self) }
                    let included = extracts.flatMap { extract in extract.includes ?? [] }.compactMap { include -> Bundle? in
                        let digits = include.prefix(while: \.isNumber)
                        let length = Int(digits) ?? 0
                        let bytes = include.dropFirst(digits.count).utf8.prefix(length)
                        return String(validating: bytes, as: UTF8.self).flatMap { name in
                            bytes.count == length && !name.isEmpty && !name.contains("/") && !name.contains("\0") && name != "." && name != ".."
                                ? folders.lazy.compactMap { folder in Bundle(url: folder.appending(component: name).appendingPathExtension(for: .framework)) }.first : nil
                        }
                    }
                    state.owners.merge(included.map { framework in (location(of: framework), framework) }) { known, _ in known }
                    let actions = extracts.flatMap { extract in (extract.actions ?? [:]).sorted { first, second in first.key < second.key }.map(\.value) }
                    return actions.sorted { first, second in first.identifier < second.identifier }.map { action in Self(action, of: owner) }
                }
            }
        }
        return try OrderedSet(batches.map { batch throws(ApplicationError) in try batch.get() }.joined()).elements
    }

    private static func location(of bundle: Bundle) -> URL { Installation.resolvedDirectory(bundle.bundleURL) }

    private static func applicationExtensions(in folder: URL) throws(ApplicationError) -> [Bundle] {
        try ApplicationError.catching {
            let entries = try FileError.ifPresent(folder) { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentTypeKey]) } ?? []
            return try entries.filter { entry in try entry.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .applicationExtension) == true }.sorted { first, second in
                first.lastPathComponent < second.lastPathComponent
            }.compactMap { entry in Bundle(url: entry) }
        }
    }
}

private struct Extract: Decodable {
    struct Action: Decodable {
        struct Title: Decodable {
            let key: String
            let table: String?
            let defaultValue: String?
        }

        let identifier: String
        let title: Title?
        let openAppWhenRun: Bool?
        let supportedModes: Int?
        let parameters: [Installation.AppIntent.Parameter]

        private enum CodingKeys: CodingKey {
            case identifier
            case title
            case openAppWhenRun
            case supportedModes
            case parameters
        }

        init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            identifier = try fields.decode(forKey: .identifier)
            title = try fields.decode(forKey: .title)
            openAppWhenRun = try fields.decode(forKey: .openAppWhenRun)
            supportedModes = try fields.decode(forKey: .supportedModes)
            parameters = try fields.decode(forKey: .parameters, default: [])
        }
    }

    let actions: [String: Action]?
    let includes: [String]?

    static func read(_ owner: Bundle, by decoder: JSONDecoder) throws(ApplicationError) -> [Self] {
        try ["extract.actionsdata", "extract.packagedata"].compactMap { name in owner.resourceURL?.appending(components: "Metadata.appintents", name) }.map { file throws(ApplicationError) in
            try ApplicationError.catching { try file.contents().map { data in try decoder.decode(Self.self, from: data) } }
        }.compactMap(\.self)
    }
}

internal import Algorithms
internal import AppIntents
internal import Concurrency
internal import CoreFoundation
internal import Encoding
internal import Files
internal import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import System
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

extension Installation {
    @MemberwiseInit(optionalsDefaultNil: true) public struct AppIntent: Encodable, Hashable, Sendable {
        @MemberwiseInit(optionalsDefaultNil: true) public struct Parameter: Codable, Hashable, Sendable {
            public let name: String
            public let isOptional: Bool
            public let title: String?
            public let description: String?
            public let isInput: Bool?
        }

        public enum Mode: String, CaseIterable, Encodable, Sendable {
            case background
            case immediate
            case deferred
            case dynamic

            fileprivate var option: IntentModes {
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
        public let description: String?
        public let category: String?
        public let searchKeywords: [String]?
        public let resultValueName: String?
        public let isDiscoverable: Bool?
        public let isAssistantOnly: Bool?
        public let openAppWhenRun: Bool?
        public let supportedModes: [Mode]?
        public let parameters: [Parameter]
    }
}

extension Installation.AppIntent {
    private init(_ action: Extract.Action, localizing localized: (Extract.Text) throws(ApplicationError) -> String) throws(ApplicationError) {
        try ApplicationError.checkCancellation()
        let modes = action.supportedModes.map(IntentModes.init(rawValue:))
        let description = action.descriptionMetadata
        let parameters = try action.parameters.map { parameter throws(ApplicationError) in
            try Parameter(
                name: parameter.name, isOptional: parameter.isOptional, title: parameter.title.map(localized), description: parameter.parameterDescription.map(localized), isInput: parameter.isInput)
        }
        try self.init(
            identifier: action.identifier, title: action.title.map(localized), description: description?.descriptionText.map(localized), category: description?.categoryName.map(localized),
            searchKeywords: description?.searchKeywords?.map(localized), resultValueName: description?.resultValueName.map(localized),
            isDiscoverable: action.visibilityMetadata?.isDiscoverable ?? action.isDiscoverable, isAssistantOnly: action.visibilityMetadata?.assistantOnly, openAppWhenRun: action.openAppWhenRun,
            supportedModes: modes.map { modes in Mode.allCases.filter { modes.isSuperset(of: $0.option) } }, parameters: parameters)
    }

    static func declared(by application: Bundle, in installation: Installation) throws(ApplicationError) -> [Self] {
        try ApplicationError.checkCancellation()
        let decoder = JSONDecoder()
        lazy var preferences = Installation.preferredLanguages(for: installation.identifier)
        let folders = [application.builtInPlugInsURL, installation.contents.appending(component: "Extensions", directoryHint: .isDirectory)].compacted().uniqued()
        let extensions = try ApplicationError.catching {
            try folders.flatMap { folder in
                let entries = try FileError.ifPresent(folder) { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentTypeKey]) } ?? []
                let plugins = try entries.filter { try $0.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .applicationExtension) == true }
                return plugins.sorted { first, second in first.lastPathComponent < second.lastPathComponent }.compactMap { Bundle(url: $0) }
            }
        }
        func record(_ bundle: Bundle, inheriting roots: [URL]? = nil) -> (URL, (bundle: Bundle, inherited: [URL]?)) { (Installation.resolvedDirectory(bundle.bundleURL), (bundle, roots)) }
        func frameworks(in owner: Bundle) -> [URL] { [owner.privateFrameworksURL, owner.sharedFrameworksURL].compactMap(\.self) }
        lazy var applicationFrameworks = frameworks(in: application)
        let owners = OrderedDictionary(chain(CollectionOfOne(application), extensions).lazy.map { record($0) }) { first, _ in first }
        let batches = sequence(state: (owners: owners, next: 0)) { state -> Result<[Self], ApplicationError>? in
            state.owners.values.dropFirst(state.next).first.map { owner, inherited in
                state.next += 1
                return Result { () throws(ApplicationError) in
                    try ApplicationError.checkCancellation()
                    let folder = owner.resourceURL?.appending(component: "Metadata.appintents", directoryHint: .isDirectory)
                    let extracts = try ApplicationError.catching {
                        try ["extract.actionsdata", "extract.packagedata"].compactMap { name in
                            try folder?.appending(component: name, directoryHint: .notDirectory).contents().map { try decoder.decode(Extract.self, from: $0) }
                        }
                    }
                    lazy var roots = owner === application ? applicationFrameworks : OrderedSet(frameworks(in: owner) + (inherited ?? applicationFrameworks)).elements
                    let included = extracts.compactMap(\.includes).joined().compactMap(Extract.module).uniqued().compactMap { name in
                        roots.firstNonNil { folder in
                            let url = folder.appending(component: name, directoryHint: .isDirectory).appendingPathExtension(for: .framework)
                            return Bundle(url: url).map { record($0, inheriting: applicationFrameworks.contains(folder) ? nil : roots) }
                        }
                    }
                    state.owners.merge(included) { known, _ in known }
                    lazy var developmentRegion =
                        owner === application
                        ? installation.developmentRegion
                        : (CFBundleCopyInfoDictionaryInDirectory(owner.bundleURL as CFURL) as? [String: Any])?[kCFBundleDevelopmentRegionKey as String] as? String ?? installation.developmentRegion
                    var tables: OrderedDictionary<String, (String) throws(ApplicationError) -> String?> = [:]
                    func localized(_ text: Extract.Text) throws(ApplicationError) -> String {
                        let name = text.table.flatMap { $0.isEmpty ? nil : $0 } ?? "Localizable"
                        let lookup = tables.updateValue(
                            forKey: name, default: Installation.StringTable(name, in: owner.bundleURL, preferences: preferences).lookup(developmentRegion: developmentRegion)
                        ) { $0 }
                        return try lookup(text.key) ?? text.defaultValue.flatMap { $0.isEmpty ? nil : $0 } ?? text.key
                    }
                    let actions = extracts.compactMap(\.actions).joined().sorted { left, right in (left.value.identifier, left.key) < (right.value.identifier, right.key) }
                    return try actions.map { entry throws(ApplicationError) in try Self(entry.value, localizing: localized) }
                }
            }
        }
        return try OrderedSet(batches.map { batch throws(ApplicationError) in try batch.get() }.joined()).elements
    }
}

private struct Extract: Decodable {
    struct Text: Codable {
        let key: String
        let table: String?
        let defaultValue: String?

        init(from decoder: any Decoder) throws(any Error) {
            let item = try decoder.container(keyedBy: CodingKeys.self)
            let fields = try item.contains(.key) ? item : decoder.container(keyedBy: StringCodingKey.self).nestedContainer(keyedBy: CodingKeys.self, forKey: "title")
            (key, table, defaultValue) = try (fields.decode(forKey: .key), fields.decode(forKey: .table), fields.decode(forKey: .defaultValue))
        }
    }

    @DefaultedCodable struct Action {
        struct Description: Codable {
            let descriptionText: Text?
            let categoryName: Text?
            let searchKeywords: [Text]?
            let resultValueName: Text?
        }

        struct Visibility: Codable {
            let isDiscoverable: Bool?
            let assistantOnly: Bool?
        }

        struct Parameter: Codable {
            let name: String
            let isOptional: Bool
            let title: Text?
            let parameterDescription: Text?
            let isInput: Bool?
        }

        let identifier: String
        let title: Text?
        let descriptionMetadata: Description?
        let visibilityMetadata: Visibility?
        let isDiscoverable: Bool?
        let openAppWhenRun: Bool?
        let supportedModes: Int?
        var parameters: [Parameter] = []
    }

    let actions: [String: Action]?
    let includes: [String]?

    static func module(_ include: String) -> String? {
        let symbol = include.trimmingPrefix("$s")
        let digits = symbol.prefix(while: \.isNumber)
        let length = Int(digits) ?? 0
        let bytes = symbol[digits.endIndex...].utf8.prefix(length)
        return String(validating: bytes, as: UTF8.self).flatMap { name in
            let component = FilePath.Component(name)
            return component?.kind == .regular && component?.string.utf8.count == length ? name : nil
        }
    }
}

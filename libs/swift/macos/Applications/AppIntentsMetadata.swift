internal import Algorithms
internal import AppIntents
internal import Encoding
internal import Files
internal import Foundation
internal import OrderedCollections
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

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
    }

    let actions: [String: Action]?
    let includes: [String]?
}

extension Installation {
    package struct AppIntent: Encodable, Hashable, Sendable {
        package struct Parameter: Codable, Hashable, Sendable {
            package let name: String
            package let isOptional: Bool
        }

        package enum Mode: String, CaseIterable, Encodable, Sendable {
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

        package let identifier: String
        package let title: String?
        package let openAppWhenRun: Bool
        package let supportedModes: [Mode]
        package let parameters: [Parameter]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation.AppIntent {
    static func declared(by application: Bundle) throws(ApplicationError) -> [Self] {
        let frameworks = [application.privateFrameworksURL, application.sharedFrameworksURL].compactMap(\.self)
        let extensions: [Bundle] = try [application.builtInPlugInsURL, application.bundleURL.appending(components: "Contents", "Extensions", directoryHint: .isDirectory)].compactMap(\.self).map {
            (folder: URL) throws(ApplicationError) -> [URL] in
            try ApplicationError.catching {
                try (folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentTypeKey]) } ?? []).filter {
                    (entry: URL) throws(any Error) -> Bool in try entry.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .applicationExtension) == true
                }.sorted { (first: URL, second: URL) -> Bool in first.lastPathComponent < second.lastPathComponent }
            }
        }.joined().compactMap { (entry: URL) -> Bundle? in Bundle(url: entry) }
        let batches = sequence(state: (owners: OrderedSet([application] + extensions), next: 0)) { (state: inout (owners: OrderedSet<Bundle>, next: Int)) -> Result<[Self], ApplicationError>? in
            state.owners.elements.dropFirst(state.next).first.map { owner in
                state.next += 1
                return Result { () throws(ApplicationError) -> [Self] in
                    let extracts: [Extract] = try ["extract.actionsdata", "extract.packagedata"].compactMap { name in owner.resourceURL?.appending(components: "Metadata.appintents", name) }.map {
                        file throws(ApplicationError) -> Extract? in try ApplicationError.catching { try file.ifPresent { try JSONDecoder().decode(Extract.self, from: Data(contentsOf: file)) } }
                    }.compactMap(\.self)
                    state.owners.append(
                        contentsOf: extracts.flatMap { extract in extract.includes ?? [] }.compactMap { include in
                            Int(include.prefix(while: \.isNumber)).flatMap { length in
                                frameworks.firstNonNil { folder in Bundle(url: folder.appending(component: include.drop(while: \.isNumber).prefix(length)).appendingPathExtension(for: .framework)) }
                            }
                        })
                    return extracts.flatMap { extract in (extract.actions ?? [:]).values }.sorted(using: KeyPathComparator(\.identifier)).map { action in
                        let modes = IntentModes(rawValue: action.supportedModes ?? 0)
                        return Self(
                            identifier: action.identifier, title: action.title.map { title in owner.localizedString(forKey: title.key, value: title.defaultValue, table: title.table) },
                            openAppWhenRun: action.openAppWhenRun ?? !modes.subtracting(.background).isEmpty, supportedModes: Mode.allCases.filter { mode in modes.isSuperset(of: mode.option) },
                            parameters: action.parameters)
                    }
                }
            }
        }
        return try OrderedSet(batches.map { batch throws(ApplicationError) in try batch.get() }.joined()).elements
    }
}

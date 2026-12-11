internal import Errors
internal import Files
internal import Foundation
internal import OrderedCollections
internal import UniformTypeIdentifiers

// --- [MODELS] --------------------------------------------------------------------------

private struct ActionsData: Decodable {
    struct LocalizedString: Decodable {
        let key: String
        let table: String?
        let defaultValue: String?
    }

    struct Action: Decodable {
        let identifier: String
        let title: LocalizedString?
        let openAppWhenRun: Bool?
        let supportedModes: [String]?
        let parameters: [Installation.AppIntent.Parameter]
    }

    let actions: [String: Action]
}

private struct PackageData: Decodable {
    let includes: [String]
}

extension Installation {
    package struct AppIntent: Encodable, Hashable, Sendable {
        package struct Parameter: Codable, Hashable, Sendable {
            package let name: String
            package let isOptional: Bool
        }

        package let identifier: String
        package let title: String?
        package let openAppWhenRun: Bool
        package let supportedModes: [String]?
        package let parameters: [Parameter]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Installation.AppIntent {
    static func declared(by application: Bundle?) throws(DomainError<ApplicationReason>) -> [Self] {
        guard let application else { return [] }
        let url = application.bundleURL
        let folders = [application.builtInPlugInsURL, url.appending(components: "Contents", "Extensions", directoryHint: .isDirectory)].compactMap(\.self)
        let frameworks = [application.privateFrameworksURL, application.sharedFrameworksURL].compactMap(\.self)
        let extensions = try applicationExtensions(in: folders, subject: url.path(percentEncoded: false))
        let initial = OrderedSet([application] + extensions.compactMap(Bundle.init(url:)))
        let batches = sequence(state: (pending: initial, next: initial.startIndex)) { state -> Result<[Self], DomainError<ApplicationReason>>? in
            guard state.next < state.pending.endIndex else { return nil }
            let owner = state.pending[state.next]
            state.next += 1
            guard let metadata = owner.resourceURL?.appending(component: "Metadata.appintents", directoryHint: .isDirectory) else { return .success([]) }
            do throws(DomainError<ApplicationReason>) {
                let (actions, package) = try readMetadata(at: metadata)
                let modules: [Substring] = (package?.includes ?? []).compactMap { include in
                    let length: Substring = include.prefix(while: \.isNumber)
                    return Int(length).map { count in include.dropFirst(length.count).prefix(count) }
                }
                let included: [Bundle] = modules.compactMap { module in
                    frameworks.lazy.compactMap { folder in Bundle(url: folder.appending(component: module).appendingPathExtension(for: .framework)) }.first
                }
                state.pending.append(contentsOf: included)
                let sortedActions = actions?.actions.values.sorted(using: KeyPathComparator(\.identifier)) ?? []
                let intents: [Self] = sortedActions.map { action in
                    let opensApp = action.openAppWhenRun ?? (action.supportedModes?.contains { mode in mode.hasPrefix("foreground") } ?? false)
                    return Self(
                        identifier: action.identifier,
                        title: action.title.map { title in owner.localizedString(forKey: title.key, value: title.defaultValue, table: title.table) },
                        openAppWhenRun: opensApp,
                        supportedModes: action.supportedModes,
                        parameters: action.parameters,
                    )
                }
                return .success(intents)
            } catch {
                return .failure(error)
            }
        }
        return OrderedSet(try batches.map { batch throws(DomainError<ApplicationReason>) in try batch.get() }.flatMap(\.self)).elements
    }

    private static func applicationExtensions(in folders: [URL], subject: String) throws(DomainError<ApplicationReason>) -> [URL] {
        do {
            let entries: [URL] = try folders.flatMap { folder throws -> [URL] in
                try folder.ifPresent { try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentTypeKey]) } ?? []
            }
            return try entries.filter { entry throws -> Bool in
                try entry.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .applicationExtension) == true
            }
        } catch {
            throw DomainError<ApplicationReason>(subject: subject, reason: .foundation(error as NSError))
        }
    }

    private static func readMetadata(at metadata: URL) throws(DomainError<ApplicationReason>) -> (ActionsData?, PackageData?) {
        do {
            let actions = try metadata.ifPresent { try Data(contentsOf: metadata.appending(component: "extract.actionsdata")) }
                .map { data in try JSONDecoder().decode(ActionsData.self, from: data) }
            let package = try metadata.ifPresent { try Data(contentsOf: metadata.appending(component: "extract.packagedata")) }
                .map { data in try JSONDecoder().decode(PackageData.self, from: data) }
            return (actions, package)
        } catch {
            throw DomainError<ApplicationReason>(subject: metadata.path(percentEncoded: false), reason: .foundation(error as NSError))
        }
    }
}

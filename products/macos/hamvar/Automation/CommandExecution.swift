private import AppIntents
internal import Concurrency
private import CoreServices.AE
private import CoreServices.CarbonCore
internal import Encoding
private import Files
internal import Foundation
internal import HamvarIntents
internal import Hosting
private import IdentifiedCollections
private import InputMapping
private import NowPlaying
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@DomainError nonisolated enum CommandError: ClassifyingError, CancellableError {
    case cancelled
    case failed(any Error)
    case disabled
    case changed
    case unavailable
    case parameters
    case unknown(String)
    case ambiguous(String)
    case control

    init(classifying error: any Error) { self = error.isCancellation ? .cancelled : .failed(error) }

    private var failure: (status: Int, description: String) {
        switch self {
        case .cancelled: (Int(userCanceledErr), CancellationError().localizedDescription)
        case .failed(let cause): (Int(errAEEventFailed), cause.localizedDescription)
        case .changed: (Int(errAEEventFailed), String(localized: "Settings changed. Review the file again before importing."))
        case .disabled: (Int(errAEEventNotPermitted), String(localized: "Enable AppleScript in \(AppIdentity.displayName) to run commands."))
        case .unavailable: (Int(errAEEventNotHandled), String(localized: "\(AppIdentity.displayName) is no longer running."))
        case .parameters: (Int(errAEWrongDataType), String(localized: "Supply the command’s requested name and value."))
        case .unknown(let name): (Int(errAENoSuchObject), String(localized: "Unavailable choice “\(name)”."))
        case .ambiguous(let name): (Int(errAEWrongDataType), String(localized: "More than one choice matches “\(name)”. Choose a unique name or identifier."))
        case .control: (Int(errAENoSuchObject), String(localized: "This control is no longer available on the selected device."))
        }
    }

    var errorDescription: String? { failure.description }

    fileprivate var scriptError: NSError {
        let (status, description) = failure
        return NSError(domain: NSOSStatusErrorDomain, code: status, userInfo: [NSLocalizedDescriptionKey: description, NSUnderlyingErrorKey: self])
    }
}

@objc(ScriptCommand) nonisolated final class ScriptCommand: AsyncScriptCommand {
    struct Handler: Sendable { let perform: @MainActor @Sendable (Commands.Request) async throws(CommandError) -> Void }

    private enum Operation: String { case runAction, runMacro, showPanel, setVariable, selectConfiguration }

    private var request: Commands.Request {
        get throws(CommandError) {
            func name() throws(CommandError) -> String { try CommandError.require(directParameter as? String, or: .parameters) }
            func value() throws(CommandError) -> Int { try CommandError.require(evaluatedArguments?["value"] as? Int, or: .parameters) }
            return switch try CommandError.require(Operation(rawValue: commandDescription.commandName), or: .unavailable) {
            case .runAction: try .run(.actions, name())
            case .runMacro: try .run(.macros, name())
            case .showPanel: .panel
            case .selectConfiguration: try .run(.configurations, name())
            case .setVariable: try .variable(name(), value())
            }
        }
    }

    override func prepare() throws(any Error) -> @MainActor @Sendable () async throws(any Error) -> Void {
        let request = try Result { () throws(CommandError) in try self.request }.mapError(\.scriptError).get()
        return {
            @Dependency var handler: Handler
            do throws(CommandError) { try await handler.perform(request) } catch { throw error.scriptError }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Session {
    func catalog(_ source: Commands.Catalog) -> [(id: String, title: String, action: ActionValue)] {
        switch source {
        case .actions:
            let options = actionOptions
            let known = settings.actionIdentifiers
            let identities = Dictionary(options.map { ($0.id, known[$0.id] ?? UUID()) }, uniquingKeysWith: { first, _ in first })
            settings.actionIdentifiers.merge(identities, uniquingKeysWith: { first, _ in first })
            return options.compactMap { option in identities[option.id].map { ($0.uuidString, String(localized: option.title), option.action) } }
        case .macros: return store.macros.entries.map { ($0.id.uuidString, $0.known.name, .sequence(.init(rawValue: $0.id))) }
        case .configurations: return store.documents.map { ($0.url.absoluteString, $0.name, .configuration($0.url)) }
        }
    }

    private func resolve(_ source: Commands.Catalog, name: String) throws(CommandError) -> ActionValue {
        let choices = catalog(source)
        let key = UUID(uuidString: name)?.uuidString ?? name
        let exact = choices.filter { $0.id == key }
        let matches = exact.isEmpty ? choices.filter { $0.title.localizedCaseInsensitiveCompare(name) == .orderedSame } : exact
        try CommandError.require(matches.count < 2, .ambiguous(name))
        return try CommandError.require(matches.first?.action, or: .unknown(name))
    }

    func execute(_ request: Commands.Request) async throws(CommandError) {
        try await CommandError.catching {
            switch request {
            case .panel: try await actions.perform(.panel)
            case .run(let source, let name): try await actions.perform(resolve(source, name: name))
            case .variable(let name, let value):
                try CommandError.require(!name.allSatisfy(\.isWhitespace), .parameters)
                try await actions.perform(.variable(VariableAssignment(name: name, down: .set(.integer(Int64(value))))))
            case .connection(let id, let connect): try await actions.perform(connect ? .connect(Device.ID(id)) : .disconnect(Device.ID(id)))
            case .control(let id, let selection): try await devices.select(selection, for: Device.ID(id))
            case .focus(let indicators, let alerts): integrations.silenced = (indicators, alerts)
            case .playback(let action, let application, let track):
                let current = try CommandError.require(playback.current, or: .unavailable)
                let isCurrent = (application ?? current.application) == current.application && (track ?? current.trackIdentifier) == current.trackIdentifier
                try CommandError.require(isCurrent, .unavailable)
                try await playback.control(action, matching: current.identity)
            }
        }
    }
}

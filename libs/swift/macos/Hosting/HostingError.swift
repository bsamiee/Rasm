public import AppKit
public import CasePaths
public import Concurrency
public import Encoding
public import Files
public import Foundation
internal import Privacy
public import Processes
internal import Subprocess
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum HostingError: AggregateError, CancellableError, ClassifyingError {
    case cancelled
    case decoding(DecodingError)
    case encoding(EncodingError)
    case process(ProcessError)
    case file(FileError)
    case system(Errno)
    case invalidBundle(URL)
    case missingDaemon(URL)
    case ambiguousDaemon(URL)
    case noExecutable(URL)
    case temporaryPlace(URL)
    case registration(LaunchdService.Kind, LaunchdService.Refusal, cause: NSError?)
    case activationRefused(NSApplication.ActivationPolicy)
    case observabilityInstalled
    case unavailablePreferences(String)
    case source(any Error)
    indirect case at(URL, HostingError)
    case aggregate([Self])

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let failure as SubprocessError: .process(.subprocess(failure))
            case let failure as DecodingError: .decoding(failure)
            case let failure as EncodingError: .encoding(failure)
            case let failure as ProcessError: .process(failure)
            case let failure as FileError: .file(failure)
            case let code as Errno: .system(code)
            default: .source(error)
            }
    }

    public var message: LocalizedStringResource? {
        switch self {
        case .activationRefused: .init("macOS kept the app out of the Dock.", bundle: .module)
        case .at(let file, _): .init("“\(file.lastPathComponent)” could not be used.", bundle: .module)
        case .cancelled: .init("The change was cancelled.", bundle: .module)
        case .invalidBundle: .init("Open the installed app to change its background items.", bundle: .module)
        case .missingDaemon: .init("This copy has no background service for the app to contact.", bundle: .module)
        case .ambiguousDaemon: .init("More than one service is declared for this connection.", bundle: .module)
        case .noExecutable(let file): .init("“\(file.lastPathComponent)” names no program this app can run.", bundle: .module)
        case .observabilityInstalled: .init("This process records its activity already.", bundle: .module)
        case .registration(_, let refusal, _): refusal.text.message
        case .temporaryPlace(let bundle): .init("“\(bundle.lastPathComponent)” runs from a place that macOS can remove.", bundle: .module)
        case .unavailablePreferences: .init("The settings of this app could not be opened.", bundle: .module)
        case .aggregate(let errors): errors.first?.message
        case .decoding, .encoding: .init("The app could not read or save its settings.", bundle: .module)
        case .file: .init("A file needed by the app is unavailable.", bundle: .module)
        case .process: .init("The app could not communicate with its helper.", bundle: .module)
        case .source, .system: .init("macOS could not complete the operation.", bundle: .module)
        }
    }

    public var recovery: LocalizedStringResource? {
        switch self {
        case .registration(_, let refusal, _): refusal.text.recovery
        case .noExecutable, .invalidBundle, .missingDaemon, .ambiguousDaemon: .init("Install the app again.", bundle: .module)
        case .temporaryPlace: .init("Move the app to the Applications folder, then open it again.", bundle: .module)
        case .at(_, let reason): reason.recovery
        case .aggregate(let errors): errors.first?.recovery
        case .activationRefused, .cancelled, .decoding, .encoding, .file, .process, .system, .source, .observabilityInstalled, .unavailablePreferences: nil
        }
    }

    public var errorDescription: String? { message.map { message in String(localized: message) } ?? underlyingErrors.first?.localizedDescription }
    public var recoverySuggestion: String? { recovery.map { recovery in String(localized: recovery) } ?? underlyingRecoverySuggestion }

    public static func catching<Value: ~Copyable>(at file: URL, _ body: () throws(any Error) -> Value) throws(Self) -> Value { try catching(body()) { .at(file, Self($0)) } }

    public static func catching<Value: ~Copyable>(at file: URL, _ body: () async throws(any Error) -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw .at(file, Self(error)) }
    }
}

extension LaunchdService.Refusal {
    var text: (message: LocalizedStringResource, recovery: LocalizedStringResource) {
        switch self {
        case .overridden:
            (
                .init("System Settings holds another choice for this background item.", bundle: .module),
                .init("Change it in \(Permission.SettingsPage.loginItems.path, format: .localized).", bundle: .module)
            )
        case .unauthorized: (.init("An administrator did not approve the change.", bundle: .module), .init("Try again with the name and password of an administrator.", bundle: .module))
        case .missing: (.init("macOS cannot find this background item.", bundle: .module), .init("Install the app again in Applications.", bundle: .module))
        case .invalidDeclaration: (.init("This release has an invalid background item.", bundle: .module), .init("Install a newer release of the app.", bundle: .module))
        case .damaged: (.init("macOS cannot run the background item of this app.", bundle: .module), .init("Install the app again.", bundle: .module))
        case .incomplete: (.init("macOS did not complete the change.", bundle: .module), .init("Try again. Install the app again if it still fails.", bundle: .module))
        }
    }
}

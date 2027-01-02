public import CasePaths
public import Color
public import Concurrency
public import Encoding
public import Files
public import Foundation
internal import System
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum InterfaceError: AggregateError, CancellableError {
    case unsupportedVersion(Int)
    case invalidName(UUID)
    case invalidColor(UUID)
    case missingParent(document: UUID, parent: UUID)
    case inheritanceCycle(document: UUID, ancestor: UUID)
    case duplicateDocument(UUID)
    case mismatchedReplacement(original: UUID, replacement: UUID)
    case staleDocument(UUID)
    case saveInProgress(UUID)
    case staleFile(URL)
    case oversizedDocument(UUID, bytes: Int, limit: Int)
    case oversizedFile(URL, bytes: Int64, limit: Int)
    case notRegularFile(URL)
    case decoding(URL, any Error)
    case encoding(UUID, any Error)
    case file(URL, FileError)
    case coordination(directory: URL, file: URL?, cause: NSError?)
    case colorScheme(UUID, ColorError)
    case soundFile(URL, NSError)
    case soundDuration(SoundSource, limit: Duration)
    case invalidSound(SoundSource)
    case soundBuffer(SoundSamples)
    case audioEngine(NSError)
    case invalidPattern(String, NSError)
    case slowPattern(String, limit: Duration)
    case unavailableCommand(Command.ID)
    case unavailablePanel
    case unavailablePointer(PointerLockReleaseReason)
    case cancelled
    case aggregate([Self])

    public var recoverySuggestion: String? {
        switch self {
        case .unsupportedVersion: String(localized: "Update the theme document to schema version \(ThemeDocument.currentVersion).", bundle: .module)
        case .invalidName: String(localized: "Provide a non-empty theme name.", bundle: .module)
        case .invalidColor: String(localized: "Ensure all color components are finite numbers and opacity is between 0 and 1.", bundle: .module)
        case .missingParent: String(localized: "Import or create the parent theme before resolving this theme.", bundle: .module)
        case .inheritanceCycle: String(localized: "Break the circular parent reference between themes.", bundle: .module)
        case .duplicateDocument: String(localized: "Assign a unique identifier or remove the duplicate theme file.", bundle: .module)
        case .mismatchedReplacement: String(localized: "Update the theme using a document with a matching identifier.", bundle: .module)
        case .staleDocument, .staleFile: String(localized: "Reload the theme store before applying changes.", bundle: .module)
        case .saveInProgress: String(localized: "Wait for this theme to finish saving before saving it again.", bundle: .module)
        case .oversizedDocument(_, _, let limit), .oversizedFile(_, _, let limit):
            String(localized: "Reduce the theme document size to \(limit.formatted(.byteCount(style: .binary))) or less.", bundle: .module)
        case .notRegularFile: String(localized: "Choose a local theme file.", bundle: .module)
        case .decoding: String(localized: "Verify the theme file contains valid JSON matching the theme schema.", bundle: .module)
        case .encoding: String(localized: "Ensure all theme properties can be encoded as finite JSON values.", bundle: .module)
        case .file, .coordination: String(localized: "Check file permissions and available disk space, then try again.", bundle: .module)
        case .invalidSound: String(localized: "Choose a sound that holds at least one playable sample.", bundle: .module)
        case .slowPattern: String(localized: "Simplify the expression, or search a shorter text.", bundle: .module)
        case .unavailablePanel: String(localized: "Move the pointer onto a display that can show a panel, then try again.", bundle: .module)
        case .unavailableCommand: String(localized: "Open a window that offers this command, close what covers it, then run it again.", bundle: .module)
        case .colorScheme, .aggregate, .soundFile, .soundDuration, .soundBuffer, .audioEngine, .invalidPattern, .unavailablePointer, .cancelled: underlyingRecoverySuggestion
        }
    }
}

extension InterfaceError {
    static func filing<Value: ~Copyable>(_ file: URL, _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        try catching(FileError.catching(at: file.localPath, body)) { failure in .file(file, failure) }
    }

    static func decoded<Value: Decodable>(_ type: Value.Type, from data: Data, at file: URL, decoder: JSONDecoder = JSONDecoder()) throws(Self) -> Value {
        try catching(decoder.decode(type, from: data)) { failure in .decoding(file, failure) }
    }
}

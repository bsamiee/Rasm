public import CasePaths
public import Color
public import Encoding
public import Files
public import Foundation
internal import System

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct InterfaceError: DomainError {
    @CasePathable @ErrorReason public enum Reason {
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
        case oversizedDocument(UUID, bytes: Int)
        case oversizedFile(URL, bytes: Int64)
        case invalidFileURL(URL)
        case invalidDirectory(URL)
        case notRegularFile(URL)
        case decoding(URL, DecodingError)
        case encoding(UUID, EncodingError)
        case file(URL, FileError)
        case coordination(directory: URL, file: URL?, cause: NSError?)
        case colorScheme(UUID, ColorError)
        case soundFile(URL, NSError)
        case soundDuration(SoundSource, limit: Duration)
        case soundBuffer(SoundSamples)
        case audioEngine(NSError)
        case invalidPattern(String, NSError)
        case cancelled
        indirect case aggregate(AggregateError<InterfaceError>)

        public var recoverySuggestion: String? {
            switch self {
            case .unsupportedVersion: String(localized: "Update the theme document to schema version 1.", bundle: .module)
            case .invalidName: String(localized: "Provide a non-empty theme name.", bundle: .module)
            case .invalidColor: String(localized: "Ensure all color components are finite numbers and opacity is between 0 and 1.", bundle: .module)
            case .missingParent: String(localized: "Import or create the parent theme before resolving this theme.", bundle: .module)
            case .inheritanceCycle: String(localized: "Break the circular parent reference between themes.", bundle: .module)
            case .duplicateDocument: String(localized: "Assign a unique identifier or remove the duplicate theme file.", bundle: .module)
            case .mismatchedReplacement: String(localized: "Update the theme using a document with a matching identifier.", bundle: .module)
            case .staleDocument, .staleFile: String(localized: "Reload the theme store before applying changes.", bundle: .module)
            case .saveInProgress: String(localized: "Wait for this theme to finish saving before saving it again.", bundle: .module)
            case .oversizedDocument, .oversizedFile: String(localized: "Reduce the theme document size below 1 MiB.", bundle: .module)
            case .invalidFileURL, .invalidDirectory, .notRegularFile: String(localized: "Choose a valid local theme file or directory.", bundle: .module)
            case .decoding: String(localized: "Verify the theme file contains valid JSON matching the theme schema.", bundle: .module)
            case .encoding: String(localized: "Ensure all theme properties can be encoded as finite JSON values.", bundle: .module)
            case .file, .coordination: String(localized: "Check file permissions and available disk space, then try again.", bundle: .module)
            case .colorScheme(_, let cause): cause.reason.recoverySuggestion
            case .aggregate(let failures): failures.first.reason.recoverySuggestion
            case .soundFile, .soundDuration, .soundBuffer, .audioEngine, .invalidPattern, .cancelled: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InterfaceError {
    static func filing<Value: ~Copyable>(_ file: URL, _ body: () throws(any Error) -> Value) throws(Self) -> Value {
        try catching(as: { failure in .file(file, failure) }, { () throws(FileError) in try FileError.catching(body) })
    }

    static func decoded<Value: Decodable>(_ type: Value.Type, from data: Data, at file: URL) throws(Self) -> Value {
        try catching(as: { failure in .decoding(file, failure) }, { () throws(DecodingError) in try DecodingError.converting(at: []) { try JSONDecoder().decode(type, from: data) } })
    }

    static func checkCancellation() throws(Self) { try catching(as: { _ in .cancelled }, { () throws(any Error) in try Task.checkCancellation() }) }
}

extension InterfaceError.Reason { static func system(_ code: Errno, at file: URL) -> Self { .file(file, FileError(.system(code, at: file.filePath))) } }

public import CasePaths
public import Errors
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct ThemeError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    public enum Reason {
        case unsupportedVersion(Int)
        case invalidName(UUID)
        case invalidColor(UUID)
        case missingParent(document: UUID, parent: UUID)
        case inheritanceCycle(document: UUID, ancestor: UUID)
        case duplicateDocument(UUID)
        case mismatchedReplacement(original: UUID, replacement: UUID)
        case staleDocument(UUID)
        case staleFile(URL)
        case oversizedDocument(UUID, bytes: Int)
        case oversizedFile(URL, bytes: Int64)
        case invalidFileURL(URL)
        case invalidDirectory(URL)
        case notRegularFile(URL)
        case decoding(cause: NSError)
        case encoding(cause: NSError)
        case filesystem(cause: NSError)
        case coordination(directory: URL, file: URL?, cause: NSError?)
        case unsolvedContrast(residual: Double)
    }

    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    public init(file: URL, reason: Reason) {
        self.init(subject: file.path(percentEncoded: false), reason: reason)
    }

    public init(document: UUID, reason: Reason) {
        self.init(subject: document.uuidString, reason: reason)
    }

    public init(file: URL, _ error: any Error) {
        self = error as? Self ?? Self(file: file, reason: .filesystem(cause: error as NSError))
    }

    public var recoverySuggestion: String? {
        switch reason {
            case .unsupportedVersion:
                String(localized: "Update the theme document to schema version 1.", bundle: .module)
            case .invalidName:
                String(localized: "Provide a non-empty theme name.", bundle: .module)
            case .invalidColor:
                String(localized: "Ensure all color components are finite numbers and opacity is between 0 and 1.", bundle: .module)
            case .missingParent:
                String(localized: "Import or create the parent theme before resolving this theme.", bundle: .module)
            case .inheritanceCycle:
                String(localized: "Break the circular parent reference between themes.", bundle: .module)
            case .duplicateDocument:
                String(localized: "Assign a unique identifier or remove the duplicate theme file.", bundle: .module)
            case .mismatchedReplacement:
                String(localized: "Update the theme using a document with a matching identifier.", bundle: .module)
            case .staleDocument, .staleFile:
                String(localized: "Reload the theme store before applying changes.", bundle: .module)
            case .oversizedDocument, .oversizedFile:
                String(localized: "Reduce the theme document size below 1 MiB.", bundle: .module)
            case .invalidFileURL, .invalidDirectory, .notRegularFile:
                String(localized: "Choose a valid local theme file or directory.", bundle: .module)
            case .decoding:
                String(localized: "Verify the theme file contains valid JSON matching the theme schema.", bundle: .module)
            case .encoding:
                String(localized: "Ensure all theme properties can be encoded as finite JSON values.", bundle: .module)
            case .filesystem, .coordination:
                String(localized: "Check file permissions and available disk space, then try again.", bundle: .module)
            case .unsolvedContrast:
                String(localized: "Adjust theme seed colors or contrast mode to satisfy contrast minimums.", bundle: .module)
        }
    }
}

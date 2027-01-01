public import Applications
public import CasePaths
public import Concurrency
public import Desktop
public import Encoding
internal import Files
public import Foundation
public import JSONRPC
public import Keyboard
public import Privacy
public import Rendering
public import System
public import Trackpad
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum WindowControlError: AggregateError, CancellableError, ClassifyingError, Equatable {
    case windowServer(WindowServerError)
    case desktop(DesktopError)
    case application(ApplicationError)
    case privacy(PrivacyError)
    case trackpad(TrackpadError)
    case rendering(RenderingError)
    case graphics(GraphicsStatus)
    case keyLayout(KeyboardError)
    case rpc(JSONRPCError)
    case foundation(NSError)
    case unsupportedScheme(expected: String, actual: String?)
    case invalidURL(String)
    case unknownTarget(String)
    case malformedRequest(DecodingError)
    case layoutNotFound(String)
    case reservedShortcut(SystemShortcut)
    case duplicateBinding(SystemShortcut)
    case keyMappingFailed
    case eventTapCutOff(until: Duration)
    case requestTimedOut
    case cancelled
    case alreadyRunning
    case statePersistenceFailed(path: FilePath, cause: NSError)
    case windowNotFound
    case stalePreview
    case aggregate([Self])

    public init(classifying error: any Error) {
        self =
            switch error {
            case is CancellationError: .cancelled
            case let value as WindowServerError: .windowServer(value)
            case let value as DesktopError: .desktop(value)
            case let value as ApplicationError: .application(value)
            case let value as PrivacyError: .privacy(value)
            case let value as TrackpadError: .trackpad(value)
            case let value as RenderingError: .rendering(value)
            case let value as GraphicsStatus: .graphics(value)
            case let value as KeyboardError: .keyLayout(value)
            case let value as JSONRPCError: .rpc(value)
            default: .foundation(error as NSError)
            }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.reason == rhs.reason }

    static func persisting<Value>(_ path: FilePath, _ operation: (URL) throws(any Error) -> Value) throws(Self) -> Value {
        try catching(operation(path.url)) { (error: any Error) in .statePersistenceFailed(path: path, cause: error as NSError) }
    }

    static func replacing(_ path: FilePath, with document: some Encodable) throws(Self) -> Self? {
        let bytes = try persisting(path) { _ in try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encodeLine(document) }
        return try replacing(path) { () throws(FileError) in try path.url.writeAtomically(bytes) }
    }

    static func replacing(_ path: FilePath, _ operation: () throws(FileError) -> Void) throws(Self) -> Self? {
        do throws(FileError) {
            try operation()
            return nil
        } catch {
            switch error {
            case .replacementCommitted(let destination, _): return .statePersistenceFailed(path: destination, cause: error as NSError)
            default: throw .statePersistenceFailed(path: path, cause: error as NSError)
            }
        }
    }
}

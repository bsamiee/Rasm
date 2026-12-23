public import Applications
public import CasePaths
public import Desktop
public import Encoding
public import Foundation
public import JSONRPC
public import Keyboard
public import Privacy
public import Rendering
public import System
public import Trackpad
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public enum QueryParameter: String, CaseIterable, Codable, Hashable, Sendable {
    case action
    case anchor
    case axis
    case column
    case columnSpan = "columnspan"
    case columns
    case command
    case delta
    case direction
    case display
    case dx
    case dy
    case edge
    case end
    case factor
    case height
    case id
    case index
    case kind
    case minHeight = "minheight"
    case minWidth = "minwidth"
    case mode
    case modifiers
    case name
    case offset
    case pin
    case points
    case ratio
    case row
    case rowSpan = "rowspan"
    case rows
    case selector
    case slot
    case space
    case start
    case style
    case target
    case width
}

@ErrorStorage public struct WindowControlError: ClassifyingError, Equatable {
    @CasePathable @ErrorReason public enum Reason: Equatable {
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
        case unknownCommand(String)
        case unknownTarget(String)
        case invalidQueryParameter(parameter: QueryParameter, value: String)
        case missingQueryParameter(QueryParameter)
        case layoutNotFound(String)
        case reservedShortcut(SystemShortcut)
        case duplicateBinding(SystemShortcut)
        case keyMappingFailed
        case requestTimedOut
        case cancelled
        case alreadyRunning
        case statePersistenceFailed(path: FilePath, cause: NSError)
        case windowNotFound
        case failures([WindowControlError])

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.wireCase == rhs.wireCase }

        public var recoverySuggestion: String? {
            switch self {
            case .windowServer(let error): error.recoverySuggestion
            case .privacy(let error): error.recoverySuggestion
            case .trackpad(let error): error.recoverySuggestion
            case .application(let error): error.recoverySuggestion
            case .keyLayout(let error): error.recoverySuggestion
            case .desktop, .rendering, .graphics, .rpc, .foundation, .unsupportedScheme, .invalidURL, .unknownCommand, .unknownTarget, .invalidQueryParameter, .missingQueryParameter, .layoutNotFound,
                .reservedShortcut, .duplicateBinding, .keyMappingFailed, .requestTimedOut, .cancelled, .alreadyRunning, .statePersistenceFailed, .windowNotFound, .failures:
                nil
            }
        }
    }

    public static func reason(classifying error: any Error) -> Reason {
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
}

extension WindowControlError {
    static func joined(_ failures: [Self?]) -> Self? {
        let found = failures.compactMap(\.self)
        return found.count > 1 ? Self(.failures(found)) : found.first
    }

    static func failure(of body: () throws(Self) -> Void) -> Self? {
        do throws(Self) {
            try body()
            return nil
        } catch { return error }
    }

    static func failure(of body: () async throws(Self) -> Void) async -> Self? {
        do throws(Self) {
            try await body()
            return nil
        } catch { return error }
    }
}

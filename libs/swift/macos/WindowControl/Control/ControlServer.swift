public import Errors
internal import Concurrency
public import CoreGraphics
internal import Darwin
internal import Encoding
public import Foundation
internal import RPC
public import System
public import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowQueryKind: String, Hashable, Codable, Sendable, CaseIterable {
    case state
    case windows
    case displays
    case focusedWindow
    case zones
    case stashed
    case workspaces
    case interactionMode
}

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable
@TaggedDecodable
public enum WindowControlRequest: Equatable, Hashable, Sendable {
    case execute(command: WindowCommand, target: WindowTarget = .focused)
    case query(kind: WindowQueryKind)

    public func encodedJSON(prettyPrinted: Bool = false) throws -> Data {
        let encoder = JSONLines.encoder(keyOrder: .sorted)
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decoded(from data: Data) throws -> Self {
        try JSONLines.decode(Self.self, from: data)
    }
}

@TaggedEncodable
@TaggedDecodable
public enum WindowQueryResponse: Equatable, Sendable {
    case state(DesktopStateSummary)
    case windows(items: [WindowSnapshot])
    case displays(items: [DisplayFrame])
    case focusedWindow(window: WindowSnapshot?)
    case zones(store: ZoneStore)
    case stashed(entries: [StashEntry<CGWindowID>])
    case workspaces(layouts: [WorkspaceLayoutSnapshot], activeVirtualWorkspace: Int)
    case interactionMode(mode: String)
}

@TaggedEncodable
@TaggedDecodable
public enum WindowControlResponse: Equatable, Sendable {
    case executed(summary: CommandExecutionSummary)
    case queried(response: WindowQueryResponse)
}

public struct ControlServerConfiguration: Equatable, Sendable {
    public let socketPath: FilePath
    public let requestTimeout: Duration
    public let maxConcurrentCalls: Int?
    public let maxLineBytes: Int
    public let allowedUID: UInt32

    public init(
        socketPath: FilePath,
        requestTimeout: Duration,
        maxConcurrentCalls: Int? = nil,
        maxLineBytes: Int = .max,
        allowedUID: UInt32? = nil,
    ) {
        self.socketPath = socketPath
        self.requestTimeout = max(.zero, requestTimeout)
        self.maxConcurrentCalls = maxConcurrentCalls
        self.maxLineBytes = max(1, maxLineBytes)
        self.allowedUID = allowedUID ?? Darwin.geteuid()
    }
}

private enum SocketMethod: Decodable, Sendable {
    case execute(command: WindowCommand, target: WindowTarget?)
    case query(kind: WindowQueryKind)

    var request: WindowControlRequest {
        switch self {
            case .execute(let command, let target):
                .execute(command: command, target: target ?? .focused)
            case .query(let kind):
                .query(kind: kind)
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class ControlServer: Sendable {
    // --- [TYPES]

    private enum ExecuteLane: Hashable, Sendable { case execute }

    // --- [PROPERTIES]

    public let configuration: ControlServerConfiguration
    private let controller: WindowController
    private let turnQueue = TurnQueue<ExecuteLane>()

    // --- [INITIALIZATION]

    public init(configuration: ControlServerConfiguration, controller: WindowController) {
        self.configuration = configuration
        self.controller = controller
    }

    // --- [DISPATCH]

    public func handle(
        _ request: WindowControlRequest,
        clock: some Clock<Duration> & Sendable = SuspendingClock(),
    ) async throws(DomainError<ControlReason>) -> WindowControlResponse {
        guard configuration.requestTimeout > .zero else {
            return try await dispatch(request)
        }
        return try await Task.withTimeout(
            configuration.requestTimeout,
            expired: DomainError<ControlReason>(subject: "control request", reason: .requestTimedOut),
            clock: clock,
        ) { () async throws(DomainError<ControlReason>) -> WindowControlResponse in
            try await self.dispatch(request)
        }
    }

    public func serve(
        onDrop: @escaping @Sendable (DomainError<ControlReason>) -> Void = { _ in }
    ) async throws(DomainError<ControlReason>) {
        let server = self
        do throws(DomainError<RPCReason>) {
            try await UnixSocketServer.serve(
                at: configuration.socketPath,
                allowedUID: configuration.allowedUID,
                maxConcurrentCalls: configuration.maxConcurrentCalls,
                maxLineBytes: configuration.maxLineBytes,
                onDrop: { error in onDrop(DomainError<ControlReason>(error)) },
            ) { (method: SocketMethod) async throws -> RPCServer.Response in
                let response = try await server.handle(method.request)
                return .value(response)
            }
        } catch {
            throw DomainError<ControlReason>(error)
        }
    }

    private func dispatch(_ request: WindowControlRequest) async throws(DomainError<ControlReason>) -> WindowControlResponse {
        switch request {
            case .execute(let command, let target):
                try await turnQueue.perform(
                    for: .execute,
                    cancelled: DomainError<ControlReason>(subject: "control request", reason: .requestCancelled),
                ) { () async throws(DomainError<ControlReason>) -> WindowControlResponse in
                    .executed(summary: try await self.controller.execute(command, target: target))
                }
            case .query(let kind):
                .queried(response: await controller.query(kind))
        }
    }
}

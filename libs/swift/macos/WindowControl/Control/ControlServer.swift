internal import Concurrency
public import CoreGraphics
internal import Darwin
internal import Encoding
internal import Errors
public import Foundation
internal import Processes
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
        let encoder = JSONEncoder()
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func decoded(from data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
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
    case interactionMode(mode: InteractionModeKind)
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
    case dispatch(request: WindowControlRequest)

    var request: WindowControlRequest {
        switch self {
            case .execute(let command, let target):
                .execute(command: command, target: target ?? .focused)
            case .query(let kind):
                .query(kind: kind)
            case .dispatch(let request):
                request
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public final class ControlServer: Sendable {
    // --- [CONSTANTS]

    private static let executeTurnKey = "window-control.execute"

    // --- [PROPERTIES]

    public let configuration: ControlServerConfiguration
    private let controller: WindowController
    private let turnQueue = TurnQueue<String>()

    // --- [INITIALIZATION]

    public init(configuration: ControlServerConfiguration, controller: WindowController) {
        self.configuration = configuration
        self.controller = controller
    }

    // --- [AUTHORIZATION]

    public static func authorizePeer(socket: FileDescriptor, allowedUID: UInt32) throws(ControlError) {
        let uid: UInt32
        do throws(Errno) {
            uid = try SocketPeer(of: socket).effectiveUID
        } catch {
            throw ControlError(
                subject: "socket peer",
                reason: .rpc(wireCase: "transport", subject: error.localizedDescription),
            )
        }
        guard uid == allowedUID else {
            throw ControlError(subject: "socket peer", reason: .unauthorizedPeer(uid: uid))
        }
    }

    // --- [DISPATCH]

    public func handle(
        _ request: WindowControlRequest,
        clock: some Clock<Duration> & Sendable = SuspendingClock(),
    ) async throws(ControlError) -> WindowControlResponse {
        guard configuration.requestTimeout > .zero else {
            return try await dispatch(request)
        }
        return try await Task.withTimeout(
            configuration.requestTimeout,
            expired: ControlError(subject: "control request", reason: .requestTimedOut),
            clock: clock,
        ) { () async throws(ControlError) -> WindowControlResponse in
            try await self.dispatch(request)
        }
    }

    public func serve(
        onDrop: @escaping @Sendable (ControlError) -> Void = { _ in }
    ) async throws(ControlError) {
        let server = self
        do throws(RPCError) {
            try await UnixSocketServer.serve(
                at: configuration.socketPath,
                maxConcurrentCalls: configuration.maxConcurrentCalls,
                maxLineBytes: configuration.maxLineBytes,
                onDrop: { rpcError in onDrop(Self.mapRPCError(rpcError)) },
            ) { (method: SocketMethod) async throws -> RPCServer.Response in
                let response = try await server.handle(method.request)
                return .value(response)
            }
        } catch {
            throw Self.mapRPCError(error)
        }
    }

    private func dispatch(_ request: WindowControlRequest) async throws(ControlError) -> WindowControlResponse {
        switch request {
            case .execute(let command, let target):
                try await turnQueue.perform(
                    for: Self.executeTurnKey,
                    cancelled: ControlError(subject: "control request", reason: .requestCancelled),
                ) { () async throws(ControlError) -> WindowControlResponse in
                    .executed(summary: try await self.controller.execute(command, target: target))
                }
            case .query(let kind):
                .queried(response: await controller.query(kind))
        }
    }

    private static func mapRPCError(_ error: RPCError) -> ControlError {
        ControlError(
            subject: error.subject,
            reason: .rpc(wireCase: error.reason.wireCase.label, subject: error.subject),
        )
    }
}

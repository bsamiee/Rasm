internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
public import Desktop
internal import Encoding
internal import Files
public import Foundation
internal import JSONRPC
public import Keyboard
public import System
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowQuery: String, Codable, Hashable, Sendable, CaseIterable {
    case state
    case windows
    case displays
    case focusedWindow
    case zones
    case stashed
    case workspaces
    case interactionMode
}

extension WindowQuery {
    fileprivate func reply(for snapshot: DesktopSnapshot) -> WindowControlReply {
        switch self {
        case .state: .desktop(snapshot: snapshot)
        case .windows: .windows(items: snapshot.windows, projected: snapshot.projectedWindowIDs)
        case .displays: .displays(items: snapshot.displays)
        case .focusedWindow: .focusedWindow(window: snapshot.focusedWindowID.flatMap { id in snapshot.windows.first { window in window.id == id } })
        case .zones: .zones(store: snapshot.zones)
        case .stashed: .stashed(entries: snapshot.stashed)
        case .workspaces: .workspaces(current: snapshot.workspaces, layouts: snapshot.workspaceLayouts, active: snapshot.activeWorkspace, placement: snapshot.placement)
        case .interactionMode: .interactionMode(mode: snapshot.mode)
        }
    }
}

public enum WindowControlRequest: Codable, Hashable, Sendable {
    case execute(command: WindowCommand, target: WindowTarget = .focused, modifiers: Set<Modifier> = [])
    case query(kind: WindowQuery = .state)
    case observe(kind: WindowQuery = .state)
}

extension WindowControlRequest {
    public init(_ url: URL, scheme: String) throws(WindowControlError) {
        try WindowControlError.require(url.scheme?.lowercased() == scheme.lowercased(), .unsupportedScheme(expected: scheme, actual: url.scheme))
        let steps = ([url.host(percentEncoded: false) ?? ""] + url.pathComponents).filter { step in !["", "/"].contains(step) }
        let verb = steps.first.flatMap { step in Verb(rawValue: step.lowercased()) }
        let path = Array(steps.dropFirst(verb == nil ? 0 : 1))
        try WindowControlError.require(path.count <= (verb == .query ? 1 : 3) && (!path.isEmpty || verb != nil), .invalidURL(url.absoluteString))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var fields = Dictionary(items.lazy.compactMap { item in item.value.map { text in (item.name, text) } }) { _, latest in latest }
        switch verb {
        case .query: self = try (path.first ?? fields["kind"]).map { text throws(WindowControlError) in .query(kind: try .decoded(from: .string(text))) } ?? .query()
        case .execute, .command, nil:
            let target = fields.removeValue(forKey: "target")
            let modifiers = (fields.removeValue(forKey: "modifiers") ?? "").split(separator: ",")
            let command = try path.isEmpty ? WindowCommand.decoded(from: JSONValue(fragment: fields["command"] ?? "")) : WindowCommand(path: path, fields: fields)
            self = try .execute(command: command, target: WindowTarget(text: target), modifiers: .decoded(from: .array(modifiers.map { .string($0.lowercased()) })))
        }
    }
}

@TaggedCodable public enum WindowControlReply: Equatable, Sendable {
    case executed(summary: CommandExecutionSummary)
    case desktop(snapshot: DesktopSnapshot)
    case windows(items: [WindowSnapshot], projected: Set<WindowSnapshot.ID>)
    case displays(items: [Display])
    case focusedWindow(window: WindowSnapshot?)
    case zones(store: ZoneStore)
    case stashed(entries: [StashedWindow<WindowSnapshot.ID>])
    case workspaces(current: [WorkspaceSnapshot], layouts: [WorkspaceLayoutSnapshot], active: LogicalWorkspaceKey?, placement: WorkspacePlacementProgress?)
    case interactionMode(mode: DesktopSnapshot.Mode)
}

private enum Verb: String {
    case query
    case execute
    case command
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HANDLING]

extension WindowController {
    public nonisolated func handle(_ request: WindowControlRequest, timeout: Duration? = nil, clock: some Clock<Duration> = SuspendingClock()) async throws(WindowControlError) -> WindowControlReply {
        let dispatch: @Sendable () async throws(WindowControlError) -> WindowControlReply = { () async throws(WindowControlError) in
            try WindowControlError.checkCancellation()
            return switch request {
            case .execute(let command, let target, let modifiers): .executed(summary: try await self.execute(command, target: target, modifiers: modifiers))
            case .query(let kind), .observe(let kind): await kind.reply(for: self.snapshot)
            }
        }
        let reply =
            switch timeout {
            case let limit? where limit > .zero: try await Task.withDeadline(in: limit, clock: clock, dispatch)
            default: try await dispatch()
            }
        return try WindowControlError.require(reply, or: .requestTimedOut)
    }

    public nonisolated func serve(
        at socketPath: FilePath, _ settings: WindowSettings.Socket = .init(), onReady: @escaping @Sendable () -> Void = {}, onDrop: @escaping @Sendable (WindowControlError) -> Void = { _ in }
    ) async throws(WindowControlError) {
        let drop: @Sendable (JSONRPCError) -> Void = { error in onDrop(WindowControlError.rpc(error)) }
        let server = JSONRPC.Server(on: .socket(socketPath.url), configuration: settings.server, onReady: onReady, onDrop: drop) {
            (request: WindowControlRequest) async throws(WindowControlError) -> JSONRPC.Server.Response in
            switch request {
            case .observe(let kind): .stream(await self.snapshots().map { snapshot in kind.reply(for: snapshot) }.removeDuplicates())
            case .execute, .query: .value(try await self.handle(request, timeout: settings.requestTimeout))
            }
        }
        do throws(JSONRPCError) { try await server.run() } catch { throw .rpc(error) }
    }
}

// --- [DECODING]

extension KeyedDecodingContainer {
    fileprivate func decode(_: WindowTarget.Type, forKey key: Key) throws(any Error) -> WindowTarget { try decodeIfPresent(WindowTarget.self, forKey: key) ?? .focused }
    fileprivate func decode(_: Set<Modifier>.Type, forKey key: Key) throws(any Error) -> Set<Modifier> { try decodeIfPresent(Set<Modifier>.self, forKey: key) ?? [] }
    fileprivate func decode(_: WindowQuery.Type, forKey key: Key) throws(any Error) -> WindowQuery { try decodeIfPresent(WindowQuery.self, forKey: key) ?? .state }
}

extension WindowCommand {
    public init(path: [String], fields: [String: String] = [:]) throws(WindowControlError) {
        let tags = ["_tag", "action"]
        let frameAction = path.dropFirst(tags.count).first
        func command(stating values: [String: JSONValue]) throws(WindowControlError) -> Self {
            let payload =
                frameAction.map { kind in
                    var action = values
                    action["_tag"] = .string(kind)
                    let name = action.removeValue(forKey: "name")
                    let frame: [String: JSONValue?] = ["by": .object(action), "name": name]
                    return frame.compactMapValues(\.self)
                } ?? values
            let object = payload.merging(zip(tags, path.lazy.map(JSONValue.string))) { _, tag in tag }
            do throws(WindowControlError) { return try .decoded(from: .object(object)) } catch {
                switch error {
                case .malformedRequest(.typeMismatch(let type, let context)) where type == String.self:
                    let name = try WindowControlError.require(context.codingPath.last?.stringValue, or: error)
                    let owner = frameAction != nil && name != "name" ? ["by"] : []
                    let literal = try WindowControlError.require(fields[name].map(JSONValue.string), or: error)
                    try WindowControlError.require(literal != values[name] && context.codingPath.dropLast().map(\.stringValue) == owner, error)
                    return try command(stating: values.merging([name: literal]) { _, replacement in replacement })
                default: throw error
                }
            }
        }
        self =
            switch path.count == 1 ? WindowCommandEntity.catalog.first(where: { $0.id == path.first }) : nil {
            case let entry?: entry.command
            case nil: try command(stating: fields.mapValues(JSONValue.init(fragment:)))
            }
    }
}

extension JSONValue { fileprivate init(fragment text: String) { self = (try? JSONDecoder().decode(Self.self, from: Data(text.utf8))) ?? .string(text) } }

extension Decodable {
    fileprivate static func decoded(from value: JSONValue) throws(WindowControlError) -> Self {
        do throws(CodingError) { return try value.decoded(as: Self.self) } catch {
            switch error.originalError {
            case let fault as DecodingError: throw .malformedRequest(fault)
            case let cause: throw WindowControlError(cause)
            }
        }
    }
}

extension WindowTarget {
    public init(text: String?) throws(WindowControlError) {
        func finite(_ text: Substring) -> Double? { Double(text).flatMap { $0.isFinite ? $0 : nil } }
        let text = text ?? ""
        let parts = text.wholeMatch(of: /([^:]*)(?::([^,:]*)(?:,([^,:]*))?)?/)?.output
        let target: Self? =
            switch (parts?.1.lowercased(), parts?.2, parts?.3) {
            case ("focused", nil, nil), ("", nil, nil): .focused
            case ("frontmost", nil, nil): .frontmost
            case ("window", let id?, nil): WindowSnapshot.ID(String(id)).map { .window(id: $0) } ?? UUID(uuidString: String(id)).map { .instance(id: $0) }
            case ("app", let bundleID?, nil) where !bundleID.isEmpty: .application(bundleID: String(bundleID))
            case ("cursor", let x?, let y?): finite(x).flatMap { x in finite(y).map { y in .underCursor(point: CGPoint(x: x, y: y)) } }
            default: nil
            }
        self = try WindowControlError.require(target, or: .unknownTarget(text))
    }
}

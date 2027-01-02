internal import AsyncAlgorithms
internal import Concurrency
internal import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
internal import IdentifiedCollections
internal import JSONRPC
public import Keyboard
internal import OrderedCollections
public import System
public import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

public enum WindowQuery: String, Codable, Hashable, Sendable, CaseIterable {
    case state
    case windows
    case displays
    case focusedWindow
    case zones
    case edgeHidden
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
        case .edgeHidden: .edgeHidden(entries: snapshot.edgeHidden)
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
        let path = verb.map { _ in Array(steps.dropFirst()) } ?? steps
        try WindowControlError.require((verb != .query || path.count <= 1) && !steps.isEmpty && path.count <= 3, .invalidURL(url.absoluteString))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var fields = Dictionary(items.lazy.compactMap { item in item.value.map { text in (item.name, text) } }) { _, latest in latest }
        switch verb {
        case .query: self = try (path.first ?? fields["kind"]).map { text throws(WindowControlError) in .query(kind: try .decoded(from: .string(text))) } ?? .query()
        case .execute, .command, nil:
            let target = fields.removeValue(forKey: "target")
            let modifiers = (fields.removeValue(forKey: "modifiers") ?? "").split(separator: ",")
            let command =
                switch path.first {
                case nil: try WindowCommand.decoded(from: JSONValue(fragment: WindowControlError.require(fields["command"], or: .invalidURL(url.absoluteString))))
                case .some: try WindowCommand(path: path, fields: fields)
                }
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
    case edgeHidden(entries: [EdgeHiddenWindow<WindowSnapshot.ID>])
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
        @Sendable func dispatch() async throws(WindowControlError) -> WindowControlReply {
            try WindowControlError.checkCancellation()
            return switch request {
            case .execute(let command, let target, let modifiers): .executed(summary: try await self.execute(command, on: target, modifiers: modifiers))
            case .query(let kind), .observe(let kind): await kind.reply(for: self.snapshot)
            }
        }
        switch timeout {
        case let limit? where limit > .zero:
            do throws(WindowControlError) { return try await Task.withDeadline(in: limit, clock: clock, or: .requestTimedOut, dispatch) } catch {
                try WindowControlError.checkCancellation()
                throw error
            }
        case nil, .some: return try await dispatch()
        }
    }

    public nonisolated func serve(
        at socketPath: FilePath, _ settings: WindowSettings.Socket = .init(), onReady: @escaping @Sendable () -> Void = {}, onDrop: @escaping @Sendable (WindowControlError) -> Void = { _ in }
    ) async throws(WindowControlError) {
        let server = JSONRPC.Server(
            on: .socket(socketPath), configuration: settings.server, onReady: onReady, onDrop: { onDrop(.rpc($0)) },
            { (request: WindowControlRequest) async throws(WindowControlError) -> JSONRPC.Server.Response in
                switch request {
                case .observe(let kind): .stream(await self.snapshots().map(kind.reply).removeDuplicates())
                case .execute, .query: .value(try await self.handle(request, timeout: settings.requestTimeout))
                }
            })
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
            do throws(WindowControlError) { return try .decoded(from: .object(object)) } catch .malformedRequest(.typeMismatch(let type, let context)) where type == String.self {
                let failure = WindowControlError.malformedRequest(.typeMismatch(type, context))
                let name = try WindowControlError.require(context.codingPath.last?.stringValue, or: failure)
                let owner: [String] =
                    switch (frameAction, payload[name]) {
                    case (.some, nil): ["by"]
                    case (nil, _), (.some, .some): []
                    }
                let literal = try WindowControlError.require(fields[name].map(JSONValue.string), or: failure)
                try WindowControlError.require(literal != values[name] && context.codingPath.dropLast().map(\.stringValue) == owner, failure)
                return try command(stating: values.merging([name: literal]) { _, replacement in replacement })
            }
        }
        self =
            switch (path.count, path.first.flatMap { WindowCommandEntity.catalog[id: $0] }) {
            case (1, let entry?): entry.command
            default: try command(stating: fields.mapValues(JSONValue.init(fragment:)))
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
    private enum Address: String {
        case implicit = ""
        case focused, frontmost, window, windows, app, cursor
    }

    public init(text: String?) throws(WindowControlError) {
        let text = text ?? ""
        let components = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let fields = components.dropFirst().first?.split(separator: ",", omittingEmptySubsequences: false) ?? []
        let address = try WindowControlError.require(Address(rawValue: components.first?.lowercased() ?? ""), or: .unknownTarget(text))
        let target: Self? =
            switch (address, fields.count) {
            case (.focused, 0), (.implicit, 0): .focused
            case (.frontmost, 0): .frontmost
            case (.window, 1): WindowSnapshot.ID(String(fields[0])).map { .window(id: $0) } ?? UUID(uuidString: String(fields[0])).map { .instance(id: $0) }
            case (.windows, 1...):
                .windows(ids: OrderedSet(try fields.map { field throws(WindowControlError) in try WindowControlError.require(WindowSnapshot.ID(String(field)), or: .unknownTarget(text)) }))
            case (.app, 1) where !fields[0].isEmpty && !fields[0].contains(":"): .application(bundleID: String(fields[0]))
            case (.cursor, 0): .underCursor()
            case (.cursor, 2): Double(fields[0]).flatMap { x in Double(fields[1]).map { y in CGPoint(x: x, y: y) } }.flatMap { point in point.isFinite ? .underCursor(point: point) : nil }
            case (.focused, _), (.implicit, _), (.frontmost, _), (.app, _), (.window, _), (.windows, _), (.cursor, _): nil
            }
        self = try WindowControlError.require(target, or: .unknownTarget(text))
    }
}

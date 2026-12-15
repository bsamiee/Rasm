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

private enum Verb: String {
    case query
    case execute
    case command
}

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

// --- [MODELS] --------------------------------------------------------------------------

public enum WindowControlRequest: Codable, Hashable, Sendable {
    case execute(command: WindowCommand, target: WindowTarget = .focused, modifiers: ModifierMask = [])
    case query(kind: WindowQuery = .state)
    case observe(kind: WindowQuery = .state)
}

@TaggedCodable public enum WindowControlReply: Equatable, Sendable {
    case executed(summary: CommandExecutionSummary)
    case desktop(snapshot: DesktopSnapshot)
    case windows(items: [WindowSnapshot], projected: Set<WindowSnapshot.ID>)
    case displays(items: [DisplayFrame])
    case focusedWindow(window: WindowSnapshot?)
    case zones(store: ZoneStore)
    case stashed(entries: [StashEntry<WindowSnapshot.ID>])
    case workspaces(current: [WorkspaceSnapshot], layouts: [WorkspaceLayoutSnapshot], active: LogicalWorkspaceKey?, placement: WorkspacePlacementProgress?)
    case interactionMode(mode: DesktopSnapshot.Mode)
}

extension KeyedDecodingContainer {
    fileprivate func decode(_: WindowTarget.Type, forKey key: Key) throws(DecodingError) -> WindowTarget { try decodeField(forKey: key, as: WindowTarget?.self) ?? .focused }

    fileprivate func decode(_: ModifierMask.Type, forKey key: Key) throws(DecodingError) -> ModifierMask { try decodeField(forKey: key, as: ModifierMask?.self) ?? [] }

    fileprivate func decode(_: WindowQuery.Type, forKey key: Key) throws(DecodingError) -> WindowQuery { try decodeField(forKey: key, as: WindowQuery?.self) ?? .state }
}

// --- [SERVICES] ------------------------------------------------------------------------

extension WindowController {
    public nonisolated func handle(_ request: WindowControlRequest, timeout: Duration? = nil, clock: some Clock<Duration> = SuspendingClock()) async throws(WindowControlError) -> WindowControlReply {
        let dispatch: @Sendable () async throws(WindowControlError) -> WindowControlReply = { () async throws(WindowControlError) in
            switch request {
            case .execute(let command, let target, let modifiers): .executed(summary: try await self.execute(command, target: target, modifiers: modifiers))
            case .query(let kind), .observe(let kind): await kind.reply(for: self.snapshot)
            }
        }
        return switch timeout {
        case let limit? where limit > .zero: try await Task.withTimeout(limit, expired: WindowControlError(.requestTimedOut), clock: clock, dispatch)
        case .some, .none: try await dispatch()
        }
    }

    public nonisolated func serve(
        at socketPath: FilePath, requestTimeout: Duration? = nil, maxConcurrentCalls: Int? = nil, maxLineBytes: Int = .max, allowedUser: UserID? = nil, onReady: @escaping @Sendable () -> Void = {},
        onDrop: @escaping @Sendable (WindowControlError) -> Void = { _ in }
    ) async throws(WindowControlError) {
        let configuration = JSONRPC.Server.Configuration(allowedUser: allowedUser, maxConcurrentCalls: maxConcurrentCalls, maxLineBytes: max(1, maxLineBytes))
        let drop: @Sendable (JSONRPCError) -> Void = { error in onDrop(WindowControlError(.rpc(error))) }
        let server = JSONRPC.Server(on: .socket(socketPath.url), configuration: configuration, onReady: onReady, onDrop: drop) {
            (request: WindowControlRequest) async throws(WindowControlError) -> JSONRPC.Server.Response in
            switch request {
            case .observe(let kind): .stream(await self.snapshots().map { snapshot in kind.reply(for: snapshot) }.removeDuplicates())
            case .execute, .query: .value(try await self.handle(request, timeout: requestTimeout))
            }
        }
        try await WindowControlError.catching(as: WindowControlError.Reason.rpc, server.run)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

extension WindowControlRequest {
    public init(_ url: URL, scheme: String) throws(WindowControlError) {
        let (text, scheme) = (url.absoluteString, scheme.lowercased())
        let steps = ([url.host(percentEncoded: false) ?? ""] + url.pathComponents).filter { step in !["", "/"].contains(step) }
        let verb = steps.first.flatMap { step in Verb(rawValue: step.lowercased()) }
        let path = steps.dropFirst(verb == nil ? 0 : 1)
        let parameters = [QueryParameter: String](
            parameters: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).compactMap { item in item.value.map { value in (item.name, value) } })
        let kind = path.first ?? parameters[.kind]
        self =
            switch (url.scheme?.lowercased(), verb, path.first) {
            case (scheme, .query, _):
                switch (kind, kind.flatMap(WindowQuery.init(rawValue:))) {
                case (_, let query?): .query(kind: query)
                case (nil, nil): .query()
                case (let text?, nil): throw WindowControlError(.invalidQueryParameter(parameter: .kind, value: text))
                }
            case (scheme, _, let name?):
                try .execute(command: parameters.command(named: name), target: WindowTarget(text: parameters[.target] ?? path.dropFirst().first), modifiers: parameters.modifiers)
            case (scheme, .execute, nil), (scheme, .command, nil):
                try .execute(
                    command: parameters.value(.command) { text in
                        switch Result(catching: { try JSONDecoder().decode(WindowCommand.self, from: Data(text.utf8)) }) {
                        case .success(let command): command
                        case .failure: nil
                        }
                    }, target: WindowTarget(text: parameters[.target]), modifiers: parameters.modifiers)
            case (scheme, nil, nil): throw WindowControlError(.invalidURL(text))
            case (_, _, _): throw WindowControlError(.unsupportedScheme(expected: scheme, actual: url.scheme))
            }
    }
}

extension WindowCommand {
    public init(named name: String, parameters: [String: String] = [:]) throws(WindowControlError) {
        self = try [QueryParameter: String](parameters: parameters.map { field in (field.key, field.value) }).command(named: name)
    }
}

extension [QueryParameter: String] {
    // --- [INITIALIZATION]

    fileprivate init(parameters: some Sequence<(String, String)>) {
        self.init(parameters.compactMap { name, value in QueryParameter(rawValue: name.lowercased()).map { parameter in (parameter, value) } }, uniquingKeysWith: { _, latest in latest })
    }

    // --- [COMMANDS]

    fileprivate var modifiers: ModifierMask {
        get throws(WindowControlError) {
            try value(.modifiers, default: []) { text in
                let names = text.split(separator: ",", omittingEmptySubsequences: false)
                let values = names.compactMap { name in Modifier(rawValue: name.lowercased()) }
                return values.count == names.count ? ModifierMask(modifiers: values) : nil
            }
        }
    }

    fileprivate func command(named name: String) throws(WindowControlError) -> WindowCommand {
        switch name.lowercased() {
        case "snap-edge": try .snapEdge(edge: value(.edge, decode: DisplayDirection.named))
        case "stash": try .stash(edge: value(.edge, decode: DisplayDirection.named))
        case "unstash": try .unstash(edge: value(.edge, decode: DisplayDirection.named))
        case "zone": try .zone(index: value(.index))
        case "zone-span": try .zoneSpan(start: value(.start), end: value(.end))
        case "tile-focus": try .tileFocus(direction: value(.direction))
        case "tile-swap": try .tileSwap(direction: value(.direction))
        case "tile-move": try .tileMove(direction: value(.direction))
        case "tile-layout": try .tileLayout(style: value(.style))
        case "tile-all": try .tileAll(columns: optionalValue(.columns) { text in Int(text).flatMap { $0 > 0 ? $0 : nil } })
        case "strip-move": try .stripMove(offset: value(.offset))
        case "strip-consume": try .stripConsume(direction: value(.direction))
        case "strip-resize":
            switch try (optionalValue(.ratio, decode: finite), optionalValue(.points, decode: finite), self[.mode]?.lowercased()) {
            case (let ratio?, _, _): .stripResize(size: .fraction(ratio: ratio))
            case (nil, let points?, _): .stripResize(size: .points(value: points))
            case (nil, nil, "fill"): .stripResize(size: .fillRemaining)
            case (nil, nil, _): throw WindowControlError(.missingQueryParameter(.ratio))
            }
        case "switcher-move": try .switcherMove(direction: value(.direction))
        case "switcher-action": try .switcherAction(action: value(.action))
        case "switcher-open": try .switcherOpen(slot: value(.slot, default: 1))
        case "edit-zones": .editZones
        case "zone-quick-switch": try .zones(action: .quickSwitch(hotkey: value(.index), displayID: optionalValue(.display, decode: DisplayFrame.ID.init)))
        case "workspace-capture": try .workspace(action: .capture(named: value(.name) { text in text }, reviewing: true))
        case "workspace-apply": try .workspace(action: .applyNamed(name: value(.name) { text in text }))
        case "workspace-delete": try .workspace(action: .delete(id: value(.id) { text in UUID(uuidString: text).map(WorkspaceLayoutSnapshot.ID.init(rawValue:)) }))
        case "workspace-switch": try .workspace(action: .switchTo(slot: workspaceSlot(), on: self[.display] == nil && self[.space] == nil ? nil : workspaceSurface()))
        case "scratchpad-toggle": try .workspace(action: .toggleScratchpad(name: value(.name) { text in text }))
        case "workspace-layout-mode":
            switch (self[.display], self[.space], self[.slot]) {
            case (nil, nil, nil): try .workspace(action: .setLayoutMode(mode: value(.mode)))
            case (nil, .some, nil): try .workspace(action: .setLayoutMode(on: .space(id: spaceID()), mode: value(.mode)))
            default: try .workspace(action: .setLayoutMode(on: .logical(key: workspaceKey()), mode: value(.mode)))
            }
        case "workspace-move": try .workspace(action: .moveWindow(workspace: workspaceKey()))
        case "display":
            try .display(
                selector: value(.selector) { text in
                    switch (text.lowercased(), DisplayDirection(rawValue: text.lowercased()), Int(text)) {
                    case ("next", _, _): .next
                    case ("previous", _, _): .previous
                    case (_, let direction?, _): .direction(direction: direction)
                    case (_, nil, let slot?) where slot > 0: .index(slot: slot)
                    case (_, nil, _): nil
                    }
                })
        case "space":
            try .space(
                selector: value(.selector) { text in
                    switch (text.lowercased(), Int(text)) {
                    case ("next", _): .next
                    case ("previous", _): .previous
                    case (_, let slot?) where slot > 0: .index(slot: slot)
                    case (_, _): nil
                    }
                })
        case "system": try .system(command: value(.command))
        case "grid":
            try .place(
                action: .region(
                    rect: WindowPlacement.gridRegion(
                        columns: value(.columns), rows: value(.rows), column: value(.column), row: value(.row), columnSpan: value(.columnSpan, default: 1), rowSpan: value(.rowSpan, default: 1))))
        case "move": try .place(action: .move(delta: CGVector(dx: value(.dx) as Double, dy: value(.dy) as Double)))
        case "resize": try .place(action: .resize(edge: value(.edge, decode: DisplayDirection.named), delta: value(.delta), pinThreshold: value(.pin, default: 0)))
        case "adjust-size": try .place(action: .adjustSize(axis: value(.axis), delta: value(.delta), pinThreshold: value(.pin, default: 0)))
        case "scale":
            try .place(
                action: .scale(axes: [.horizontal, .vertical], factor: value(.factor), minimum: CGSize(width: value(.minWidth, default: 0) as Double, height: value(.minHeight, default: 0) as Double)))
        case "sized":
            try .place(
                action: .custom(
                    placement: CustomPlacement(
                        positionMode: .anchor(anchor: value(.anchor, default: .center)), sizeMode: .fixed(size: CGSize(width: value(.width) as Double, height: value(.height) as Double)))))
        case let id:
            switch WindowCommandEntity.catalog.first(where: { entity in entity.id == id }) {
            case let entity?: entity.command
            case nil: throw WindowControlError(.unknownCommand(name))
            }
        }
    }

    // --- [VALUES]

    private func spaceID() throws(WindowControlError) -> Tagged<Space, UInt64> { try value(.space) { text in UInt64(text).flatMap { id in id > 0 ? Tagged(rawValue: id) : nil } } }

    private func workspaceSlot() throws(WindowControlError) -> Tagged<VirtualWorkspace, Int> { try value(.slot) { text in Int(text).flatMap { index in index > 0 ? Tagged(rawValue: index) : nil } } }

    private func workspaceSurface() throws(WindowControlError) -> ZoneSurfaceKey { try ZoneSurfaceKey(displayUUID: value(.display, decode: UUID.init(uuidString:)), spaceID: spaceID()) }

    private func workspaceKey() throws(WindowControlError) -> LogicalWorkspaceKey { try LogicalWorkspaceKey(surface: workspaceSurface(), slot: workspaceSlot()) }

    private func optionalValue<Decoded>(_ parameter: QueryParameter, decode: (String) -> Decoded?) throws(WindowControlError) -> Decoded? {
        switch self[parameter] {
        case let text? where !text.isEmpty:
            switch decode(text) {
            case let value?: value
            case nil: throw WindowControlError(.invalidQueryParameter(parameter: parameter, value: text))
            }
        case .some, .none: nil
        }
    }

    fileprivate func value<Decoded>(_ parameter: QueryParameter, default fallback: Decoded? = nil, decode: (String) -> Decoded?) throws(WindowControlError) -> Decoded {
        switch try optionalValue(parameter, decode: decode) ?? fallback {
        case let value?: value
        case nil: throw WindowControlError(.missingQueryParameter(parameter))
        }
    }

    private func value(_ parameter: QueryParameter, default fallback: Int? = nil) throws(WindowControlError) -> Int { try value(parameter, default: fallback) { text in Int(text) } }

    private func value(_ parameter: QueryParameter, default fallback: Double? = nil) throws(WindowControlError) -> Double { try value(parameter, default: fallback, decode: finite) }

    private func value<Decoded: RawRepresentable<String>>(_ parameter: QueryParameter, default fallback: Decoded? = nil) throws(WindowControlError) -> Decoded {
        try value(parameter, default: fallback) { text in Decoded(rawValue: text) ?? Decoded(rawValue: text.lowercased()) }
    }
}

extension DisplayDirection {
    fileprivate static func named(_ text: String) -> Self? {
        switch text.lowercased() {
        case "left", "leading", "minx": .left
        case "right", "trailing", "maxx": .right
        case "top", "up", "miny": .up
        case "bottom", "down", "maxy": .down
        default: nil
        }
    }
}

extension WindowTarget {
    public init(text: String?) throws(WindowControlError) {
        let text = text ?? ""
        let parts = text.wholeMatch(of: /([^:]*)(?::([^,]*)(?:,(.*))?)?/)?.output
        let target: Self? =
            switch (parts?.1.lowercased(), parts?.2, parts?.3) {
            case ("focused", nil, nil), ("", nil, nil): .focused
            case ("frontmost", nil, nil): .frontmost
            case ("window", let id?, nil): WindowSnapshot.ID(String(id)).map { id in .window(id: id) }
            case ("app", let bundleID?, nil) where !bundleID.isEmpty: .application(bundleID: String(bundleID))
            case ("cursor", let x?, let y?): finite(x).flatMap { x in finite(y).map { y in .underCursor(point: CGPoint(x: x, y: y)) } }
            default: nil
            }
        self =
            switch target {
            case let target?: target
            case nil: throw WindowControlError(.unknownTarget(text))
            }
    }
}

private func finite(_ text: some StringProtocol) -> Double? { Double(text).flatMap { number in number.isFinite ? number : nil } }

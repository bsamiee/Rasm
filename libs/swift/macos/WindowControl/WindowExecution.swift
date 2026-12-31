public import Applications
internal import Concurrency
internal import Containers
public import CoreGraphics
public import Desktop
internal import Encoding
public import Foundation
public import Keyboard
internal import OrderedCollections
public import Tagged
public import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

public struct CommandExecutionSummary: Equatable, Codable, Sendable {
    public let command: WindowCommand
    public let target: WindowTarget
    public let modifiers: Set<Modifier>
    public let resolvedWindow: WindowSnapshot?
    public let submitted: [WindowSnapshot.ID: SystemWindowCommand]
    public let minimizationChanged: [UUID: Bool]
    public let placement: WorkspacePlacementProgress?
    public let frames: [WindowFrameChange]
    public let spaceSwitch: NativeSpaceSwitch?
    public let movedToSpace: SpaceRecord.ID?
    public let focusedWindowID: WindowSnapshot.ID?

    public var resolvedWindowID: WindowSnapshot.ID? { resolvedWindow?.id }
}

extension WindowController {
    public enum Hit: Sendable {
        case titleBar(WindowSnapshot, application: RunningApplication?)
        case content(WindowSnapshot)
        case control(WindowSnapshot)
        case dockItem(application: RunningApplication?, windows: [WindowSnapshot])
        case menuBar
        case window(WindowSnapshot)

        var window: WindowSnapshot? {
            switch self {
            case .titleBar(let window, _), .content(let window), .control(let window), .window(let window): window
            case .dockItem, .menuBar: nil
            }
        }

        var titled: WindowSnapshot? {
            switch self {
            case .titleBar(let window, _): window
            case .content, .control, .dockItem, .menuBar, .window: nil
            }
        }
    }

    public struct Preview: Equatable, Sendable {
        enum Solution: Equatable, Sendable {
            case placement(WindowPlacement)
            case zones(ZonePreview.Selection, CGRect)
        }

        public let display: Display
        public let surface: ZoneSurfaceKey
        public let placement: WindowCommand.Placement
        public let window: WindowSnapshot
        let issuer: UUID
        let source: Display
        let sourceSurface: ZoneSurfaceKey
        let padding: PaddingPolicy
        let minimumSize: CGSize
        let solution: Solution

        public var frame: CGRect {
            switch solution {
            case .placement(let placement): placement.frame
            case .zones(_, let frame): frame
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {

    // --- [COMMANDS]

    @discardableResult public func open(_ url: URL) async throws(WindowControlError) -> WindowControlReply {
        let request = try WindowControlRequest(url, scheme: WindowControlError.require(scheme, or: .invalidURL(url.absoluteString)))
        try await ready?.value()
        return try await handle(request)
    }

    static func withReadyDesktop<Value>(
        lock: AsyncLock<Never>, ready: () -> Deferred<Void, WindowControlError>?, stopped: () -> Bool, _ operation: (_ isOneShot: Bool) async throws(WindowControlError) -> Value
    ) async throws(WindowControlError) -> Value {
        let opening = ready()
        try await opening?.value()
        let attempt = try await lock.withLock { () async throws(WindowControlError) -> Value? in
            try WindowControlError.require(!stopped(), .windowServer(.notOpen))
            try WindowControlError.checkCancellation()
            return ready() === opening ? try await operation(opening == nil) : nil
        }
        switch attempt {
        case let value?: return value
        case nil: return try await withReadyDesktop(lock: lock, ready: ready, stopped: stopped, operation)
        }
    }

    private func withCommandTarget<Value>(_ operation: () async throws(WindowControlError) -> Value) async throws(WindowControlError) -> Value {
        try await Self.withReadyDesktop(
            lock: lock, ready: { ready }, stopped: { stop.isResolved },
            { isOneShot async throws(WindowControlError) in
                switch (isOneShot, supplied) {
                case (true, nil): try await observeTopology(in: liveSession())
                default: ()
                }
                try WindowControlError.checkCancellation()
                return try await operation()
            })
    }

    // --- [TARGETS]

    public func hit(at point: CGPoint) async throws(WindowControlError) -> Hit? {
        try await withCommandTarget { () async throws(WindowControlError) in
            let hit = try await operations().hit(point, state)
            try WindowControlError.checkCancellation()
            return hit
        }
    }

    private func selection(for target: WindowTarget, isRequired: Bool) async throws(WindowControlError) -> WindowSnapshot? {
        let selected: WindowSnapshot?
        switch target {
        case .underCursor(let point) where isRequired: selected = try await pointed(at: point)
        case .instance: selected = state.resolveWindow(for: target)
        case _ where isRequired: selected = state.resolveWindow(for: target)
        default: return nil
        }
        let window = try WindowControlError.require(selected, or: .windowNotFound)
        let live = supplied == nil ? try await liveSession() : nil
        _ = try WindowControlError.catching { try live?.current(window) }
        return window
    }

    private func pointed(at point: CGPoint) async throws(WindowControlError) -> WindowSnapshot? {
        switch supplied {
        case let supplied?: return try await supplied.hit(point, state)?.window.flatMap(state.current)
        case nil:
            let live = try await liveSession()
            let record = try WindowControlError.catching { try live.connection.window(at: point, reading: []) }
            return record.flatMap { record in record.acceptsPointerInput ? state.windows[.init(rawValue: record.id)].flatMap { window in window.matches(record) ? window : nil } : nil }
        }
    }

    // --- [PREVIEWS]

    public func preview(_ placement: WindowCommand.Placement, for window: WindowSnapshot, on displayID: Display.ID) async throws(WindowControlError) -> Preview? {
        try await withCommandTarget { () async throws(WindowControlError) in try proposal(placement, for: window, on: displayID) }
    }

    public func commit(_ preview: Preview) async throws(WindowControlError) -> CommandExecutionSummary {
        try await withCommandTarget { () async throws(WindowControlError) in
            try WindowControlError.require(preview.issuer == identity, .stalePreview)
            let instance = try WindowControlError.require(preview.window.instance, or: .windowNotFound)
            try WindowControlError.require(preview == proposal(preview.placement, for: preview.window, on: preview.display.id), .stalePreview)
            return try await deliver(.place(preview.placement), target: .instance(id: instance), window: preview.window, modifiers: [], preview: preview)
        }
    }

    private func proposal(_ placement: WindowCommand.Placement, for window: WindowSnapshot, on displayID: Display.ID) throws(WindowControlError) -> Preview? {
        let current = try WindowControlError.require(state.current(window), or: .windowNotFound)
        let isUnchanged = (current.frame, current.displayID, current.spaceID) == (window.frame, window.displayID, window.spaceID)
        let isPlaceable = isUnchanged && current.nativeMembershipConfirmed && state.isProjectedVisible(current) && !current.isFullscreen && !state.isSetAside(window.id)
        switch (state.display(id: window.displayID), state.display(id: displayID)) {
        case (let source?, let destination?) where isPlaceable && isAttached(source) && isAttached(destination):
            let (from, surface) = (state.surfaceKey(for: source), state.surfaceKey(for: destination))
            let isReachable =
                from.spaceID != 0 && surface.spaceID != 0 && (current.isSticky || from.spaceID == current.spaceID) && (state.managedSurfaces.isEmpty || state.managedSurfaces.contains(surface))
            let solution: Preview.Solution? =
                switch placement {
                case .undo: nil
                case .grid, .initial, .frame: state.placement(of: placement, for: current, on: destination).map(Preview.Solution.placement)
                case .zone, .zoneSpan: state.zoneSelection(placement, on: destination).map { selection, frame in .zones(selection, frame) }
                }
            let isShown = try isReachable ? isConfirmed(current, in: from.spaceID) : false
            return (isShown ? solution : nil).map { solution in
                Preview(
                    display: destination, surface: surface, placement: placement, window: window, issuer: identity, source: source, sourceSurface: from, padding: state.policy.padding,
                    minimumSize: state.policy.minimumWindowSize, solution: solution)
            }
        default: return nil
        }
    }

    private func isConfirmed(_ window: WindowSnapshot, in space: SpaceRecord.ID) throws(WindowControlError) -> Bool {
        do throws(WindowServerError) {
            let record = try session?.current(window, reading: [.spaces])
            return record.map { record in record.bounds == window.frame && record.acceptsPointerInput && (window.isSticky || record.spaceIDs?.contains(space) == true) } ?? (supplied != nil)
        } catch .noSuchProcess, .absent { throw .windowNotFound } catch { throw .windowServer(error) }
    }

    private func isAttached(_ display: Display) -> Bool {
        let isObserved = supplied?.isCurrent(display.configuration) ?? (observer.displays?.isCurrent == true && display.configuration.isCurrentAttachment)
        return isObserved && display.isUsable && display.usableBounds.isFiniteNonEmpty
    }

    // --- [EXECUTION]

    public func execute(_ command: WindowCommand, target: WindowTarget = .focused, modifiers: Set<Modifier> = []) async throws(WindowControlError) -> CommandExecutionSummary {
        try await withCommandTarget { () async throws(WindowControlError) in
            let window = try await selection(for: target, isRequired: command.requiresTargetWindow(shiftHeld: modifiers.contains(.shift)))
            return try await deliver(command, target: target, window: window, modifiers: modifiers)
        }
    }

    public func applyWorkspaceLayout(_ id: WorkspaceLayoutSnapshot.ID, onProgress: @Sendable (WorkspacePlacementProgress) -> Void = { _ in }) async throws(WindowControlError) {
        let updates = placements.stream()
        let started = try await execute(.workspace(.apply(id: id))).placement
        let revision = try WindowControlError.require(started, or: .layoutNotFound(id.rawValue.uuidString)).revision
        let settled = await updates.first { placement in
            switch placement.revision {
            case revision:
                onProgress(placement)
                return placement.pending == 0
            default: return false
            }
        }
        switch settled {
        case .some: ()
        case nil:
            try WindowControlError.checkCancellation()
            throw .windowServer(.notOpen)
        }
    }

    private func deliver(
        _ command: WindowCommand, target: WindowTarget, window: WindowSnapshot?, modifiers: Set<Modifier>, preview: Preview? = nil
    ) async throws(WindowControlError) -> CommandExecutionSummary {
        let shiftHeld = modifiers.contains(.shift)
        try WindowControlError.checkCancellation()
        try refusal(of: command, for: window, shiftHeld: shiftHeld)?.raise()
        let revision = state.workspacePlacementRevision
        let result = try await apply(.execute(command: command, target: target, window: window, shiftHeld: shiftHeld, preview: preview))
        let placement = revision == state.workspacePlacementRevision ? nil : state.pendingWorkspacePlacement?.progress
        return CommandExecutionSummary(
            command: command, target: target, modifiers: modifiers, resolvedWindow: window, submitted: result.submitted, minimizationChanged: result.minimizationChanged, placement: placement,
            frames: result.frames, spaceSwitch: result.spaceSwitch, movedToSpace: result.movedToSpace, focusedWindowID: state.focusedWindowID)
    }

    private func refusal(of command: WindowCommand, for window: WindowSnapshot?, shiftHeld: Bool) -> WindowControlError? {
        func refusal(of destination: WorkspaceTarget) -> WindowControlError? { state.workspaceKey(for: destination).map(state.accepts) == true ? nil : .windowServer(.absent) }
        return switch command {
        case .paired(let primary, let opposite): self.refusal(of: shiftHeld ? opposite : primary, for: window, shiftHeld: false)
        case .workspace(.setLayoutMode(let destination, _)): refusal(of: destination)
        case .workspace(.moveWindow) where window.flatMap(state.workspaceMembershipSource(for:)) == nil: .windowNotFound
        case .workspace(.moveWindow(let destination)): refusal(of: .logical(key: destination))
        case .workspace(.switchTo(let slot, let surface)):
            (surface ?? state.activeDisplay.map(state.surfaceKey(for:))).map { surface in refusal(of: .logical(key: LogicalWorkspaceKey(surface: surface, slot: slot))) } ?? .windowServer(.absent)
        case .workspace(.applyNamed(let name)) where state.workspaceLayout(named: name) == nil: .layoutNotFound(name)
        case .workspace(.apply(let id)) where state.workspaceLayouts[id] == nil, .workspace(.delete(let id)) where state.workspaceLayouts[id] == nil: .layoutNotFound(id.rawValue.uuidString)
        case _ where command.requiresTargetWindow(shiftHeld: shiftHeld) && window == nil: .windowNotFound
        default: nil
        }
    }
}

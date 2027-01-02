internal import Algorithms
public import Applications
public import CasePaths
internal import Concurrency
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
    public let windows: [WindowSnapshot]
    public let submitted: [WindowSnapshot.ID: SystemWindowCommand]
    public let minimizationChanged: [UUID: Bool]
    public let placement: WorkspacePlacementProgress?
    public let frames: [WindowFrameChange]
    public let spaceSwitch: NativeSpaceSwitch?
    public let movedToSpace: SpaceRecord.ID?
    public let focusedWindowID: WindowSnapshot.ID?
}

extension WindowController {
    @CasePathable @dynamicMemberLookup public enum Hit: Sendable {
        case titleBar(WindowSnapshot, application: RunningApplication?)
        case content(WindowSnapshot)
        case control(WindowSnapshot)
        case dockItem(application: RunningApplication?, windows: [WindowSnapshot])
        case menuBar
        case miss
        case window(WindowSnapshot)

        public var window: WindowSnapshot? {
            switch self {
            case .titleBar(let window, _), .content(let window), .control(let window), .window(let window): window
            case .dockItem, .menuBar, .miss: nil
            }
        }

        var titled: WindowSnapshot? { self.titleBar?.0 }
    }

    public struct Preview: Equatable, Sendable {
        enum Solution: Equatable, Sendable {
            case placement(WindowPlacement)
            case zones(ZonePreview.Selection, CGRect)

            var frame: CGRect {
                switch self {
                case .placement(let placement): placement.frame
                case .zones(_, let frame): frame
                }
            }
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

        public var frame: CGRect { solution.frame }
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
            return try await ready() === opening ? operation(opening == nil) : nil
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
                switch supplied {
                case nil where isOneShot:
                    try await observeTopology(in: liveSession())
                    try WindowControlError.checkCancellation()
                    return try await operation()
                case .some, nil: return try await operation()
                }
            })
    }

    // --- [TARGETS]

    public func hit(at point: CGPoint) async throws(WindowControlError) -> Hit { try await withCommandTarget { () async throws(WindowControlError) in try await hitTest(point) } }

    private func hitTest(_ point: CGPoint) async throws(WindowControlError) -> Hit {
        let hit = try await operations().hit(point, state)
        try WindowControlError.checkCancellation()
        return hit ?? .miss
    }

    private func selection(
        for target: WindowTarget, scope: WindowCommand.Targeting?, hit: Result<Hit, WindowControlError>?
    ) async throws(WindowControlError) -> (windows: [WindowSnapshot], application: RunningApplication?) {
        switch (target, scope) {
        case (.windows(let ids), _): return (try members(of: ids, for: scope), nil)
        case (.underCursor(let point), let scope?) where scope.requiresWindow: return try await pointed(at: point, hit: hit, for: scope)
        case (.instance, _), (_, .window), (_, .application), (_, .lead):
            return ([try WindowControlError.require(state.resolveWindow(for: target), or: target == .focused ? state.focusFailure ?? .windowNotFound : .windowNotFound)], nil)
        case (_, .arrangement), (_, nil): return ([], nil)
        }
    }

    private func members(of ids: OrderedSet<WindowSnapshot.ID>, for scope: WindowCommand.Targeting?) throws(WindowControlError) -> [WindowSnapshot] {
        let members = ids.compactMap { id in state.windows[id] }
        let anchor = try WindowControlError.require(members.first, or: .windowNotFound)
        try WindowControlError.require(members.count == ids.count, .windowNotFound)
        let isAccepted =
            switch scope {
            case .arrangement?:
                members.allSatisfy { window in
                    window.displayID == anchor.displayID && window.spaceID == anchor.spaceID && !window.isFullscreen && state.isProjectedVisible(window) && !state.isSetAside(window.id)
                }
            case .lead?: members.count == 1
            case .window?, .application?: true
            case nil: false
            }
        try WindowControlError.require(isAccepted, .windowServer(.refused))
        return members
    }

    private func pointed(
        at point: CGPoint?, hit: Result<Hit, WindowControlError>?, for scope: WindowCommand.Targeting
    ) async throws(WindowControlError) -> (windows: [WindowSnapshot], application: RunningApplication?) {
        let selected =
            switch hit {
            case let captured?: try captured.get()
            case nil: try await hitTest(WindowControlError.require(point ?? CGEvent(source: nil)?.location, or: .windowNotFound))
            }
        switch selected {
        case .dockItem(let application, let windows):
            let members = windows.compactMap(state.current).filter { member in !member.isFullscreen && !state.isSetAside(member.id) && (application == nil || application?.process == member.process) }
                .uniqued(on: \.id)
            let front = try WindowControlError.require(members.first, or: .windowNotFound)
            return (scope == .application ? members : [front], application)
        case .menuBar: return ([try WindowControlError.require(state.resolveWindow(for: .focused), or: state.focusFailure ?? .windowNotFound)], nil)
        case .titleBar, .content, .control, .window, .miss: return ([try WindowControlError.require(selected.window.flatMap(state.current).flatMap(state.projectedTarget), or: .windowNotFound)], nil)
        }
    }

    private func resolves(_ target: WindowTarget) -> Bool {
        switch target {
        case .windows(let ids): !ids.isEmpty && ids.allSatisfy { state.windows[$0] != nil }
        case .window, .instance, .focused, .frontmost, .application, .underCursor: state.resolveWindow(for: target) != nil
        }
    }

    private func appears(_ target: WindowTarget, within limit: Duration) async throws(WindowControlError) -> Bool {
        let desktops = snapshots()
        let arrival = try await Task.withDeadline(in: limit, clock: clock) { [self] () async throws(WindowControlError) in
            let found = await desktops.first { @Sendable _ in await resolves(target) }
            try WindowControlError.checkCancellation()
            return found != nil
        }
        return arrival == true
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
            return try await deliver(.place(preview.placement), target: .instance(id: instance), windows: [preview.window], preview: preview)
        }
    }

    private func proposal(_ placement: WindowCommand.Placement, for window: WindowSnapshot, on displayID: Display.ID) throws(WindowControlError) -> Preview? {
        let current = try WindowControlError.require(state.current(window), or: .windowNotFound)
        let isUnchanged = (current.frame, current.displayID, current.spaceID) == (window.frame, window.displayID, window.spaceID)
        let isPlaceable = isUnchanged && current.nativeMembershipConfirmed && state.isProjectedVisible(current) && !current.isFullscreen && !state.isSetAside(window.id)
        let source = state.display(id: window.displayID).flatMap { display in isPlaceable && isAttached(display) ? display : nil }
        let destination = state.display(id: displayID).flatMap { display in isAttached(display) ? display : nil }
        let origin = source.flatMap { display -> ZoneSurfaceKey? in
            let key = state.surfaceKey(for: display)
            return key.spaceID.rawValue != 0 && (current.isSticky || key.spaceID == current.spaceID) ? key : nil
        }
        let surface = destination.flatMap { display -> ZoneSurfaceKey? in
            let key = state.surfaceKey(for: display)
            return key.spaceID.rawValue != 0 && (state.managedSurfaces.isEmpty || state.managedSurfaces.contains(key)) ? key : nil
        }
        let solution = destination.flatMap { display in state.solution(for: placement, window: current, on: display) }
        switch (source, destination, origin, surface, solution) {
        case (let source?, let destination?, let origin?, let surface?, let solution?) where try isConfirmed(current, in: origin.spaceID):
            return Preview(
                display: destination, surface: surface, placement: placement, window: window, issuer: identity, source: source, sourceSurface: origin, padding: state.policy.padding,
                minimumSize: state.policy.minimumWindowSize, solution: solution)
        case (_, _, _, _, _): return nil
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

    @discardableResult public func execute(
        _ command: WindowCommand, on target: WindowTarget = .focused, modifiers: Set<Modifier> = [], hit: Result<Hit, WindowControlError>? = nil, waiting limit: Duration? = nil
    ) async throws(WindowControlError) -> CommandExecutionSummary {
        let scope = command.selecting(shiftHeld: modifiers.contains(.shift)).targeting
        let isAwaited = !target.is(\.underCursor) && (target.is(\.windows) || scope?.requiresWindow == true) && !resolves(target)
        let isReachable =
            switch limit {
            case let limit? where isAwaited: try await appears(target, within: limit)
            case .some, nil: true
            }
        try WindowControlError.require(isReachable, .windowNotFound)
        return try await withCommandTarget { () async throws(WindowControlError) in
            let (windows, application) = try await selection(for: target, scope: scope, hit: hit)
            return try await deliver(command, target: target, windows: windows, application: application, modifiers: modifiers)
        }
    }

    public func applyWorkspaceLayout(_ id: WorkspaceLayoutSnapshot.ID, onProgress: @Sendable (WorkspacePlacementProgress) -> Void = { _ in }) async throws(WindowControlError) {
        let updates = placements.stream()
        let started = try await execute(.workspace(.apply(id: id))).placement
        let revision = try WindowControlError.require(started, or: .layoutNotFound(id.rawValue.uuidString)).revision
        let settled = await updates.first { @Sendable placement in
            switch placement.revision {
            case revision:
                onProgress(placement)
                return placement.pending == 0
            default: return false
            }
        }
        try WindowControlError.checkCancellation()
        try WindowControlError.require(settled != nil, .windowServer(.notOpen))
    }

    private func deliver(
        _ command: WindowCommand, target: WindowTarget, windows: [WindowSnapshot], application: RunningApplication? = nil, modifiers: Set<Modifier> = [], preview: Preview? = nil
    ) async throws(WindowControlError) -> CommandExecutionSummary {
        try WindowControlError.checkCancellation()
        _ = try WindowControlError.catching { try application?.requireLive() }
        let shiftHeld = modifiers.contains(.shift)
        let selected = command.selecting(shiftHeld: shiftHeld).command
        let recipients: [WindowSnapshot?] = windows.isEmpty ? [nil] : windows
        let refusals = recipients.map { window in
            WindowControlError.failure { () throws(WindowControlError) in
                _ = try WindowControlError.catching { try window.flatMap { window in try session?.current(window) } }
                try refusal(of: selected, for: window)?.raise()
            }
        }
        let refused = WindowControlError(refusals)
        try WindowControlError.require(refusals.contains(nil), refused ?? .windowNotFound)
        let accepted = zip(recipients, refusals).compactMap { window, refusal in refusal == nil ? window : nil }
        let delivery = await Result { () async throws(WindowControlError) in try await apply(.execute(command: command, target: target, windows: accepted, shiftHeld: shiftHeld, preview: preview)) }
        let (result, _) = try WindowControlError.combine(delivery, refused.map(Result<Void, WindowControlError>.failure) ?? .success(()))
        return CommandExecutionSummary(
            command: command, target: target, modifiers: modifiers, windows: accepted, submitted: result.submitted, minimizationChanged: result.minimizationChanged, placement: result.placement,
            frames: result.frames, spaceSwitch: result.spaceSwitch, movedToSpace: result.movedToSpace, focusedWindowID: state.focusedWindowID)
    }

    private func refusal(of command: WindowCommand, for window: WindowSnapshot?) -> WindowControlError? {
        func destinationError(_ destination: WorkspaceTarget) -> WindowControlError? {
            switch state.workspaceKey(for: destination) {
            case let key? where state.accepts(key): nil
            case nil, .some: .windowServer(.absent)
            }
        }
        return switch command {
        case .space(let selector) where selector.nativeTarget(in: state) == nil: .windowServer(.absent)
        case .moveToSpace(let selector) where selector.nativeTarget(in: state, for: window) == nil: .windowServer(.absent)
        case .workspace(.setLayoutMode(let destination, _)): destinationError(destination)
        case .workspace(.moveWindow) where window.flatMap(state.workspaceMembershipSource(for:)) == nil: .windowNotFound
        case .workspace(.moveWindow(let destination)): destinationError(.logical(key: destination))
        case .workspace(.switchTo(let slot, let surface)):
            (surface ?? state.activeDisplay.map(state.surfaceKey(for:))).map { surface in destinationError(.logical(key: LogicalWorkspaceKey(surface: surface, slot: slot))) } ?? .windowServer(.absent)
        case .workspace(.applyNamed(let name)) where state.workspaceLayout(named: name) == nil: .layoutNotFound(name)
        case .workspace(.apply(let id)) where state.workspaceLayouts[id] == nil, .workspace(.delete(let id)) where state.workspaceLayouts[id] == nil: .layoutNotFound(id.rawValue.uuidString)
        case .focus, .place, .tile, .strip, .arrange, .switcher, .zones, .workspace, .display, .space, .moveToSpace, .system, .hideAtEdge, .restoreFromEdge, .cycle, .paired: nil
        }
    }
}

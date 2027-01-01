internal import Algorithms
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Desktop
internal import Encoding
internal import Imaging
internal import OrderedCollections
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct CapturePlan: Sendable {
    enum Content: Sendable {
        case backingStore(CGWindowID)
        case window(SCWindow, displays: [SCDisplay])
        case regions([(filter: SCContentFilter, frame: CGRect)])
    }

    static let imageContext = CaptureService.sharedQueue.success?.ciContext ?? CIContext(options: [.cacheIntermediates: false])

    let content: Content
    let frame: CGRect
    let windows: [CGWindowID]
    let connection: ServerConnection
    let application: RunningApplication
    let ownerPID: pid_t

    static func shareable(onScreenWindowsOnly: Bool = true) async throws(AutomationError) -> SCShareableContent {
        do throws(WindowServerError) { return try await CaptureTurns.shared.shareableContent(excludingDesktopWindows: true, onScreenWindowsOnly: onScreenWindowsOnly) } catch .foundation(let cause) {
            try await AutomationError.catching { try await CaptureTurns.shared.requireAccess() }
            try AutomationError.checkCancellation()
            throw .foundation(cause)
        } catch { throw AutomationError(error) }
    }

    @concurrent func capture(longestSide: PositiveInteger?) async throws(AutomationError) -> (image: CGImage, frame: CGRect, backingStore: Bool) {
        let options = CaptureOptions(longestSide: longestSide?.rawValue)
        func window(_ number: CGWindowID, through method: CaptureMethod) async throws(WindowServerError) -> (image: CGImage, frame: CGRect, backingStore: Bool) {
            let presence = try WindowServerError.catching(try application.process.presence(), as: WindowServerError.system)
            try WindowServerError.require(presence == .living, .noSuchProcess)
            let service = CaptureService(connection: connection, method: method, includesChildWindows: false)
            let captured = try await service.captureWindow(number, region: frame, options: options, ownerPID: ownerPID)
            return (captured.image, captured.bounds, method == .backingStore)
        }
        func screen(_ parts: [(filter: SCContentFilter, frame: CGRect)], displays: [SCDisplay] = []) async throws(WindowServerError) -> (image: CGImage, frame: CGRect, backingStore: Bool) {
            let service = CaptureService(connection: connection, method: .screenCaptureKit, includesChildWindows: false)
            return (try await service.capture(parts, in: frame, options: options, fallbackDisplays: displays).image, frame, false)
        }
        let captured = try await AutomationError.catching {
            switch content {
            case .backingStore(let number):
                try await CaptureService.first(try await window(number, through: .backingStore), or: try await window(number, through: .screenCaptureKit)) { error in error == .noBackingStore }
            case .window(let shown, let displays):
                try await CaptureService.first(
                    try await screen([(SCContentFilter(desktopIndependentWindow: shown), frame)], displays: displays), or: try await window(shown.windowID, through: .backingStore),
                    when: \.canRetryBackingStore)
            case .regions(let parts): try await screen(parts)
            }
        }
        try AutomationError.catching { try application.requireLive() }
        return captured
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Capture.Source {
    var windowOrder: (numbers: [CGWindowID], offsets: [Int])? {
        self.windows.map { requested in
            let unique = OrderedSet(requested)
            return (unique.elements, requested.compactMap(unique.firstIndex(of:)))
        }
    }
}

extension ApplicationSession {
    func capturePlan(_ source: Capture.Source, showing menus: Bool, content cached: CaptureService.Screen? = nil) async -> [Result<CapturePlan, AutomationError>] {
        let pid = instance.process.pid
        let listing = Result { () throws(AutomationError) in
            try requireOpen()
            return try InstanceState.Window.listed(in: connection, of: pid, reading: [])
        }
        let rows = listing.success?.keyed(by: \.number) ?? [:]
        let requested = source.windows ?? []
        let ancestry = requested.isEmpty ? [] : rows.values.compactMap { row in row.parent.map { ($0, row.number) } }
        let presentedMenus =
            menus && !requested.isEmpty
            ? open.values.filter { $0.kind == .menu && !$0.closed }.flatMap { menu -> [(CGWindowID, CGWindowID)] in
                let lineage = Swift.sequence(first: menu) { current in (current.parent ?? self.openedBy[current.ref]?.container).flatMap { self.open[$0] ?? self.bars[$0] } }.dropFirst().prefix(
                    open.count + bars.count)
                return menu.window.map { number in lineage.compactMap(\.window).filter { $0 != number }.map { ($0, number) } } ?? []
            } : []
        let children = Dictionary(grouping: ancestry + presentedMenus, by: \.0).mapValues { $0.map(\.1) }
        func target(_ number: CGWindowID, crop: CGRect? = nil) -> Result<(row: InstanceState.Window?, crop: CGRect?), AutomationError> {
            rows[number].map { .success(($0, crop)) } ?? .failure(.absent)
        }
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?), AutomationError>] =
            switch (listing.failure, source) {
            case (let failure?, _): Array(repeating: .failure(failure), count: source.windows?.count ?? 1)
            case (nil, .windows): requested.map { target($0) }
            case (nil, .element(.control(let ref))) where ref < 0: [.failure(stale(ref))]
            case (nil, .element(let ref)):
                [
                    await Result { () async throws(AutomationError) in
                        let placed = try await frame(of: ref)
                        let row: InstanceState.Window? = try placed.window.flatMap { number throws(AutomationError) in
                            switch rows[number] {
                            case let owned?: owned
                            case nil:
                                try InstanceState.Window.described(number, in: connection).flatMap { found throws(AutomationError) in
                                    try InstanceState.Window.servers(among: [found], for: pid).contains(found.owner) ? found : nil
                                }
                            }
                        }
                        try AutomationError.require(placed.window == nil || row != nil, .absent)
                        return (row: row, crop: placed.frame)
                    }
                ]
            case (nil, .region(let frame, _)) where !frame.isFiniteNonEmpty: [.failure(AutomationError(CGError.illegalArgument))]
            case (nil, .region(let frame, nil)): [.success((row: nil, crop: frame))]
            case (nil, .region(let frame, let number?)): [target(number, crop: frame)]
            }
        let visibleTarget = targets.first { entry in entry.success.map { target in target.row?.onScreen != false } == true }
        let content: Result<CaptureService.Screen, AutomationError>? =
            switch (visibleTarget, cached) {
            case (nil, _): nil
            case (.some, let cached?): .success(cached)
            case (.some, nil): await Result { () async throws(AutomationError) in try await CaptureService.Screen(CapturePlan.shareable()) }
            }
        let discovered: [SCWindow] = content?.success?.windows ?? []
        let positions: [CGWindowID: Int] =
            requested.contains { children[$0] != nil }
            ? Dictionary(
                discovered.enumerated().lazy.compactMap { index, window in window.isOnScreen && window.owningApplication != nil ? (window.windowID, index) : nil },
                uniquingKeysWith: { first, _ in first }) : [:]
        return targets.map { entry in
            Result { () throws(AutomationError) -> CapturePlan in
                let target = try entry.get()
                let shareable = try target.row?.onScreen == false ? nil : content?.get()
                let owner = target.row?.owner ?? pid
                func visible(_ number: CGWindowID) throws(AutomationError) -> SCWindow? {
                    let matched = try AutomationError.catching { try shareable?.window(number, ownedBy: owner) }
                    return matched?.isOnScreen == true ? matched : nil
                }
                let named = try target.row.flatMap { row throws(AutomationError) in try visible(row.number) }
                let bounds = (named?.frame ?? target.row?.frame ?? .infinite).intersection(target.crop ?? .infinite)
                try AutomationError.require(bounds.isFiniteNonEmpty, .absent)
                let joined: [SCWindow] =
                    try (target.crop == nil && !positions.isEmpty ? named : nil).map { window throws(AutomationError) in
                        let order = CaptureService.Catalog.descendants(of: window.windowID, in: children).compactMap { positions[$0] }.sorted()
                        return try order.map { index throws(AutomationError) in try visible(discovered[index].windowID) }.compactMap(\.self)
                    } ?? []
                let area = joined.reduce(bounds) { joint, next in joint.union(next.frame) }
                let displays = shareable?.displays.filter { $0.frame.intersection(area).isFiniteNonEmpty } ?? []
                func regions(_ windows: [SCWindow]) throws(AutomationError) -> (CapturePlan.Content, CGRect, [CGWindowID]) {
                    try AutomationError.require(!windows.isEmpty, .absent)
                    let parts = displays.map { display in (filter: SCContentFilter(display: display, including: windows), frame: area.intersection(display.frame)) }
                    return (.regions(parts), area, windows.map(\.windowID))
                }
                let (chosen, frame, shown): (CapturePlan.Content, CGRect, [CGWindowID]) =
                    switch (target.row, named, displays.first) {
                    case (let row?, nil, _), (let row?, _, nil): (.backingStore(row.number), bounds, [row.number])
                    case (_, _, nil): throw .absent
                    case (_, let window?, .some) where joined.isEmpty: (.window(window, displays: displays), area, [window.windowID])
                    case (_, let window?, .some): try regions([window] + joined)
                    case (nil, nil, .some):
                        try regions(
                            discovered.filter { $0.isOnScreen && $0.owningApplication?.processID == owner && $0.frame.intersection(area).isFiniteNonEmpty }.uniqued(on: \.windowID).map {
                                window throws(AutomationError) in try AutomationError.require(visible(window.windowID), or: .absent)
                            })
                    }
                return CapturePlan(content: chosen, frame: frame, windows: shown, connection: connection, application: instance, ownerPID: owner)
            }
        }
    }
}

internal import Algorithms
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Desktop
internal import Encoding
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import Processes
internal import Rendering
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

struct CapturePlan: Sendable {
    enum Content: Sendable {
        case backingStore(CGWindowID)
        case regions([(filter: SCContentFilter, frame: CGRect)], fallbackDisplays: [SCDisplay] = [])
    }

    static let imagingQueue: ImagingQueue? = MTLCreateSystemDefaultDevice().flatMap { device in
        Result { () throws(RenderingError) in try ImagingQueue(device: device, pressurePolicy: .automatic) }[case: \.success]
    }
    static let imageContext = imagingQueue?.ciContext ?? CIContext(options: [.cacheIntermediates: false])

    let content: Content
    let frame: CGRect
    let windows: [CGWindowID]
    let connection: ServerConnection
    let application: RunningApplication
    let ownerPID: pid_t

    static func shareable(onScreenWindowsOnly: Bool = true) async throws(AutomationError) -> SCShareableContent {
        do throws(WindowServerError) { return try await CaptureTurns.shared.shareableContent(excludingDesktopWindows: true, onScreenWindowsOnly: onScreenWindowsOnly) } catch {
            switch error {
            case .foundation: try await AutomationError.catching { try await CaptureTurns.shared.requireAccess() }
            default: ()
            }
            throw AutomationError(error)
        }
    }

    func capture(longestSide: Capture.LongestSide?) async throws(AutomationError) -> (image: CGImage, frame: CGRect, backingStore: Bool) {
        let options = CaptureOptions(longestSide: longestSide?.rawValue)
        let native = CaptureService(connection: connection, imagingQueue: Self.imagingQueue, method: .screenCaptureKit, includesChildWindows: false)
        func stored(_ number: CGWindowID) async throws(WindowServerError) -> (image: CGImage, frame: CGRect, backingStore: Bool) {
            let service = CaptureService(connection: connection, imagingQueue: Self.imagingQueue, method: .backingStore, includesChildWindows: false)
            let captured = try await service.captureWindow(number, region: frame, options: options, ownerPID: ownerPID)
            return (captured.image, captured.bounds, true)
        }
        let captured = try await AutomationError.catching { () async throws(any Error) -> (image: CGImage, frame: CGRect, backingStore: Bool) in
            switch content {
            case .backingStore(let number):
                do throws(WindowServerError) { return try await stored(number) } catch where error == .noBackingStore && !Task.isCancelled {
                    do throws(WindowServerError) {
                        let captured = try await native.captureWindow(number, region: frame, options: options, ownerPID: ownerPID)
                        return (captured.image, captured.bounds, false)
                    } catch let fallback { throw error.adding([fallback]) }
                }
            case .regions(let parts, let displays):
                do throws(WindowServerError) { return (try await native.capture(parts, in: frame, options: options, fallbackDisplays: displays).image, frame, false) } catch {
                    switch (parts.first?.filter.style, windows.first) {
                    case (.window?, let number?) where error.canRetryBackingStore && !Task.isCancelled:
                        do throws(WindowServerError) { return try await stored(number) } catch let fallback { throw error.adding([fallback]) }
                    default: throw error
                    }
                }
            }
        }
        try AutomationError.catching { try application.requireLive() }
        return captured
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func capturePlan(_ source: Capture.Source, showing menus: Bool, content cached: SCShareableContent? = nil) async -> [Result<CapturePlan, AutomationError>] {
        let pid = instance.process.pid
        let rows: [CGWindowID: InstanceState.Window]
        switch Result(catching: { () throws(AutomationError) in
            try requireOpen()
            return try InstanceState.Window.listed(in: connection, of: pid)
        }) {
        case .success(let listed): rows = listed.keyed(by: \.number)
        case .failure(let unread): return Array(repeating: .failure(unread), count: source.windows?.count ?? 1)
        }
        let parents = rows.compactMapValues(\.parent)
        let presentedMenus: [CGWindowID: Set<CGWindowID>] =
            switch menus {
            case false: [:]
            case true:
                Dictionary(
                    grouping: open.values.filter { $0.kind == .menu && !$0.closed }.flatMap { menu -> [(host: CGWindowID, menu: CGWindowID)] in
                        let lineage = Swift.sequence(first: menu) { current in (current.parent ?? self.openedBy[current.ref]?.container).flatMap { self.open[$0] ?? self.bars[$0] } }.dropFirst()
                            .prefix(open.count + bars.count)
                        return menu.window.map { number in lineage.compactMap(\.window).filter { $0 != number }.map { ($0, number) } } ?? []
                    }, by: \.host
                ).mapValues { Set($0.map(\.menu)) }
            }
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?), AutomationError>] =
            switch source {
            case .windows(let numbers): numbers.map { number in rows[number].map { row in .success((row: row, crop: nil)) } ?? .failure(AutomationError.absent) }
            case .element(.control(let ref)) where ref < 0: [.failure(stale(ref))]
            case .element(let ref):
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
                        return switch (placed.window, row) {
                        case (.some, nil): throw .absent
                        default: (row: row, crop: placed.frame)
                        }
                    }
                ]
            case .region(let frame, _) where !frame.isFiniteNonEmpty: [.failure(AutomationError(CGError.illegalArgument))]
            case .region(let frame, nil): [.success((row: nil, crop: frame))]
            case .region(let frame, let number?): [rows[number].map { row in .success((row: row, crop: frame)) } ?? .failure(AutomationError.absent)]
            }
        let content: Result<SCShareableContent?, AutomationError> =
            switch (targets.first(where: { target in target.map { resolved in resolved.row?.onScreen != false } == .success(true) }), cached) {
            case (nil, _): .success(nil)
            case (.some, let cached?): .success(cached)
            case (.some, nil): await Result { () async throws(AutomationError) in try await CapturePlan.shareable() }
            }
        return targets.map { entry in
            entry.flatMap { target in
                Result { () throws(AutomationError) -> CapturePlan in
                    let shareable: SCShareableContent? = try (target.row?.onScreen == false ? .success(nil) : content).get()
                    let owner = target.row?.owner ?? pid
                    let listed = shareable?.windows.filter { window in window.isOnScreen && window.owningApplication?.processID == owner } ?? []
                    let named = target.row.flatMap { row in listed.first { window in window.windowID == row.number } }
                    let bounds = (named?.frame ?? target.row?.frame ?? .infinite).intersection(target.crop ?? .infinite)
                    let joined: [SCWindow] =
                        (target.crop == nil ? named : nil).map { window in
                            let menuWindows = presentedMenus[window.windowID] ?? []
                            return listed.filter { other in
                                other.windowID != window.windowID
                                    && (Swift.sequence(first: other.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains(window.windowID)
                                        || menuWindows.contains(other.windowID))
                            }
                        } ?? []
                    let area = target.crop == nil ? joined.map(\.frame).reduce(bounds) { joint, next in joint.union(next) } : bounds
                    let windows = named.map { window in [window] + joined } ?? (target.row == nil ? listed.filter { window in window.frame.intersects(area) } : [])
                    let displays: [SCDisplay] = (shareable?.displays ?? []).filter { display in display.frame.intersects(area) }
                    let (chosen, frame, shown): (CapturePlan.Content, CGRect, [CGWindowID]) =
                        switch (bounds.isFiniteNonEmpty ? bounds : nil, target.row, named, joined.first, displays.first) {
                        case (nil, _, _, _, _), (.some, nil, _, _, nil): throw .absent
                        case (.some, .some, let window?, nil, .some): (.regions([(SCContentFilter(desktopIndependentWindow: window), area)], fallbackDisplays: displays), area, [window.windowID])
                        case (.some, nil, _, _, .some) where windows.isEmpty: throw .absent
                        case (.some, nil, _, _, .some), (.some, .some, .some, .some, .some):
                            (
                                .regions(displays.map { display in (filter: SCContentFilter(display: display, including: windows), frame: area.intersection(display.frame)) }), area,
                                windows.map(\.windowID)
                            )
                        case (let bounds?, let row?, nil, _, _), (let bounds?, let row?, .some, _, nil): (.backingStore(row.number), bounds, [row.number])
                        }
                    return CapturePlan(content: chosen, frame: frame, windows: shown, connection: connection, application: instance, ownerPID: owner)
                }
            }
        }
    }
}

internal import Algorithms
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
@unsafe @preconcurrency internal import CoreImage
internal import Desktop
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Privacy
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
    let ownerPID: pid_t
    let backingStoreWindow: CGWindowID?

    static func shareable(onScreenWindowsOnly: Bool = true) async throws(AutomationError) -> SCShareableContent {
        try AutomationError.checkCancellation()
        let content = await Result { () async throws(AutomationError) in
            try await AutomationError.catching(
                as: { (error: any Error) in Permission.screenCapture.missing.map(AutomationError.Reason.init) ?? .foundation(error as NSError) },
                { try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenWindowsOnly) })
        }
        try AutomationError.checkCancellation()
        return try content.get()
    }

    func capture(longestSide: Capture.LongestSide?) async throws(AutomationError) -> (image: CGImage, frame: CGRect, backingStore: Bool) {
        let side = longestSide?.rawValue
        let backingStore = CaptureService(connection: connection, imagingQueue: Self.imagingQueue, method: .backingStore, includesChildWindows: false)
        let native = CaptureService(connection: connection, imagingQueue: Self.imagingQueue, method: .screenCaptureKit, includesChildWindows: false)
        return try await AutomationError.catching(as: AutomationError.Reason.init) { () async throws(WindowServerError) -> (image: CGImage, frame: CGRect, backingStore: Bool) in
            switch content {
            case .backingStore(let number):
                do throws(WindowServerError) {
                    let captured = try await backingStore.captureWindow(number, region: frame, options: CaptureOptions(longestSide: side), ownerPID: ownerPID)
                    return (captured.image, captured.bounds, true)
                } catch where error.reason == .noBackingStore && !Task.isCancelled {
                    let captured = try await WindowServerError.catching(
                        as: { fallback in .attempts([error, fallback]) },
                        { () async throws(WindowServerError) in try await native.captureWindow(number, region: frame, options: CaptureOptions(longestSide: side), ownerPID: ownerPID) })
                    return (captured.image, captured.bounds, false)
                }
            case .regions(let parts, let displays):
                do throws(WindowServerError) { return (try await native.capture(parts, in: frame, options: CaptureOptions(longestSide: side), fallbackDisplays: displays), frame, false) } catch
                    where error.reason.canRetryBackingStore && backingStoreWindow != nil && !Task.isCancelled
                {
                    let captured = try await WindowServerError.catching(
                        as: { fallback in .attempts([error, fallback]) },
                        { () async throws(WindowServerError) in
                            switch backingStoreWindow {
                            case let number?: try await backingStore.captureWindow(number, region: frame, options: CaptureOptions(longestSide: side), ownerPID: ownerPID)
                            case nil: throw error
                            }
                        })
                    return (captured.image, captured.bounds, true)
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func capturePlan(_ source: Capture.Source, showing menus: Bool, content cached: SCShareableContent? = nil) async -> [Result<CapturePlan, AutomationError>] {
        let pid = instance.process.pid
        let rows = InstanceState.Window.listed(in: connection, of: pid).keyed(by: \.number)
        let parents = rows.compactMapValues(\.parent)
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?), AutomationError>] =
            switch source {
            case .windows(let numbers): numbers.map { number in rows[number].map { row in .success((row: row, crop: nil)) } ?? .failure(AutomationError(.absent)) }
            case .element(let ref) where ref < 0: [.failure(stale(ref))]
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
                        case (.some, nil): throw .init(.absent)
                        default: (row: row, crop: placed.frame)
                        }
                    }
                ]
            case .region(let frame, nil): [.success((row: nil, crop: frame))]
            case .region(let frame, let number?): [rows[number].map { row in .success((row: row, crop: frame)) } ?? .failure(AutomationError(.absent))]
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
                    let listed: [SCWindow] = shareable?.windows ?? []
                    let named: SCWindow? = target.row.flatMap { row in listed.first { window in window.windowID == row.number && window.owningApplication?.processID == owner } }
                    let bounds = (named?.frame ?? target.row?.frame ?? .infinite).intersection(target.crop ?? .infinite)
                    let joined: [SCWindow] =
                        (target.crop == nil ? named : nil).map { window in
                            listed.filter { other in
                                other.windowID != window.windowID && other.owningApplication?.processID == owner
                                    && (Swift.sequence(first: other.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains(window.windowID)
                                        || menus && other.windowLayer >= max(window.windowLayer, menuLevel))
                            }
                        } ?? []
                    let area = target.crop == nil ? joined.map(\.frame).reduce(bounds) { joint, next in joint.union(next) } : bounds
                    let windows: [SCWindow] =
                        named.map { window in [window] + joined }
                        ?? (target.row == nil ? listed.filter { window in window.owningApplication?.processID == owner && window.frame.intersects(area) } : [])
                    let displays: [SCDisplay] = (shareable?.displays ?? []).filter { display in display.frame.intersects(area) }
                    let (chosen, frame, shown, retry): (CapturePlan.Content, CGRect, [CGWindowID], CGWindowID?) =
                        switch (bounds.isFiniteNonEmpty ? bounds : nil, target.row, named, joined.first, displays.first) {
                        case (nil, _, _, _, _), (.some, nil, _, _, nil): throw .init(.absent)
                        case (.some, .some, let window?, nil, .some):
                            (.regions([(SCContentFilter(desktopIndependentWindow: window), area)], fallbackDisplays: displays), area, [window.windowID], window.windowID)
                        case (.some, nil, _, _, .some) where windows.isEmpty: throw .init(.absent)
                        case (.some, nil, _, _, .some), (.some, .some, .some, .some, .some):
                            (
                                .regions(displays.map { display in (filter: SCContentFilter(display: display, including: windows), frame: area.intersection(display.frame)) }), area,
                                windows.map(\.windowID), nil
                            )
                        case (let bounds?, let row?, nil, _, _), (let bounds?, let row?, .some, _, nil): (.backingStore(row.number), bounds, [row.number], row.number)
                        }
                    return CapturePlan(content: chosen, frame: frame, windows: shown, connection: connection, ownerPID: owner, backingStoreWindow: retry)
                }
            }
        }
    }
}

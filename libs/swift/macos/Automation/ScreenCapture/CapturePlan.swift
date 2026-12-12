internal import Algorithms
internal import Applications
internal import CasePaths
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Privacy
internal import Processes
@unsafe @preconcurrency internal import ScreenCaptureKit
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

struct CapturePlan: Sendable {
    // --- [TYPES]

    @CasePathable enum Content: Sendable {
        case backingStore(CGWindowID)
        case filter(SCContentFilter, displays: [SCDisplay], density: Float)
        case regions([(filter: SCContentFilter, frame: CGRect)])
    }

    // --- [PROPERTIES]

    static let imagingQueue: ImagingQueue? = MTLCreateSystemDefaultDevice().flatMap { device in try? ImagingQueue(device: device, pressurePolicy: .automatic) }

    let content: Content
    let frame: CGRect
    let windows: [CGWindowID]
    let subject: String
    let connection: ServerConnection

    // --- [OPERATIONS]

    static func shareable() async throws(DomainError<AutomationReason>) -> SCShareableContent {
        try await DomainError<AutomationReason>.catching(
            subject: "ScreenCaptureKit",
            as: { (error: any Error) in (error is CancellationError ? nil : Permission.screenCapture.missing.map(AutomationReason.privacy)) ?? AutomationReason(classifying: error) }
        ) { try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }
    }

    static func displays(connection: ServerConnection) async throws(DomainError<AutomationReason>) -> [Self] {
        let content = try await shareable()
        return content.displays.map { display in
            let filter = SCContentFilter(display: display, excludingWindows: [])
            return Self(
                content: .filter(filter, displays: [display], density: filter.pointPixelScale), frame: display.frame,
                windows: content.windows.filter { window in window.frame.intersects(display.frame) }.map(\.windowID), subject: "display \(display.displayID)", connection: connection)
        }
    }

    func capture(longestSide: Capture.LongestSide?) async throws(DomainError<AutomationReason>) -> CGImage {
        let service = CaptureService(
            connection: connection, catalog: WindowCatalog(connection: connection), imagingQueue: Self.imagingQueue, policy: CapturePolicy(source: .backingStore, includeChildSheets: false))
        let side = longestSide?.rawValue
        return try await DomainError<AutomationReason>.catching {
            switch content {
            case .backingStore(let number): try await service.captureWindow(number, options: CaptureRequestOptions(sourceRect: frame, longestSide: side)).image
            case .filter(let filter, let displays, let density):
                try await service.captureFilter(
                    filter, frame: frame, scale: Double(density), options: CaptureRequestOptions(longestSide: side, fallbackDisplays: displays), subject: "capture \(subject)")
            case .regions(let parts): try await service.captureRegions(parts, in: frame, options: CaptureRequestOptions(longestSide: side), subject: "capture \(subject)")
            }
        }
    }
}

extension CapturePlan {
    fileprivate init(
        _ target: (row: InstanceState.Window?, crop: CGRect?, subject: String), content: Result<SCShareableContent?, DomainError<AutomationReason>>, parents: [CGWindowID: CGWindowID], pid: pid_t,
        menus: Bool, connection: ServerConnection
    ) throws(DomainError<AutomationReason>) {
        let bounds = [target.row?.frame, target.crop].compactMap(\.self).reduce(CGRect.infinite) { area, bound in area.intersection(bound) }
        let valid: CGRect? = bounds.isFiniteNonEmpty ? bounds : nil
        let shareable: SCShareableContent? = try (target.row?.onScreen == false ? .success(nil) : content).get()
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let shown: Self? = valid.flatMap { bounds in
            shareable.flatMap { (shareable: SCShareableContent) -> Self? in
                let named: SCWindow? = target.row.flatMap { row in shareable.windows.first { window in window.windowID == row.number } }
                let joined: [SCWindow] =
                    named.map { window in
                        shareable.windows.filter { other in
                            other.windowID != window.windowID
                                && (Swift.sequence(first: other.windowID) { number in parents[number] }.dropFirst().prefix(parents.count).contains(window.windowID)
                                    || menus && other.owningApplication?.processID == pid && other.windowLayer >= max(window.windowLayer, menuLevel))
                        }
                    } ?? []
                let area = target.crop == nil ? joined.map(\.frame).reduce(bounds) { joint, next in joint.union(next) } : bounds
                let windows: [SCWindow] =
                    named.map { window in [window] + joined } ?? shareable.windows.filter { window in window.owningApplication?.processID == pid && window.frame.intersects(area) }
                let displays = shareable.displays.filter { display in display.frame.intersects(area) }
                let parts = displays.map { display in (filter: SCContentFilter(display: display, including: windows), frame: area.intersection(display.frame)) }
                let chosen: Content? =
                    switch (target.row, named, joined.isEmpty ? named : nil, displays.first) {
                    case (_, _, _, nil), (.some, nil, _, _): nil
                    case (_, _, let window?, .some): .filter(SCContentFilter(desktopIndependentWindow: window), displays: displays, density: parts.map(\.filter.pointPixelScale).max() ?? 1)
                    case (_, _, nil, .some): .regions(parts)
                    }
                return chosen.map { chosen in Self(content: chosen, frame: area, windows: windows.map(\.windowID), subject: target.subject, connection: connection) }
            }
        }
        self =
            switch (valid, shown, target.row) {
            case (_, let shown?, _): shown
            case (let bounds?, nil, let row?): Self(content: .backingStore(row.number), frame: bounds, windows: [row.number], subject: target.subject, connection: connection)
            case (nil, nil, _), (.some, nil, nil): throw .init(subject: target.subject, reason: .absent)
            }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    func capturePlan(
        _ source: Capture.Source, showing menus: Bool, content cached: SCShareableContent? = nil
    ) async throws(DomainError<AutomationReason>) -> [Result<CapturePlan, DomainError<AutomationReason>>] {
        let rows = InstanceState.Window.listed(in: WindowCatalog(connection: connection), of: instance.process.pid).keyed(by: \.number)
        let targets: [Result<(row: InstanceState.Window?, crop: CGRect?, subject: String), DomainError<AutomationReason>>] =
            switch source {
            case .windows(let numbers):
                numbers.map { number in
                    rows[number].map { row in .success((row: row, crop: nil, subject: "\(row)")) } ?? .failure(DomainError<AutomationReason>(subject: "window \(number)", reason: .absent))
                }
            case .element(let ref):
                [
                    await Result { () async throws(DomainError<AutomationReason>) -> (row: InstanceState.Window?, crop: CGRect?, subject: String) in
                        let (window, crop) = try await frame(of: ref)
                        return (row: window.flatMap { number in rows[number] }, crop: crop, subject: "element ref \(ref)")
                    }
                ]
            case .region(let frame): [.success((row: nil, crop: frame, subject: "\(AttributeValue.Scalar.rect(frame))"))]
            }
        let content: Result<SCShareableContent?, DomainError<AutomationReason>> =
            switch (targets.first(where: { target in target.map { resolved in resolved.row?.onScreen != false } == .success(true) }), cached) {
            case (nil, _): .success(nil)
            case (.some, let cached?): .success(cached)
            case (.some, nil): await Result { () async throws(DomainError<AutomationReason>) in try await CapturePlan.shareable() }
            }
        let parents = rows.compactMapValues(\.parent)
        return targets.map { target in
            target.flatMap { resolved in
                Result { () throws(DomainError<AutomationReason>) in try CapturePlan(resolved, content: content, parents: parents, pid: instance.process.pid, menus: menus, connection: connection) }
            }
        }
    }
}

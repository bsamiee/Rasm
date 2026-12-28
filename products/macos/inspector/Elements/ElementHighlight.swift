internal import AccessibilityControl
internal import AppKit
internal import Applications
internal import CoreGraphics
internal import Desktop
internal import Foundation
internal import Interface
internal import Observation
internal import Processes
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum WindowOwner: Equatable, Sendable {
    case independent
    case unresolved
    case failed(AccessibilityError)
    case window(Element)

    var element: Element? {
        switch self {
        case .window(let element): element
        default: nil
        }
    }

    var issue: String? {
        switch self {
        case .failed(let error): "Unable to resolve containing window · \(error.cause)"
        default: nil
        }
    }

    @concurrent static func read(for element: Element, timeout: Duration) async -> Self {
        do throws(AccessibilityError) {
            let (role, window) = try await element.observations(\.role, \.window, timeout: timeout)
            switch (role, window) {
            case (.success(.window), _): return .window(element)
            case (_, .success(let owner)): return .window(owner)
            case (.success(.application), _), (.success(.menuBar), _): return .independent
            case (.success(let role), .failure(let error)) where error.isAbsent && [.menu, .menuItem, .menuBarItem].contains(role): return .independent
            case (_, .failure(let error)) where error.isAbsent: return .unresolved
            case (_, .failure(let error)): return .failed(error)
            }
        } catch { return .failed(error) }
    }
}

@MainActor @Observable final class ElementHighlight {
    private struct Outline: View {
        let bounds: CGRect

        var body: some View {
            RoundedRectangle(cornerRadius: 3, style: .circular).fill(Color.accentColor.opacity(0.08)).strokeBorder(Color.accentColor, lineWidth: min(2, bounds.width / 2, bounds.height / 2)).frame(
                width: bounds.width, height: bounds.height
            ).position(x: bounds.midX, y: bounds.midY).layoutDirectionBehavior(.fixed).accessibilityHidden(true)
        }
    }

    private(set) var id: UUID?
    @ObservationIgnored private var pending = false
    @ObservationIgnored private var panels: [NSScreen: SurfacePanel<Outline>] = [:]

    func refresh() {
        switch id {
        case nil: id = UUID()
        case .some: pending = true
        }
    }

    func finish(_ token: UUID) {
        switch (id, pending) {
        case (token?, true): id = UUID()
        case (token?, false): id = nil
        default: break
        }
    }

    func draw(_ token: UUID, for element: Element, owner knownOwner: WindowOwner?, host: ProcessInstance?, applications: [RunningApplication], timeout: Duration) async -> ElementSnapshot<Element>? {
        func requireCurrent() throws(CancellationError) {
            switch id {
            case token? where !Task.isCancelled: ()
            default: throw CancellationError()
            }
        }
        do {
            try await Task.sleep(for: .milliseconds(90))
            try requireCurrent()
            pending = false
            let deadline = ContinuousClock.now + timeout
            let owner =
                switch knownOwner {
                case let current?: current
                case nil: await WindowOwner.read(for: element, timeout: timeout)
                }
            try requireCurrent()
            let processes = Set([host, element.process, owner.element?.process].compactMap(\.self))
            let hidden = processes.contains { process in (applications.first { $0.process == process } ?? (try? RunningApplication(process)))?.isHidden == true }
            let request = ElementSnapshotRequest(attributes: [.position, .size], details: .window, excludingProtectedContent: true)
            let snapshot: ElementSnapshot<Element>? =
                switch hidden {
                case true: nil
                case false: try? await element.snapshot(request, priority: .high, timeout: HierarchyCapture.remaining(until: deadline))
                }
            try requireCurrent()
            switch snapshot {
            case let sample? where sample.canDisclose:
                let window: CGWindowID? =
                    switch (sample.window, owner.element) {
                    case (nil, let window?) where window != element:
                        try? await window.snapshot(.init(attributes: [], details: .window, excludingProtectedContent: true), priority: .high, timeout: HierarchyCapture.remaining(until: deadline))
                            .window
                    default: sample.window
                    }
                try requireCurrent()
                show(sample.frame, window: window, outsideWindow: owner == .independent)
            case nil: show(nil)
            default: break
            }
            return snapshot
        } catch { return nil }
    }

    private func show(_ quartzBounds: CGRect?, window: CGWindowID? = nil, outsideWindow: Bool = false) {
        let frame = quartzBounds.map { $0.applying(.quartzToAppKit) }
        let onScreen = window.map { id in NSWindow.windowNumbers(options: .allApplications)?.contains(NSNumber(value: id)) == true } ?? outsideWindow
        let placements: [(NSScreen, CGRect, CGRect)] =
            switch frame {
            case let frame? where onScreen && quartzBounds?.size.isPositiveFinite == true && frame.isFiniteNonEmpty:
                NSScreen.screens.filter { frame.intersects($0.frame) }.compactMap { screen in
                    let aligned = screen.backingAlignedRect(frame, options: .alignAllEdgesOutward)
                    let clip = aligned.intersection(screen.frame)
                    return switch clip {
                    case let rect where aligned.isFiniteNonEmpty && rect.isFiniteNonEmpty: (screen, aligned, rect)
                    default: nil
                    }
                }
            default: []
            }
        let visible = Dictionary(
            uniqueKeysWithValues: placements.map { screen, aligned, clip in
                let panel = panels[screen] ?? SurfacePanel(profile: .hudOverlay(), transitionConfiguration: .instant)
                panel.show(at: .frame(clip), referenceScreen: screen) { Outline(bounds: aligned.flippedTopLeft(in: clip)) }
                panel.panelWindow?.setAccessibilityElement(false)
                return (screen, panel)
            })
        panels.filter { visible[$0.key] == nil }.values.forEach { $0.dismiss(reason: .closed, animated: false) }
        panels = visible
    }

    func hide() {
        id = nil
        show(nil)
    }
}

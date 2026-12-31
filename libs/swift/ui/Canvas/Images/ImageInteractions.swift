internal import AppKit
public import CoreGraphics
internal import Desktop
internal import Foundation
internal import MemberwiseInit
internal import Rendering
public import SwiftUI
public import VisionKit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageInteractions: Equatable, ~Sendable {
    @Init(label: "_") public var types: ImageAnalysisOverlayView.InteractionTypes = .automatic
    public var locales: [String] = []
    public var showsControls: Bool = true
    public var controlInsets: EdgeInsets = .init()
}

extension ImageInteractions {
    fileprivate var analysisTypes: ImageAnalyzer.AnalysisTypes {
        let found: [(ImageAnalysisOverlayView.InteractionTypes, ImageAnalyzer.AnalysisTypes)] = [
            (.automatic, [.text, .machineReadableCode, .visualLookUp]), (.automaticTextOnly, [.text, .machineReadableCode]), (.textSelection, .text), (.dataDetectors, [.text, .machineReadableCode]),
            (.imageSubject, .visualLookUp), (.visualLookUp, .visualLookUp)
        ]
        return ImageAnalyzer.AnalysisTypes(found.lazy.filter { types.isSuperset(of: $0.0) }.map(\.1))
    }
}

private struct ImageAnalysisKey: Equatable, Sendable {
    private static let analyzer = ImageAnalyzer()

    let request: ThumbnailRequest
    let types: UInt
    let locales: [String]

    @concurrent func analysis() async throws(any Error) -> sending ImageAnalysis {
        var configuration = ImageAnalyzer.Configuration(ImageAnalyzer.AnalysisTypes(rawValue: types))
        configuration.locales = locales
        return try await Self.analyzer.analyze(request.picture().pixels, orientation: .up, configuration: configuration)
    }
}

final class ImageInteractionView: NSView, ImageAnalysisOverlayViewDelegate {
    private static let navigation: Set<NSEvent.EventType> = [.scrollWheel, .magnify, .smartMagnify, .rotate, .swipe]

    let overlay = ImageAnalysisOverlayView(frame: .zero)
    var placement: CGRect? { didSet { needsLayout = needsLayout || placement != oldValue } }
    private var subjects: Set<ImageAnalysisOverlayView.Subject> = []
    private var search: Task<Void, any Error>?

    init() {
        super.init(frame: .zero)
        overlay.autoresizingMask = [.width, .height]
        overlay.delegate = self
        addSubview(overlay)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { search?.cancel() }

    override var isFlipped: Bool { true }

    // --- [HOSTING]

    override func layout() {
        super.layout()
        overlay.setContentsRectNeedsUpdate()
        search?.cancel()
        subjects = []
        search = overlay.preferredInteractionTypes.isDisjoint(with: [.automatic, .imageSubject]) ? nil : findingSubjects()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let navigates = NSApp.currentEvent.map { event in event.window === (unsafe window) && Self.navigation.contains(event.type) } ?? false
        let place = unsafe overlay.convert(point, from: superview)
        return !navigates && (overlay.hasInteractiveItem(at: place) || overlay.hasActiveTextSelection || holdsSubject(at: place)) ? super.hitTest(point) : nil
    }

    func show(_ analysis: ImageAnalysis, for wanted: ImageInteractions, in direction: LayoutDirection) {
        let insets = wanted.controlInsets
        let (left, right) = direction == .leftToRight ? (insets.leading, insets.trailing) : (insets.trailing, insets.leading)
        overlay.supplementaryInterfaceContentInsets = NSEdgeInsets(top: insets.top, left: left, bottom: insets.bottom, right: right)
        overlay.isSupplementaryInterfaceHidden = !wanted.showsControls
        switch (overlay.analysis, overlay.preferredInteractionTypes) {
        case (let shown?, wanted.types) where shown === analysis: ()
        case (_, _):
            overlay.preferredInteractionTypes = wanted.types
            overlay.analysis = analysis
            needsLayout = true
        }
    }

    func retire() {
        search?.cancel()
        overlay.delegate = nil
        overlay.resetSelection()
        overlay.selectableItemsHighlighted = false
        overlay.analysis = nil
    }

    private func holdsSubject(at point: CGPoint) -> Bool { subjects.contains { subject in subject.bounds.contains(point) } }

    private func findingSubjects() -> Task<Void, any Error> {
        overlay.beginSubjectAnalysisIfNecessary()
        return Task { [weak self, overlay] in
            let found = await overlay.subjects
            try Task.checkCancellation()
            self?.subjects = found
        }
    }

    // --- [DELEGATE]

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        let bounds = overlayView.bounds
        let parts = CGAffineTransform(scaleX: 1 / bounds.width, y: 1 / bounds.height).translatedBy(x: -bounds.minX, y: -bounds.minY)
        let placed = bounds.size.isPositiveFinite ? placement : nil
        return placed.map { overlayView.convert($0, from: self).applying(parts) } ?? CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldBeginAt point: CGPoint, forAnalysisType type: ImageAnalysisOverlayView.InteractionTypes) -> Bool {
        let hasText = overlayView.hasText(at: point) || overlayView.hasActiveTextSelection
        let selects = hasText && !type.isDisjoint(with: [.automatic, .automaticTextOnly, .textSelection])
        let detects = overlayView.hasDataDetector(at: point) && !type.isDisjoint(with: [.automatic, .automaticTextOnly, .dataDetectors])
        let lifts = holdsSubject(at: point) && !type.isDisjoint(with: [.automatic, .imageSubject])
        return selects || detects || lifts || overlayView.hasSupplementaryInterface(at: point)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool { overlayView.hasActiveTextSelection && event.modifierFlags.contains(.command) }
}

private struct ImageInteractionOverlay: NSViewRepresentable {
    let analysis: ImageAnalysis
    let interactions: ImageInteractions
    let placement: CGRect?

    func makeNSView(context _: Context) -> ImageInteractionView { ImageInteractionView() }

    func updateNSView(_ view: ImageInteractionView, context: Context) {
        view.placement = placement
        view.show(analysis, for: interactions, in: context.environment.layoutDirection)
    }

    static func dismantleNSView(_ view: ImageInteractionView, coordinator _: Void) { view.retire() }
}

private struct ImageInteractionModifier: ViewModifier {
    @Environment(\.canvasRotation) private var rotation
    @Environment(\.isEnabled) private var isEnabled

    @State private var analyzed: (key: ImageAnalysisKey, analysis: ImageAnalysis)?

    let interactions: ImageInteractions?
    let request: ThumbnailRequest?
    let placement: CGRect?
    let onAnalysis: (Result<ImageAnalysis, any Error>) -> Void

    private var key: ImageAnalysisKey? {
        let wanted = interactions.flatMap { $0.types.isEmpty ? nil : $0 }
        return wanted.flatMap { wanted in request.map { ImageAnalysisKey(request: $0, types: wanted.analysisTypes.rawValue, locales: wanted.locales) } }
    }

    func body(content: Content) -> some View {
        let wanted = key
        content.overlay {
            let shown = analyzed.flatMap { held in held.key == wanted && isEnabled && rotation == .zero ? held.analysis : nil }
            shown.flatMap { analysis in interactions.map { ImageInteractionOverlay(analysis: analysis, interactions: $0, placement: placement) } }
        }.task(id: wanted) { await analyze(wanted) }
    }

    private func analyze(_ key: ImageAnalysisKey?) async {
        analyzed = analyzed.flatMap { held in held.key == key ? held : nil }
        switch key {
        case let key? where analyzed == nil && !Task.isCancelled:
            let outcome = await ImageAnalyzer.isSupported ? Result { () async throws(any Error) in try await key.analysis() } : .failure(CocoaError(.featureUnsupported))
            switch outcome {
            case _ where Task.isCancelled: ()
            case .success(let analysis):
                analyzed = (key, analysis)
                onAnalysis(outcome)
            case .failure: onAnalysis(outcome)
            }
        case .some, nil: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func imageInteractions(
        _ interactions: ImageInteractions?, in request: ThumbnailRequest?, placement: CGRect? = nil, onAnalysis: @escaping (Result<ImageAnalysis, any Error>) -> Void = { _ in }
    ) -> some View { modifier(ImageInteractionModifier(interactions: interactions, request: request, placement: placement, onAnalysis: onAnalysis)) }
}

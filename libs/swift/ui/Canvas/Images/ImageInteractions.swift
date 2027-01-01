public import AppKit
internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import Interface
internal import MemberwiseInit
internal import Rendering
public import SwiftUI
public import VisionKit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ImageInteractions: Equatable, ~Sendable {
    @Init(label: "_") public var types: ImageAnalysisOverlayView.InteractionTypes = .automatic
    public var locales: [String] = []
    public var maximumPixelDimension: Int? = nil
    public var showsControls: Bool = true
    public var controlInsets: EdgeInsets = .init()
    public var controlFont: NSFont? = nil

    fileprivate func analysisKey(for request: ThumbnailRequest) -> ImageAnalysisKey? {
        let codes = !types.isDisjoint(with: [.automatic, .automaticTextOnly, .dataDetectors])
        let subjects = !types.isDisjoint(with: [.automatic, .imageSubject, .visualLookUp])
        let analysis: ImageAnalyzer.AnalysisTypes = [codes || types.contains(.textSelection) ? .text : [], codes ? .machineReadableCode : [], subjects ? .visualLookUp : []]
        let source = maximumPixelDimension.map { ThumbnailRequest(sourceFamily: request.sourceFamily, maximumPixelDimension: $0, allowsEmbedded: request.allowsEmbedded) } ?? request
        return analysis.isEmpty ? nil : ImageAnalysisKey(request: source, types: analysis.rawValue, locales: locales)
    }
}

struct ImageAnalysisKey: Equatable, Sendable {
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
    private struct SubjectLayout: Equatable {
        let analysis: ObjectIdentifier
        let bounds: CGRect
        let contents: CGRect
    }

    private static let navigation: Set<NSEvent.EventType> = [.scrollWheel, .magnify, .smartMagnify, .rotate, .swipe]

    let overlay = ImageAnalysisOverlayView(frame: .zero)
    var placement: CGRect? {
        didSet {
            switch placement {
            case oldValue: ()
            default:
                findSubjects(in: nil)
                needsLayout = true
            }
        }
    }
    private var subjects: Set<ImageAnalysisOverlayView.Subject> = []
    private var search: (layout: SubjectLayout, task: Task<Void, any Error>)?
    private weak var activeMenu: NSMenu?

    init() {
        super.init(frame: .zero)
        overlay.autoresizingMask = [.width, .height]
        overlay.delegate = self
        addSubview(overlay)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { search?.task.cancel() }

    override var isFlipped: Bool { true }

    // --- [HOSTING]

    override func layout() {
        super.layout()
        overlay.setContentsRectNeedsUpdate()
        let eligible = overlay.bounds.isFiniteNonEmpty && !overlay.preferredInteractionTypes.isDisjoint(with: [.automatic, .imageSubject])
        findSubjects(in: eligible ? overlay.analysis.map { SubjectLayout(analysis: ObjectIdentifier($0), bounds: overlay.bounds, contents: contentsRect(for: overlay)) } : nil)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let navigates = NSApp.currentEvent.map { event in event.window === (unsafe window) && Self.navigation.contains(event.type) } ?? false
        let place = unsafe overlay.convert(point, from: superview)
        return !navigates && (overlay.hasInteractiveItem(at: place) || overlay.hasActiveTextSelection || activeMenu != nil || holdsSubject(at: place)) ? super.hitTest(point) : nil
    }

    func show(_ analysis: ImageAnalysis, for wanted: ImageInteractions, in direction: LayoutDirection) {
        let insets = wanted.controlInsets
        let (left, right) = direction == .leftToRight ? (insets.leading, insets.trailing) : (insets.trailing, insets.leading)
        overlay.supplementaryInterfaceContentInsets = NSEdgeInsets(top: insets.top, left: left, bottom: insets.bottom, right: right)
        overlay.assign(!wanted.showsControls, to: \.isSupplementaryInterfaceHidden)
        overlay.assign(.some(wanted.controlFont), to: \.supplementaryInterfaceFont)
        let changesTypes = overlay.preferredInteractionTypes != wanted.types
        overlay.assign(wanted.types, to: \.preferredInteractionTypes)
        switch overlay.analysis {
        case let shown? where shown === analysis:
            findSubjects(in: wanted.types.isDisjoint(with: [.automatic, .imageSubject]) ? nil : search?.layout)
            needsLayout = needsLayout || changesTypes
        case .some, nil:
            clearSelection()
            overlay.analysis = analysis
            needsLayout = true
        }
    }

    func retire() {
        overlay.delegate = nil
        clearSelection()
        overlay.analysis = nil
    }

    private func clearSelection() {
        findSubjects(in: nil)
        activeMenu?.cancelTracking()
        activeMenu = nil
        overlay.resetSelection()
        overlay.selectableItemsHighlighted = false
    }

    private func holdsSubject(at point: CGPoint) -> Bool { subjects.contains { subject in subject.bounds.contains(point) } }

    private func findSubjects(in layout: SubjectLayout?) {
        switch layout {
        case search?.layout: ()
        default:
            search?.task.cancel()
            subjects = []
            search = layout.map { layout in
                overlay.beginSubjectAnalysisIfNecessary()
                let task = Task { [weak self, overlay] in
                    let found = await overlay.subjects
                    try Task.checkCancellation()
                    self?.subjects = found
                }
                return (layout, task)
            }
        }
    }

    // --- [DELEGATE]

    func overlayView(_: ImageAnalysisOverlayView, willOpen menu: NSMenu) { activeMenu = menu }

    func overlayView(_: ImageAnalysisOverlayView, didClose menu: NSMenu) { activeMenu = activeMenu === menu ? nil : activeMenu }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        let bounds = overlayView.bounds
        let placed = bounds.size.isPositiveFinite ? placement : nil
        return placed.map { frame in
            let parts = CGAffineTransform(scaleX: 1 / bounds.width, y: 1 / bounds.height).translatedBy(x: -bounds.minX, y: -bounds.minY)
            return overlayView.convert(frame, from: self).applying(parts)
        } ?? CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldBeginAt point: CGPoint, forAnalysisType type: ImageAnalysisOverlayView.InteractionTypes) -> Bool {
        let hasText = overlayView.hasText(at: point) || overlayView.hasActiveTextSelection
        let selects = hasText && !type.isDisjoint(with: [.automatic, .automaticTextOnly, .textSelection])
        let detects = overlayView.hasDataDetector(at: point) && !type.isDisjoint(with: [.automatic, .automaticTextOnly, .dataDetectors])
        let lifts = holdsSubject(at: point) && !type.isDisjoint(with: [.automatic, .imageSubject])
        return selects || detects || lifts || overlayView.hasSupplementaryInterface(at: point)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers.flatMap { !NSTextInputContext.isComposing && $0.count == 1 ? $0.lowercased().first : nil }
        return key.map { character in
            switch KeyEquivalent(character) {
            case .upArrow, .downArrow, .leftArrow, .rightArrow: overlayView.hasActiveTextSelection
            case .escape: held.isEmpty && (overlayView.hasActiveTextSelection || overlayView.selectableItemsHighlighted)
            case "a", "c": held == .command && overlayView.hasActiveTextSelection
            default: false
            }
        } ?? false
    }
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

    @State private var analyzed = ImageLoad<ImageAnalysisKey, ImageAnalysis, any Error>.idle

    let interactions: ImageInteractions?
    let request: ThumbnailRequest?
    let placement: CGRect?
    let onAnalysis: (Result<ImageAnalysis, any Error>) -> Void

    func body(content: Content) -> some View {
        let wanted = request.flatMap { interactions?.analysisKey(for: $0) }
        content.overlay {
            let shown = isEnabled && rotation == .zero ? wanted.flatMap { analyzed.result(for: $0)?.success } : nil
            shown.flatMap { analysis in interactions.map { ImageInteractionOverlay(analysis: analysis, interactions: $0, placement: placement) } }
        }.task(id: wanted) { await analyze(wanted) }.onDisappear { analyzed = .idle }
    }

    private func analyze(_ key: ImageAnalysisKey?) async {
        switch key {
        case _ where Task.isCancelled: ()
        case let key? where analyzed.result(for: key) == nil:
            let invocation = analyzed.begin(key)
            let outcome = await ImageAnalyzer.isSupported ? Result { () async throws(any Error) in try await key.analysis() } : .failure(CocoaError(.featureUnsupported))
            analyzed.finish(outcome, for: invocation).map(onAnalysis)
        case .some: ()
        case nil: analyzed = .idle
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func imageInteractions(
        _ interactions: ImageInteractions?, in request: ThumbnailRequest?, placement: CGRect? = nil, onAnalysis: @escaping (Result<ImageAnalysis, any Error>) -> Void = { _ in }
    ) -> some View { modifier(ImageInteractionModifier(interactions: interactions, request: request, placement: placement, onAnalysis: onAnalysis)) }
}

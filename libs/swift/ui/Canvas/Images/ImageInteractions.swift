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
        return analysis.isEmpty ? nil : ImageAnalysisKey(request: maximumPixelDimension.map(request.resized) ?? request, types: analysis.rawValue, locales: locales)
    }
}

struct ImageAnalysisKey: Equatable, Sendable {
    private static let analyzer = ImageAnalyzer()

    let request: ThumbnailRequest
    let types: UInt
    let locales: [String]

    @concurrent func analysis(showing preview: DecodedPicture?) async throws(any Error) -> sending ImageAnalysis {
        let picture =
            switch preview {
            case let preview? where preview.request == request: preview
            case .some, nil: try await request.picture()
            }
        try Task.checkCancellation()
        var configuration = ImageAnalyzer.Configuration(ImageAnalyzer.AnalysisTypes(rawValue: types))
        configuration.locales = locales
        return try await Self.analyzer.analyze(picture.pixels, orientation: .up, configuration: configuration)
    }
}

final class ImageInteractionView: NSView, ImageAnalysisOverlayViewDelegate {
    private static let navigation: Set<NSEvent.EventType> = [.scrollWheel, .magnify, .smartMagnify, .rotate, .swipe]

    private(set) lazy var overlay = ImageAnalysisOverlayView(self)
    var placement: CGRect? { didSet { overlay.setContentsRectNeedsUpdate() } }
    private var subjects: Set<ImageAnalysisOverlayView.Subject> = []
    private var search: Task<Void, Never>?
    private weak var activeMenu: NSMenu?

    init() {
        super.init(frame: .zero)
        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { search?.cancel() }

    override var isFlipped: Bool { true }
    private var liftsSubjects: Bool { !overlay.preferredInteractionTypes.isDisjoint(with: [.automatic, .imageSubject]) }

    // --- [HOSTING]

    override func layout() {
        super.layout()
        switch overlay.analysis {
        case let analysis? where liftsSubjects && search == nil && overlay.bounds.isFiniteNonEmpty:
            overlay.beginSubjectAnalysisIfNecessary()
            search = Task.immediate { [weak self, overlay] in
                let found = await overlay.subjects
                switch overlay.analysis {
                case let current? where current === analysis && !Task.isCancelled: self?.subjects = found
                case .some, nil: ()
                }
            }
        case .some, nil: ()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let navigates = NSApp.currentEvent.map { event in event.window === (unsafe window) && Self.navigation.contains(event.type) } ?? false
        let place = unsafe overlay.convert(point, from: superview)
        return !navigates && (activeMenu != nil || handles(place, for: .automatic)) ? super.hitTest(point) : nil
    }

    func show(_ analysis: ImageAnalysis, for wanted: ImageInteractions, in direction: LayoutDirection) {
        let insets = wanted.controlInsets
        let (left, right) = direction == .leftToRight ? (insets.leading, insets.trailing) : (insets.trailing, insets.leading)
        overlay.supplementaryInterfaceContentInsets = NSEdgeInsets(top: insets.top, left: left, bottom: insets.bottom, right: right)
        overlay.assign(!wanted.showsControls, to: \.isSupplementaryInterfaceHidden)
        overlay.assign(.some(wanted.controlFont), to: \.supplementaryInterfaceFont)
        overlay.assign(wanted.types, to: \.preferredInteractionTypes)
        switch overlay.analysis {
        case let shown? where shown === analysis && !liftsSubjects && search != nil: clearSubjects()
        case let shown? where shown === analysis: needsLayout = needsLayout || liftsSubjects && search == nil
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
        clearSubjects()
        activeMenu?.cancelTracking()
        activeMenu = nil
        overlay.resetSelection()
        overlay.selectableItemsHighlighted = false
    }

    private func handles(_ point: CGPoint, for type: ImageAnalysisOverlayView.InteractionTypes) -> Bool {
        overlay.hasInteractiveItem(at: point) || overlay.hasActiveTextSelection
            || !type.isDisjoint(with: [.automatic, .imageSubject]) && !needsLayout && overlay.bounds.contains(point) && subjects.contains { $0.bounds.contains(point) }
    }

    private func clearSubjects() {
        search.take()?.cancel()
        subjects = []
        overlay.assign([], to: \.highlightedSubjects)
    }

    // --- [DELEGATE]

    func overlayView(_: ImageAnalysisOverlayView, willOpen menu: NSMenu) { activeMenu = menu }

    func overlayView(_: ImageAnalysisOverlayView, didClose menu: NSMenu) { activeMenu = activeMenu === menu ? nil : activeMenu }

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        let bounds = overlayView.bounds
        let placed = bounds.size.isPositiveFinite ? placement : nil
        return placed.map { overlayView.convert($0, from: self).normalized(in: bounds) } ?? CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldBeginAt point: CGPoint, forAnalysisType type: ImageAnalysisOverlayView.InteractionTypes) -> Bool {
        overlayView === overlay && overlayView.analysis != nil && handles(point, for: type)
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldHandleKeyDownEvent event: NSEvent) -> Bool {
        let held = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers.flatMap { !NSTextInputContext.isComposing && $0.count == 1 ? $0.first : nil }
        switch key.map({ KeyEquivalent($0) }) {
        case .escape?: return held.isEmpty && (overlayView.hasActiveTextSelection || overlayView.selectableItemsHighlighted)
        case let key? where overlayView.hasActiveTextSelection:
            return KeyEquivalent.arrows.contains(key)
                || NSApp.mainMenu?.items.lazy.compactMap(\.submenu).flatMap(\.items).contains { item in
                    (item.action == #selector(NSText.copy(_:)) || item.action == #selector(NSText.selectAll(_:))) && item.keyEquivalentModifierMask == held
                        && item.keyEquivalent == String(key.character)
                } == true
        case .some, nil: return false
        }
    }
}

private struct ImageInteractionOverlay: NSViewRepresentable {
    let analysis: ImageAnalysis
    let interactions: ImageInteractions
    let placement: CGRect?

    func makeNSView(context _: Context) -> ImageInteractionView { ImageInteractionView() }

    func updateNSView(_ view: ImageInteractionView, context: Context) {
        view.assign(.some(placement), to: \.placement)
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
    let preview: DecodedPicture?
    let placement: CGRect?
    let onAnalysis: ((Result<ImageAnalysis, any Error>) -> Void)?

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
            let outcome = await ImageAnalyzer.isSupported ? Result { () async throws(any Error) in try await key.analysis(showing: preview) } : .failure(CocoaError(.featureUnsupported))
            switch analyzed.finish(outcome, for: invocation) {
            case .failure(is CancellationError)?, nil: ()
            case .failure(let failure as RenderingError)? where failure == .cancelled: ()
            case let current?: onAnalysis?(current)
            }
        case .some: ()
        case nil: analyzed = .idle
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func imageInteractions(
        _ interactions: ImageInteractions?, in request: ThumbnailRequest?, placement: CGRect? = nil, onAnalysis: @escaping (Result<ImageAnalysis, any Error>) -> Void = { _ in }
    ) -> some View { modifier(ImageInteractionModifier(interactions: interactions, request: request, preview: nil, placement: placement, onAnalysis: onAnalysis)) }

    func imageInteractions(_ interactions: ImageInteractions?, showing preview: DecodedPicture?) -> some View {
        modifier(ImageInteractionModifier(interactions: interactions, request: preview?.request, preview: preview, placement: nil, onAnalysis: nil))
    }
}

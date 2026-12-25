internal import AppKit
public import CoreGraphics
internal import Desktop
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
    fileprivate var liftsSubjects: Bool { !types.isDisjoint(with: [.automatic, .imageSubject]) }

    fileprivate var analysisTypes: ImageAnalyzer.AnalysisTypes {
        let found: [(ImageAnalysisOverlayView.InteractionTypes, ImageAnalyzer.AnalysisTypes)] = [
            (.automatic, [.text, .machineReadableCode, .visualLookUp]), (.automaticTextOnly, [.text, .machineReadableCode]), (.textSelection, .text), (.dataDetectors, [.text, .machineReadableCode]),
            (.imageSubject, .visualLookUp), (.visualLookUp, .visualLookUp)
        ]
        return found.reduce(into: []) { analyzed, entry in analyzed.formUnion(types.isSuperset(of: entry.0) ? entry.1 : []) }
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
    var placement: CGRect? { didSet { overlay.setContentsRectNeedsUpdate() } }
    private var interactions: ImageInteractions?
    private var subjects: Set<ImageAnalysisOverlayView.Subject> = []
    private var search: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        overlay.autoresizingMask = [.width, .height]
        overlay.delegate = self
        addSubview(overlay)
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { search?.cancel() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        overlay.setContentsRectNeedsUpdate()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let navigates = NSApp.currentEvent.map { event in Self.navigation.contains(event.type) } ?? false
        return !navigates && begins(at: unsafe overlay.convert(point, from: superview)) ? super.hitTest(point) : nil
    }

    private func begins(at point: CGPoint) -> Bool { overlay.hasInteractiveItem(at: point) || overlay.hasActiveTextSelection || subjects.contains { subject in subject.bounds.contains(point) } }

    func show(_ analysis: ImageAnalysis, for wanted: ImageInteractions, in direction: LayoutDirection) {
        let insets = wanted.controlInsets
        let (left, right) = direction == .leftToRight ? (insets.leading, insets.trailing) : (insets.trailing, insets.leading)
        overlay.supplementaryInterfaceContentInsets = NSEdgeInsets(top: insets.top, left: left, bottom: insets.bottom, right: right)
        switch (overlay.analysis === analysis, interactions == wanted) {
        case (true, true): ()
        case (false, _), (_, false):
            interactions = wanted
            overlay.preferredInteractionTypes = wanted.types
            overlay.isSupplementaryInterfaceHidden = !wanted.showsControls
            overlay.analysis = analysis
            search?.cancel()
            subjects = []
            search = wanted.liftsSubjects ? findingSubjects() : nil
        }
    }

    private func findingSubjects() -> Task<Void, Never> {
        Task { [weak self, overlay] in
            let found = await overlay.subjects
            switch Task.isCancelled {
            case true: ()
            case false: self?.subjects = found
            }
        }
    }

    // --- [DELEGATE]

    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        let size = overlayView.bounds.size
        return switch placement {
        case let placement? where size.isPositiveFinite: overlayView.convert(placement, from: self).applying(CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height))
        case .some, nil: CGRect(x: 0, y: 0, width: 1, height: 1)
        }
    }

    func overlayView(_: ImageAnalysisOverlayView, shouldBeginAt point: CGPoint, forAnalysisType _: ImageAnalysisOverlayView.InteractionTypes) -> Bool { begins(at: point) }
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
}

private struct ImageInteractionModifier: ViewModifier {
    @State private var analyzed: (key: ImageAnalysisKey, analysis: ImageAnalysis)?
    let interactions: ImageInteractions?
    let request: ThumbnailRequest?
    let placement: CGRect?
    let onAnalysis: (Result<ImageAnalysis, any Error>) -> Void

    init(interactions: ImageInteractions?, request: ThumbnailRequest?, placement: CGRect?, onAnalysis: @escaping (Result<ImageAnalysis, any Error>) -> Void) {
        self.interactions = interactions
        self.request = request
        self.placement = placement
        self.onAnalysis = onAnalysis
    }

    private var key: ImageAnalysisKey? {
        switch (interactions, request) {
        case (let interactions?, let request?) where !interactions.types.isEmpty: ImageAnalysisKey(request: request, types: interactions.analysisTypes.rawValue, locales: interactions.locales)
        default: nil
        }
    }

    func body(content: Content) -> some View {
        let wanted = key
        content.overlay {
            switch (interactions, analyzed) {
            case (let interactions?, let shown?) where shown.key == wanted: ImageInteractionOverlay(analysis: shown.analysis, interactions: interactions, placement: placement)
            default: EmptyView()
            }
        }.task(id: wanted) { await analyze(wanted) }
    }

    private func analyze(_ key: ImageAnalysisKey?) async {
        switch key {
        case _ where Task.isCancelled: ()
        case nil: analyzed = nil
        case let key? where ImageAnalyzer.isSupported && analyzed?.key != key:
            let outcome = await Result { () async throws(any Error) in try await key.analysis() }
            switch outcome {
            case _ where Task.isCancelled: ()
            case .success(let analysis):
                analyzed = (key, analysis)
                onAnalysis(outcome)
            case .failure: onAnalysis(outcome)
            }
        case .some: ()
        }
    }
}

extension View {
    public func imageInteractions(
        _ interactions: ImageInteractions?, in request: ThumbnailRequest?, placement: CGRect? = nil, onAnalysis: @escaping (Result<ImageAnalysis, any Error>) -> Void = { _ in }
    ) -> some View { modifier(ImageInteractionModifier(interactions: interactions, request: request, placement: placement, onAnalysis: onAnalysis)) }
}

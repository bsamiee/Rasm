internal import AVFoundation
internal import AppKit
internal import CoreGraphics
internal import Foundation
public import Imaging
internal import Interaction
internal import Pointer
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

private struct ImageZoomGeometry: Equatable {
    // --- [CONFIGURATION]

    static let zoomToggleThreshold: CGFloat = 1.05
    private static let minimumInvertibleMagnitude = (1 / CGFloat.greatestFiniteMagnitude).nextUp
    private static let extents = minimumInvertibleMagnitude...(CGFloat.greatestFiniteMagnitude / 2)
    private let aspectRatio: CGFloat
    private let scales: ClosedRange<CGFloat>

    init?(aspectRatio: CGFloat, scales: ClosedRange<CGFloat>) {
        let minimum = max(Self.minimumInvertibleMagnitude, scales.lowerBound)
        guard aspectRatio.isFinite, aspectRatio >= Self.minimumInvertibleMagnitude,
            scales.lowerBound > 0, scales.upperBound.isFinite, scales.upperBound >= minimum
        else { return nil }
        self.aspectRatio = aspectRatio
        self.scales = minimum...scales.upperBound
    }

    // --- [VIEWPORT]

    struct Layout {
        let fit: CGSize
        let scales: ClosedRange<CGFloat>

        func clamp(_ scale: CGFloat) -> CGFloat {
            min(scales.upperBound, max(scales.lowerBound, scale.isNaN ? 1 : scale))
        }
    }

    func layout(in viewport: CGSize) -> Layout? {
        guard Self.supports(viewport) else { return nil }
        let fit = AVMakeRect(
            aspectRatio: CGSize(width: aspectRatio, height: 1),
            insideRect: CGRect(origin: .zero, size: viewport),
        ).size
        guard Self.supports(fit) else { return nil }
        let smallest = Self.extents.lowerBound
        let largest = Self.extents.upperBound
        let lower = max(scales.lowerBound, max(viewport.width, viewport.height) / largest, smallest / min(fit.width, fit.height))
        let upper = min(scales.upperBound, min(viewport.width, viewport.height) / smallest, largest / max(fit.width, fit.height))
        func represents(_ scale: CGFloat) -> Bool {
            Self.supports(CGSize(width: fit.width * scale, height: fit.height * scale))
                && Self.supports(CGSize(width: viewport.width / scale, height: viewport.height / scale))
        }
        let minimum = represents(lower) ? lower : lower.nextUp
        let maximum = represents(upper) ? upper : upper.nextDown
        guard minimum <= maximum, represents(minimum), represents(maximum) else { return nil }
        return Layout(fit: fit, scales: minimum...maximum)
    }

    private static func supports(_ size: CGSize) -> Bool {
        extents.contains(size.width) && extents.contains(size.height)
    }
}

public struct ThumbnailRequest: Equatable, Sendable {
    public let thumbnail: ImageThumbnail
    public let maximumPixelDimension: Int

    public init(thumbnail: ImageThumbnail, maximumPixelDimension: Int) {
        self.thumbnail = thumbnail
        self.maximumPixelDimension = maximumPixelDimension
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.maximumPixelDimension == rhs.maximumPixelDimension && thumbnailsEqual(lhs.thumbnail, rhs.thumbnail)
    }

    private static func thumbnailsEqual(_ lhs: ImageThumbnail, _ rhs: ImageThumbnail) -> Bool {
        switch (lhs, rhs) {
            case (.file(let lhsURL), .file(let rhsURL)): lhsURL == rhsURL
            case (.data(let lhsData), .data(let rhsData)): lhsData == rhsData
            case (.file, .data), (.data, .file): false
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FetchedImage<Request: Equatable & Sendable, Content: View>: View {
    @State private var response: (request: Request, phase: AsyncImagePhase)?
    private let request: Request?
    private let retainsPreviousImage: Bool
    private let fetch: @Sendable (Request) async throws -> Image
    private let content: (AsyncImagePhase) -> Content

    public init(
        request: Request?,
        retainsPreviousImage: Bool = false,
        fetch: @escaping @Sendable (Request) async throws -> Image,
        @ViewBuilder content: @escaping (AsyncImagePhase) -> Content,
    ) {
        self.request = request
        self.retainsPreviousImage = retainsPreviousImage
        self.fetch = fetch
        self.content = content
    }

    public var body: some View {
        content(phase)
            .task(id: request) {
                guard !Task.isCancelled else { return }
                guard let request else {
                    response = nil
                    return
                }
                if let response, response.request == request, response.phase.image != nil { return }
                let outcome: AsyncImagePhase
                do {
                    outcome = .success(try await fetch(request))
                } catch {
                    outcome = .failure(error)
                }
                guard !Task.isCancelled else { return }
                response = (request, outcome)
            }
    }

    private var phase: AsyncImagePhase {
        guard let request, let response else { return .empty }
        if response.request == request { return response.phase }
        if retainsPreviousImage, let image = response.phase.image { return .success(image) }
        return .empty
    }
}

extension FetchedImage where Request == ThumbnailRequest {
    public init(
        thumbnail: ImageThumbnail,
        maximumPixelDimension: Int,
        retainsPreviousImage: Bool = false,
        @ViewBuilder content: @escaping (AsyncImagePhase) -> Content,
    ) {
        let request = ThumbnailRequest(thumbnail: thumbnail, maximumPixelDimension: maximumPixelDimension)
        self.init(
            request: request,
            retainsPreviousImage: retainsPreviousImage,
            fetch: { req in
                let cgImage = try await req.thumbnail.decode(maximumPixelDimension: req.maximumPixelDimension)
                return Image(decorative: cgImage, scale: 1)
            },
            content: content,
        )
    }
}

public struct ZoomableImage: View {
    private enum ImageZoomCommandID: Hashable, Sendable {
        case zoomIn
        case zoomOut
        case zoomToFit
    }

    @Environment(\.isEnabled) private var isEnabled
    @State private var host = ImageZoomHost()
    @Binding private var scale: CGFloat
    private let image: Image
    private let geometry: ImageZoomGeometry

    public init?(
        _ image: Image,
        aspectRatio: CGFloat,
        scale: Binding<CGFloat>,
        scaleRange: ClosedRange<CGFloat> = 0.5...5,
    ) {
        guard let geometry = ImageZoomGeometry(aspectRatio: aspectRatio, scales: scaleRange) else { return nil }
        self.image = image
        _scale = scale
        self.geometry = geometry
    }

    public var body: some View {
        let isZoomedIn = scale > ImageZoomGeometry.zoomToggleThreshold
        ImageZoom(image: image, geometry: geometry, scale: $scale, host: host)
            .focusable(isEnabled)
            .cursorStyle(isZoomedIn ? .zoomOut : .zoomIn)
            .onTapGesture(count: 2) {
                guard isEnabled else { return }
                host.view?.toggleZoom()
            }
            .windowCommandDispatch(commandInventory)
            .onKeyPress(keys: ["+", "=", "-", "0"]) { event in
                guard isEnabled, event.modifiers.isSubset(of: .shift) else { return .ignored }
                return switch event.key {
                    case "-": host.view?.step(.decrement) == true ? .handled : .ignored
                    case "0": host.view?.resetZoom() == true ? .handled : .ignored
                    default: host.view?.step(.increment) == true ? .handled : .ignored
                }
            }
    }

    private var commandInventory: CommandInventory<ImageZoomCommandID> {
        CommandInventory([
            Command(
                id: .zoomIn,
                title: String(localized: .zoomIn),
                shortcut: KeyboardShortcut("=", modifiers: .command),
                isEnabled: isEnabled,
            ) {
                _ = host.view?.step(.increment)
            },
            Command(
                id: .zoomOut,
                title: String(localized: .zoomOut),
                shortcut: KeyboardShortcut("-", modifiers: .command),
                isEnabled: isEnabled,
            ) {
                _ = host.view?.step(.decrement)
            },
            Command(
                id: .zoomToFit,
                title: String(localized: .zoomToFit),
                shortcut: KeyboardShortcut("0", modifiers: .command),
                isEnabled: isEnabled,
            ) {
                _ = host.view?.resetZoom()
            },
        ])
    }
}

@MainActor
private final class ImageZoomHost {
    weak var view: ImageZoomScrollView?
}

private struct ImageZoom: NSViewRepresentable {
    // --- [CONFIGURATION]

    let image: Image
    let geometry: ImageZoomGeometry
    @Binding var scale: CGFloat
    let host: ImageZoomHost

    // --- [HOSTING]

    func makeNSView(context: Context) -> ImageZoomScrollView {
        let view = ImageZoomScrollView(source: self, environment: context.environment)
        host.view = view
        return view
    }

    func updateNSView(_ view: ImageZoomScrollView, context: Context) {
        view.update(source: self, environment: context.environment)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: ImageZoomScrollView, context _: Context) -> CGSize? {
        let size = proposal.replacingUnspecifiedDimensions()
        return size.width.isFinite && size.height.isFinite && size.width >= 0 && size.height >= 0 ? size : nil
    }
}

private final class ImageZoomScrollView: NSScrollView {
    // --- [HOSTING]

    private struct Document: View {
        let source: ImageZoom
        let isEnabled: Bool
        var magnification: CGFloat = 1

        var body: some View {
            source.image.resizable()
                .accessibilityValue(Text(Double(magnification), format: .percent))
                .accessibilityAdjustableAction { direction in
                    _ = source.host.view?.step(direction)
                }
                .disabled(!isEnabled)
        }
    }

    private let imageView: NSHostingView<Document>

    init(source: ImageZoom, environment: EnvironmentValues) {
        imageView = NSHostingView(rootView: Document(source: source, isEnabled: environment.isEnabled))
        super.init(frame: .zero)
        imageView.isHidden = true
        contentView = ImageZoomClipView()
        automaticallyAdjustsContentInsets = false
        drawsBackground = false
        hasHorizontalScroller = true
        hasVerticalScroller = true
        usesPredominantAxisScrolling = false
        imageView.sizingOptions = []
        documentView = imageView
        allowsMagnification = false
        observations = [
            NotificationCenter.default.addObserver(of: self, for: .willStartLiveMagnify) { [weak self] _ in self?.beginMagnifying() },
            NotificationCenter.default.addObserver(of: self, for: .didEndLiveMagnify) { [weak self] _ in self?.endMagnifying() },
        ]
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    func update(source: ImageZoom, environment: EnvironmentValues) {
        let previous = imageView.rootView.source
        if case .active(_, _, let scale) = liveMagnification,
            !environment.isEnabled || !sameRequest(source.scale, scale) || source.geometry != previous.geometry || source.image != previous.image
        {
            liveMagnification = .interrupted
        }
        imageView.rootView = Document(source: source, isEnabled: environment.isEnabled, magnification: magnification)
        if case .active = liveMagnification { return }
        refit(around: imagePoint(at: clipCenter))
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        if imageView.rootView.magnification != magnification { imageView.rootView.magnification = magnification }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, liveMagnification != nil {
            liveMagnification = nil
            applyScale()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    // --- [MAGNIFICATION]

    private enum LiveMagnification {
        case active(point: UnitPoint, location: CGPoint, scale: CGFloat)
        case interrupted
    }

    private var liveMagnification: LiveMagnification?
    private var observations: [NotificationCenter.ObservationToken] = []
    private var normalizationPending = false

    func step(_ direction: AccessibilityAdjustmentDirection) -> Bool {
        guard allowsMagnification, let layout else { return false }
        let factor: CGFloat
        switch direction {
            case .increment: factor = 1.25
            case .decrement: factor = 0.8
            @unknown default: return false
        }
        let source = imageView.rootView.source
        let target = layout.clamp(layout.clamp(source.scale) * factor)
        if target != source.scale { source.scale = target }
        return true
    }

    func toggleZoom() {
        guard allowsMagnification, let layout else { return }
        let source = imageView.rootView.source
        let target = source.scale > ImageZoomGeometry.zoomToggleThreshold ? layout.clamp(1) : layout.clamp(2)
        if target != source.scale { source.scale = target }
    }

    func resetZoom() -> Bool {
        guard allowsMagnification, let layout else { return false }
        let source = imageView.rootView.source
        let target = layout.clamp(1)
        if target != source.scale { source.scale = target }
        return true
    }

    private func sameRequest(_ lhs: CGFloat, _ rhs: CGFloat) -> Bool {
        lhs == rhs || (lhs.isNaN && rhs.isNaN)
    }

    override func magnify(with event: NSEvent) {
        switch (event.phase, liveMagnification) {
            case (.changed, .interrupted): return
            case (.cancelled, .active): liveMagnification = .interrupted
            default: break
        }
        super.magnify(with: event)
        if case .interrupted = liveMagnification, event.phase == .ended || event.phase == .cancelled {
            endMagnifying()
        }
    }

    private func beginMagnifying() {
        guard allowsMagnification else { return }
        let owner = unsafe window
        let pointer = owner?.currentEvent?.locationInWindow ?? owner?.mouseLocationOutsideOfEventStream
        let point = imagePoint(at: pointer.map { contentView.convert($0, from: nil) } ?? clipCenter)
        liveMagnification = .active(
            point: point,
            location: convert(documentPoint(at: point), from: imageView),
            scale: imageView.rootView.source.scale,
        )
    }

    private func endMagnifying() {
        let source = imageView.rootView.source
        let current = liveMagnification
        liveMagnification = nil
        if case .active(_, _, let scale) = current, allowsMagnification, let layout, sameRequest(source.scale, scale) {
            let settled = layout.clamp(magnification)
            if settled != source.scale { source.scale = settled }
        }
        applyScale()
    }

    private func normalizeScale() {
        let source = imageView.rootView.source
        guard !normalizationPending, let layout, layout.clamp(source.scale) != source.scale else { return }
        normalizationPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { normalizationPending = false }
            if case .active = liveMagnification { return }
            guard let layout = self.layout else { return }
            let source = imageView.rootView.source
            let settled = layout.clamp(source.scale)
            if settled != source.scale { source.scale = settled }
        }
    }

    private func applyScale(liveScale: CGFloat? = nil) {
        guard let layout else {
            setScale(1, limits: 1...1)
            return
        }
        if case .active = liveMagnification {
            setScale(layout.clamp(liveScale ?? magnification), limits: layout.scales)
        } else {
            setScale(layout.clamp(imageView.rootView.source.scale), limits: layout.scales)
            normalizeScale()
        }
    }

    private func setScale(_ target: CGFloat, limits: ClosedRange<CGFloat>) {
        let (lower, upper) = (limits.lowerBound, limits.upperBound)
        if minMagnification > upper { minMagnification = lower }
        if maxMagnification != upper { maxMagnification = upper }
        if minMagnification != lower { minMagnification = lower }
        if magnification != target { setMagnification(target, centeredAt: clipCenter) }
    }

    // --- [VIEWPORT]

    private var layout: ImageZoomGeometry.Layout?

    private var clipCenter: CGPoint {
        CGPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
    }

    override func tile() {
        let previous = documentView.map { _ in (frame: contentView.frame, center: imagePoint(at: clipCenter)) }
        super.tile()
        if let previous, previous.frame != contentView.frame { refit(around: previous.center, viewportChanged: true) }
    }

    private func refit(around center: UnitPoint, viewportChanged: Bool = false) {
        let document = imageView.rootView
        let next = document.source.geometry.layout(in: contentView.frame.size)
        layout = next
        guard let next else {
            imageView.isHidden = true
            if liveMagnification != nil { liveMagnification = .interrupted }
            if allowsMagnification { allowsMagnification = false }
            applyScale()
            if imageView.frame.size != .zero { imageView.setFrameSize(.zero) }
            return
        }
        let resized = imageView.frame.size != next.fit
        let liveScale = magnification
        if resized {
            if !next.scales.contains(liveScale) { setScale(1, limits: 1...1) }
            imageView.setFrameSize(next.fit)
        }
        applyScale(liveScale: liveScale)
        imageView.isHidden = false
        if allowsMagnification != document.isEnabled { allowsMagnification = document.isEnabled }
        guard resized || viewportChanged else { return }
        switch liveMagnification {
            case .active(let point, let location, _): position(point, at: contentView.convert(location, from: self))
            default: position(center, at: clipCenter)
        }
    }

    private func imagePoint(at location: CGPoint) -> UnitPoint {
        let bounds = imageView.bounds
        guard !bounds.isEmpty else { return .center }
        let point = imageView.convert(location, from: contentView)
        return UnitPoint(
            x: min(1, max(0, (point.x - bounds.minX) / bounds.width)),
            y: min(1, max(0, (point.y - bounds.minY) / bounds.height)),
        )
    }

    private func documentPoint(at point: UnitPoint) -> CGPoint {
        let bounds = imageView.bounds
        return CGPoint(x: bounds.minX + point.x * bounds.width, y: bounds.minY + point.y * bounds.height)
    }

    private func position(_ imagePoint: UnitPoint, at location: CGPoint) {
        let point = documentPoint(at: imagePoint)
        let anchor = imageView.convert(location, from: contentView)
        let origin = imageView.convert(contentView.bounds.origin, from: contentView)
        imageView.scroll(CGPoint(x: point.x + (origin.x - anchor.x), y: point.y + (origin.y - anchor.y)))
    }
}

private final class ImageZoomClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: CGRect) -> CGRect {
        var constrained = super.constrainBoundsRect(proposedBounds)
        guard let frame = documentView?.frame else { return constrained }
        if constrained.width >= frame.width { constrained.origin.x = frame.midX - constrained.width / 2 }
        if constrained.height >= frame.height { constrained.origin.y = frame.midY - constrained.height / 2 }
        return constrained
    }
}

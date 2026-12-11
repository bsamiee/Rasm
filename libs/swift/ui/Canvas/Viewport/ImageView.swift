internal import AVFoundation
internal import CoreGraphics
internal import Effects
internal import Foundation
public import Imaging
internal import Interaction
internal import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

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
    @Environment(\.displayScale) private var displayScale
    @State private var response: (request: Request, phase: AsyncImagePhase)?
    private let request: Request?
    private let retainsPreviousImage: Bool
    private let fetch: @Sendable (Request, CGFloat) async throws -> Image
    private let content: (AsyncImagePhase) -> Content

    public init(
        request: Request?,
        retainsPreviousImage: Bool = false,
        fetch: @escaping @Sendable (Request) async throws -> Image,
        @ContentBuilder content: @escaping (AsyncImagePhase) -> Content,
    ) {
        self.request = request
        self.retainsPreviousImage = retainsPreviousImage
        self.fetch = { req, _ in try await fetch(req) }
        self.content = content
    }

    private init(
        request: Request?,
        retainsPreviousImage: Bool,
        scaledFetch: @escaping @Sendable (Request, CGFloat) async throws -> Image,
        @ContentBuilder content: @escaping (AsyncImagePhase) -> Content,
    ) {
        self.request = request
        self.retainsPreviousImage = retainsPreviousImage
        self.fetch = scaledFetch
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
                let scale = displayScale
                let outcome: AsyncImagePhase
                do {
                    outcome = .success(try await fetch(request, scale))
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
        scale: CGFloat? = nil,
        retainsPreviousImage: Bool = false,
        @ContentBuilder content: @escaping (AsyncImagePhase) -> Content,
    ) {
        let request = ThumbnailRequest(thumbnail: thumbnail, maximumPixelDimension: maximumPixelDimension)
        let explicitScale = scale.flatMap { value in value.isFinite && value > 0 ? value : nil }
        self.init(
            request: request,
            retainsPreviousImage: retainsPreviousImage,
            scaledFetch: { req, displayScale in
                let cgImage = try await req.thumbnail.decode(maximumPixelDimension: req.maximumPixelDimension)
                return Image(decorative: cgImage, scale: explicitScale ?? displayScale)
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

    private static let zoomToggleThreshold: CGFloat = 1.05
    private static let stepFactor: CGFloat = 1.25

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Binding private var scale: CGFloat
    @State private var viewport: CanvasViewport
    @State private var containerSize: CGSize = .zero
    @State private var zoomSpring: (spring: LogZoomSpring, startedAt: TimeInterval)?

    private let image: Image
    private let aspectRatio: CGFloat
    private let scaleRange: ClosedRange<CGFloat>
    private let nearestSamplingMinimumZoom: CGFloat
    private let pixelGridMinimumZoom: CGFloat

    public init?(
        _ image: Image,
        aspectRatio: CGFloat,
        scale: Binding<CGFloat>,
        scaleRange: ClosedRange<CGFloat> = 0.5...5,
        nearestSamplingMinimumZoom: CGFloat = CanvasViewport.defaultNearestSamplingMinimumZoom,
        pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom,
    ) {
        guard aspectRatio.isFinite, aspectRatio > 0,
            scaleRange.lowerBound > 0, scaleRange.upperBound.isFinite, scaleRange.lowerBound <= scaleRange.upperBound,
            let initialViewport = CanvasViewport(
                scale: min(max(scale.wrappedValue.isFinite ? scale.wrappedValue : 1, scaleRange.lowerBound), scaleRange.upperBound),
                followsFit: true,
                scaleRange: scaleRange,
                nearestSamplingMinimumZoom: nearestSamplingMinimumZoom,
                pixelGridMinimumZoom: pixelGridMinimumZoom,
            )
        else { return nil }
        self.image = image
        self.aspectRatio = aspectRatio
        _scale = scale
        self.scaleRange = scaleRange
        self.nearestSamplingMinimumZoom = nearestSamplingMinimumZoom
        self.pixelGridMinimumZoom = pixelGridMinimumZoom
        _viewport = State(initialValue: initialViewport)
    }

    public var body: some View {
        let isZoomedIn = scale > Self.zoomToggleThreshold
        let fitSize = fittedSize(in: containerSize)
        let bounds = CGRect(origin: .zero, size: fitSize)
        let isAnimatingZoom = zoomSpring != nil && motionPolicy == .system && !renderActivity.isPaused

        zoomHost(bounds: bounds, isAnimatingZoom: isAnimatingZoom)
            .focusable(isEnabled)
            .cursorStyle(isZoomedIn ? .zoomOut : .zoomIn)
            .onTapGesture(count: 2) {
                guard isEnabled else { return }
                toggleZoom()
            }
            .windowCommandDispatch(commandInventory)
            .onKeyPress(keys: ["+", "=", "-", "0"]) { event in
                guard isEnabled, event.modifiers.isSubset(of: .shift) else { return .ignored }
                return switch event.key {
                    case "-": stepZoom(by: 1 / Self.stepFactor)
                    case "0": resetZoom()
                    default: stepZoom(by: Self.stepFactor)
                }
            }
            .accessibilityValue(Text(Double(scale), format: .percent))
            .accessibilityAdjustableAction { direction in
                switch direction {
                    case .increment: _ = stepZoom(by: Self.stepFactor)
                    case .decrement: _ = stepZoom(by: 1 / Self.stepFactor)
                    @unknown default: break
                }
            }
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size
            } action: { size in
                containerSize = size
                let fitBounds = CGRect(origin: .zero, size: fittedSize(in: size))
                if !fitBounds.isEmpty {
                    viewport.fit(fitBounds, in: CGRect(origin: .zero, size: size), maximumScale: scaleRange.upperBound, follow: viewport.followsFit)
                    let clamped = min(max(scale.isFinite ? scale : 1, scaleRange.lowerBound), scaleRange.upperBound)
                    if !viewport.followsFit {
                        viewport.zoom(to: clamped, anchoredAt: CGPoint(x: size.width / 2, y: size.height / 2))
                        viewport.clampOffset(to: fitBounds)
                    }
                }
            }
            .onChange(of: viewport.scale) { _, updated in
                if abs(scale - updated) > 1e-4 { scale = updated }
            }
            .onChange(of: scale) { _, requested in
                guard requested.isFinite else { return }
                let clamped = min(max(requested, scaleRange.lowerBound), scaleRange.upperBound)
                guard abs(clamped - viewport.scale) > 1e-4 else { return }
                viewport.zoom(to: clamped, anchoredAt: CGPoint(x: containerSize.width / 2, y: containerSize.height / 2))
                let fitBounds = CGRect(origin: .zero, size: fittedSize(in: containerSize))
                viewport.clampOffset(to: fitBounds)
            }
    }

    @ViewBuilder
    private func zoomHost(bounds: CGRect, isAnimatingZoom: Bool) -> some View {
        let canvas = InfiniteCanvas(
            viewport: $viewport,
            contentBounds: bounds.isEmpty ? nil : bounds,
            maximumFitScale: scaleRange.upperBound,
            rubberBand: .standard,
            isNavigationEnabled: isEnabled,
            background: { activeViewport in
                if activeViewport.scale >= pixelGridMinimumZoom {
                    CanvasDotGrid(
                        viewport: activeViewport,
                        policy: CanvasGridPolicy(pattern: .grid, pixelGridMinimumZoom: pixelGridMinimumZoom),
                    )
                }
            },
            content: { activeViewport in
                if !bounds.isEmpty {
                    image
                        .interpolation(activeViewport.scale >= nearestSamplingMinimumZoom ? .none : .high)
                        .resizable()
                        .canvasPlacement(.bounds(bounds))
                }
            },
        )
        if isAnimatingZoom {
            TimelineView(.animation(minimumInterval: renderActivity.frameInterval)) { timeline in
                canvas.onChange(of: timeline.date) { _, date in
                    advanceZoomSpring(at: date.timeIntervalSinceReferenceDate)
                }
            }
        } else {
            canvas
        }
    }

    private func fittedSize(in viewportSize: CGSize) -> CGSize {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return .zero }
        return AVMakeRect(aspectRatio: CGSize(width: aspectRatio, height: 1), insideRect: CGRect(origin: .zero, size: viewportSize)).size
    }

    private func toggleZoom() {
        let target = scale > Self.zoomToggleThreshold ? min(max(1, scaleRange.lowerBound), scaleRange.upperBound) : min(max(2, scaleRange.lowerBound), scaleRange.upperBound)
        animateZoom(to: target)
    }

    private func stepZoom(by factor: CGFloat) -> KeyPress.Result {
        let target = min(max(viewport.scale * factor, scaleRange.lowerBound), scaleRange.upperBound)
        animateZoom(to: target)
        return .handled
    }

    private func resetZoom() -> KeyPress.Result {
        animateZoom(to: min(max(1, scaleRange.lowerBound), scaleRange.upperBound))
        return .handled
    }

    private func animateZoom(to target: CGFloat) {
        let anchor = CGPoint(x: containerSize.width / 2, y: containerSize.height / 2)
        guard motionPolicy == .system,
            !renderActivity.isPaused,
            let spring = LogZoomSpring(startScale: viewport.scale, targetScale: target, anchor: anchor)
        else {
            zoomSpring = nil
            viewport.zoom(to: target, anchoredAt: anchor)
            viewport.clampOffset(to: CGRect(origin: .zero, size: fittedSize(in: containerSize)))
            return
        }
        zoomSpring = (spring, Date.timeIntervalSinceReferenceDate)
    }

    private func advanceZoomSpring(at timestamp: TimeInterval) {
        guard let active = zoomSpring else { return }
        let elapsed = max(0, timestamp - active.startedAt)
        viewport.zoom(to: active.spring.scale(at: elapsed), anchoredAt: active.spring.anchor)
        viewport.clampOffset(to: CGRect(origin: .zero, size: fittedSize(in: containerSize)))
        if active.spring.isSettled(at: elapsed) {
            zoomSpring = nil
        }
    }

    private var commandInventory: CommandInventory<ImageZoomCommandID> {
        CommandInventory([
            Command(id: .zoomIn, title: String(localized: LocalizedStringResource("Zoom In", bundle: .module)), shortcut: KeyboardShortcut("=", modifiers: .command), isEnabled: isEnabled) {
                _ = stepZoom(by: Self.stepFactor)
            },
            Command(id: .zoomOut, title: String(localized: LocalizedStringResource("Zoom Out", bundle: .module)), shortcut: KeyboardShortcut("-", modifiers: .command), isEnabled: isEnabled) {
                _ = stepZoom(by: 1 / Self.stepFactor)
            },
            Command(id: .zoomToFit, title: String(localized: LocalizedStringResource("Zoom to Fit", bundle: .module)), shortcut: KeyboardShortcut("0", modifiers: .command), isEnabled: isEnabled) {
                _ = resetZoom()
            },
        ])
    }
}

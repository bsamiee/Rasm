import AppKit
public import CoreFoundation
import Foundation
import Observation
public import SwiftUI
import Windowing

// --- [SERVICES] --------------------------------------------------------------------------

@MainActor @Observable
private final class OnboardingScreen {
    private(set) var availableHeight: CGFloat?
    @ObservationIgnored private var observers: [NotificationCenter.ObservationToken] = []
    @ObservationIgnored private var chromeObserver: NSKeyValueObservation?

    func attach(to window: NSWindow?) {
        observers.removeAll()
        chromeObserver?.invalidate()
        chromeObserver = nil
        refresh(from: window)
        guard let window else { return }

        let refresh: @MainActor @Sendable () -> Void = { [weak self, weak window] in
            self?.refresh(from: window)
        }
        chromeObserver = window.observe(\.contentLayoutRect) { _, _ in
            MainActor.assumeIsolated(refresh)
        }

        let center = NotificationCenter.default
        observers = [
            center.addObserver(of: window, for: .didChangeScreen) { _ in refresh() },
            center.addObserver(of: window, for: .didResize) { _ in refresh() },
            center.addObserver(of: NSApplication.self, for: .didChangeScreenParameters) { _ in refresh() },
        ]
    }

    private func refresh(from window: NSWindow?) {
        guard let window, let screen = window.screen else {
            availableHeight = nil
            return
        }
        let chromeHeight = max(0, window.frame.height - window.contentLayoutRect.height)
        availableHeight = max(0, screen.visibleFrame.height - chromeHeight)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct OnboardingPage<Content: View, Footer: View>: View {
    // --- [CONFIGURATION]

    private let maximumContentHeight: CGFloat?
    private let content: Content
    private let footer: Footer

    public init(
        maximumContentHeight: CGFloat? = nil,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer,
    ) {
        self.maximumContentHeight = maximumContentHeight.flatMap { height in height.isFinite && height >= 0 ? height : nil }
        self.content = content()
        self.footer = footer()
    }

    // --- [LAYOUT]

    @Environment(\.interfaceTheme) private var theme
    @State private var screen = OnboardingScreen()
    @State private var viewport: ScrollViewportGeometry?
    @State private var bodyExtent: CGFloat?
    @State private var footerHeight: CGFloat?

    public var body: some View {
        let fitsContent = maximumContentHeight != nil
        let contentLimit = maximumContentHeight ?? .infinity
        let idealBody = bodyExtent.map { min($0, contentLimit) } ?? maximumContentHeight
        let bootstrapFooterHeight = NSFont.systemFontSize + 2 * (theme.metrics.contentPadding ?? NSFont.systemFontSize)
        let footerOccupancy = footerHeight ?? bootstrapFooterHeight
        let verticalInsets = viewport?.verticalInsets ?? 0
        let idealHeight = idealBody.map { min($0 + footerOccupancy + verticalInsets, .greatestFiniteMagnitude) }
        let viewportHeight = viewport.map { geometry in
            let room = geometry.availableHeight - footerOccupancy
            let height = room > 0 ? room : min(geometry.availableHeight, idealBody ?? geometry.availableHeight)
            return min(height, contentLimit)
        }

        FittedScrollViewport(
            idealHeight: idealHeight,
            maximumHeight: fitsContent ? screen.availableHeight : nil,
            fillsAvailableHeight: !fitsContent,
        ) {
            ScrollView {
                VStack(spacing: 0) {
                    if maximumContentHeight != 0 {
                        scrollableBody
                            .frame(minHeight: viewportHeight, idealHeight: viewportHeight, maxHeight: viewportHeight ?? maximumContentHeight, alignment: .top)
                    }
                    actionBar
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .onScrollGeometryChange(for: ScrollViewportGeometry.self, of: ScrollViewportGeometry.init) { _, geometry in
                viewport = geometry
            }
        }
        .background {
            if fitsContent {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .onContainingWindowChange { screen.attach(to: $0) }
            }
        }
    }

    private var scrollableBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: theme.metrics.itemSpacing) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.all, theme.metrics.contentPadding)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onScrollGeometryChange(for: CGFloat?.self) { geometry in
            guard geometry.containerSize.height > 0 else { return nil }
            return max(0, geometry.contentSize.height + ScrollViewportGeometry(geometry).verticalInsets)
        } action: { _, height in
            if let height { bodyExtent = height }
        }
    }

    private var actionBar: some View {
        Group(subviews: footer) { subviews in
            VStack(spacing: 0) {
                if !subviews.isEmpty {
                    Divider().accessibilityHidden(true)
                    HStack(spacing: theme.metrics.itemSpacing) { subviews }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(.all, theme.metrics.contentPadding)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self, of: \.size.height) { footerHeight = $0 }
        }
    }
}

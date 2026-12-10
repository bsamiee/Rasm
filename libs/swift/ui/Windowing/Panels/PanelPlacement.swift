public import AppKit
internal import Desktop
internal import WindowLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum PanelAnchorEdge: Hashable, Sendable {
    case leading
    case trailing
    case top
    case bottom

    public var opposite: Self {
        switch self {
            case .bottom: .top
            case .top: .bottom
            case .leading: .trailing
            case .trailing: .leading
        }
    }

    public func candidateFrame(
        anchorRect: CGRect,
        size: CGSize,
        margin: CGFloat,
    ) -> CGRect {
        switch self {
            case .bottom:
                CGRect(x: anchorRect.midX - size.width * 0.5, y: anchorRect.minY - margin - size.height, width: size.width, height: size.height)
            case .top:
                CGRect(x: anchorRect.midX - size.width * 0.5, y: anchorRect.maxY + margin, width: size.width, height: size.height)
            case .leading:
                CGRect(x: anchorRect.minX - margin - size.width, y: anchorRect.midY - size.height * 0.5, width: size.width, height: size.height)
            case .trailing:
                CGRect(x: anchorRect.maxX + margin, y: anchorRect.midY - size.height * 0.5, width: size.width, height: size.height)
        }
    }

    public func overflows(_ frame: CGRect, beyond bounds: CGRect) -> Bool {
        switch self {
            case .bottom: frame.minY < bounds.minY
            case .top: frame.maxY > bounds.maxY
            case .leading: frame.minX < bounds.minX
            case .trailing: frame.maxX > bounds.maxX
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct MenuBarClearance: Equatable, Sendable {
    public let leftEdgeWidth: CGFloat
    public let rightEdgeWidth: CGFloat
    public let barHeight: CGFloat

    public init(leftEdgeWidth: CGFloat, rightEdgeWidth: CGFloat, barHeight: CGFloat) {
        self.leftEdgeWidth = max(0, leftEdgeWidth)
        self.rightEdgeWidth = max(0, rightEdgeWidth)
        self.barHeight = max(0, barHeight)
    }
}

public struct NotchGeometry: Equatable, Sendable {
    public static let defaultMenuBarHeight: CGFloat = 24
    public static let defaultExpandedSize = CGSize(width: 420, height: 180)
    public static let defaultBackingScale: CGFloat = 2
    private static let collapsedFallbackMinimumWidth: CGFloat = 180
    private static let collapsedFallbackWidthFraction: CGFloat = 0.45

    public let displayUUID: UUID?
    public let screenFrame: CGRect
    public let notchWidth: CGFloat
    public let notchHeight: CGFloat
    public let menuBarHeight: CGFloat
    public let leftWingWidth: CGFloat
    public let rightWingWidth: CGFloat
    public let expandedSize: CGSize

    public var hasHardwareNotch: Bool {
        notchWidth > 0 && notchHeight > 0
    }

    public init(
        displayUUID: UUID? = nil,
        screenFrame: CGRect = .zero,
        notchWidth: CGFloat = 0,
        notchHeight: CGFloat = 0,
        menuBarHeight: CGFloat = Self.defaultMenuBarHeight,
        leftWingWidth: CGFloat = 0,
        rightWingWidth: CGFloat = 0,
        expandedSize: CGSize = Self.defaultExpandedSize,
    ) {
        self.displayUUID = displayUUID
        self.screenFrame = screenFrame
        self.notchWidth = max(0, notchWidth)
        self.notchHeight = max(0, notchHeight)
        self.menuBarHeight = max(0, menuBarHeight)
        self.leftWingWidth = max(0, leftWingWidth)
        self.rightWingWidth = max(0, rightWingWidth)
        self.expandedSize = expandedSize
    }

    @MainActor
    public static func resolve(
        for screen: NSScreen,
        expandedSize: CGSize = Self.defaultExpandedSize,
        clearance: MenuBarClearance? = nil,
    ) -> Self {
        let workArea = Desktop.Display.WorkArea(screen: screen)
        let leftArea = screen.auxiliaryTopLeftArea ?? .zero
        let rightArea = screen.auxiliaryTopRightArea ?? .zero
        let visibleBarHeight = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let hardwareNotchHeight = screen.safeAreaInsets.top
        let derivedBarHeight = max(hardwareNotchHeight, clearance?.barHeight ?? visibleBarHeight)

        let leftEndX = leftArea.isEmpty ? screen.frame.midX : leftArea.maxX
        let rightStartX = rightArea.isEmpty ? screen.frame.midX : rightArea.minX
        let notchWidth = (!leftArea.isEmpty && !rightArea.isEmpty) ? max(0, rightStartX - leftEndX) : 0

        return Self(
            displayUUID: workArea?.uuid,
            screenFrame: screen.frame,
            notchWidth: notchWidth,
            notchHeight: hardwareNotchHeight,
            menuBarHeight: derivedBarHeight,
            leftWingWidth: clearance?.leftEdgeWidth ?? leftArea.width,
            rightWingWidth: clearance?.rightEdgeWidth ?? rightArea.width,
            expandedSize: expandedSize,
        )
    }

    public func collapsedFrame(backingScaleFactor: CGFloat = Self.defaultBackingScale) -> CGRect {
        let width =
            hasHardwareNotch
            ? notchWidth
            : min(max(Self.collapsedFallbackMinimumWidth, expandedSize.width * Self.collapsedFallbackWidthFraction), screenFrame.width)
        let height = max(notchHeight, menuBarHeight)
        let rect = CGRect(
            x: screenFrame.midX - width * 0.5,
            y: screenFrame.maxY - height,
            width: width,
            height: height,
        )
        return rect.pixelAligned(scale: backingScaleFactor)
    }

    public func expandedFrame(bleed: CGFloat = 0, backingScaleFactor: CGFloat = Self.defaultBackingScale) -> CGRect {
        let rect = CGRect(
            x: screenFrame.midX - expandedSize.width * 0.5,
            y: screenFrame.maxY - expandedSize.height - bleed,
            width: expandedSize.width,
            height: expandedSize.height + bleed,
        )
        return rect.pixelAligned(scale: backingScaleFactor)
    }
}

public enum PanelPlacement: Equatable, Sendable {
    public static let defaultAnchorMargin: CGFloat = 6
    public static let defaultEdgeInset: CGFloat = 12
    public static let defaultCornerInset = CGSize(width: 16, height: 16)

    case center(displayID: CGDirectDisplayID? = nil)
    case cursor(offset: CGSize = .zero)
    case anchored(rect: CGRect, edge: PanelAnchorEdge = .bottom, margin: CGFloat = Self.defaultAnchorMargin, flipIfOverflow: Bool = true)
    case notch(geometry: NotchGeometry, bleed: CGFloat = 0)
    case screenEdge(edge: PanelAnchorEdge, inset: CGFloat = Self.defaultEdgeInset, displayID: CGDirectDisplayID? = nil)
    case corner(horizontal: PanelAnchorEdge, vertical: PanelAnchorEdge, inset: CGSize = Self.defaultCornerInset, displayID: CGDirectDisplayID? = nil)
    case frame(CGRect)

    public struct StatusAnchor: Equatable, Sendable {
        public let displayID: CGDirectDisplayID
        public let centerX: CGFloat
        public let bottomY: CGFloat

        public init(displayID: CGDirectDisplayID, centerX: CGFloat, bottomY: CGFloat) {
            self.displayID = displayID
            self.centerX = centerX
            self.bottomY = bottomY
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor
public enum PanelPlacementResolver {
    private static let fallbackScreenVisibleBounds = NSRect(x: 0, y: 0, width: 1280, height: 800)
    private static let fallbackBackingScale: CGFloat = 2
    private static let minimumAnchorDimension: CGFloat = 1

    public static func visibleStatusButton(_ control: NSControl?) -> (button: NSControl, window: NSWindow, bounds: NSRect)? {
        guard let control, let window = unsafe control.window else { return nil }
        let bounds = window.convertToScreen(control.convert(control.bounds, to: nil))
        guard bounds.width > minimumAnchorDimension, bounds.height > minimumAnchorDimension else { return nil }
        return (control, window, bounds)
    }

    public static func below(
        _ control: NSControl?,
        size: CGSize,
        fallbackScreen: NSScreen?,
        retaining anchor: inout PanelPlacement.StatusAnchor?,
        margin: CGFloat = PanelPlacement.defaultAnchorMargin,
    ) -> CGRect {
        let screens = NSScreen.screens
        if let (_, window, bounds) = visibleStatusButton(control) {
            let screen = window.screen ?? targetScreen(for: bounds, in: screens, fallback: fallbackScreen)
            let metrics = screenMetrics(for: screen)
            let displayID = screen?.cgDirectDisplayID ?? CGMainDisplayID()
            anchor = PanelPlacement.StatusAnchor(displayID: displayID, centerX: bounds.midX, bottomY: bounds.minY)
            return alignedFrame(
                size: size,
                anchorPoint: CGPoint(x: bounds.midX, y: bounds.minY - margin),
                alignment: CGPoint(x: 0.5, y: 1),
                visibleBounds: metrics.visibleFrame,
                scale: metrics.scale,
            )
        }
        if let saved = anchor {
            let matchedScreen = screens.first { screen in screen.cgDirectDisplayID == saved.displayID } ?? fallbackScreen ?? NSScreen.main
            let metrics = screenMetrics(for: matchedScreen)
            return alignedFrame(
                size: size,
                anchorPoint: CGPoint(x: saved.centerX, y: saved.bottomY - margin),
                alignment: CGPoint(x: 0.5, y: 1),
                visibleBounds: metrics.visibleFrame,
                scale: metrics.scale,
            )
        }
        return resolve(.center(), size: size, referenceScreen: fallbackScreen)
    }

    public static func resolve(
        _ placement: PanelPlacement,
        size: CGSize,
        referenceScreen: NSScreen? = nil,
    ) -> CGRect {
        let screens = NSScreen.screens
        switch placement {
            case .frame(let rect):
                let metrics = screenMetrics(for: targetScreen(for: rect, in: screens, fallback: referenceScreen))
                return rect.pixelAligned(scale: metrics.scale)

            case .notch(let geometry, let bleed):
                let screen = matchedScreen(uuid: geometry.displayUUID, displayID: nil, in: screens, fallback: referenceScreen)
                let resolvedGeometry =
                    screen.map { target in
                        NotchGeometry.resolve(for: target, expandedSize: size)
                    } ?? geometry
                return resolvedGeometry.expandedFrame(bleed: bleed, backingScaleFactor: screenMetrics(for: screen).scale)

            case .center(let displayID):
                let metrics = screenMetrics(for: matchedScreen(uuid: nil, displayID: displayID, in: screens, fallback: referenceScreen))
                return alignedFrame(
                    size: size,
                    anchorPoint: CGPoint(x: metrics.visibleFrame.midX, y: metrics.visibleFrame.midY),
                    alignment: CGPoint(x: 0.5, y: 0.5),
                    visibleBounds: metrics.visibleFrame,
                    scale: metrics.scale,
                )

            case .cursor(let offset):
                let mouseLocation = NSEvent.mouseLocation
                let screen = screens.first { screen in screen.frame.contains(mouseLocation) } ?? referenceScreen ?? NSScreen.main
                let metrics = screenMetrics(for: screen)
                return alignedFrame(
                    size: size,
                    anchorPoint: CGPoint(x: mouseLocation.x + offset.width, y: mouseLocation.y + offset.height),
                    alignment: CGPoint(x: 0.5, y: 1),
                    visibleBounds: metrics.visibleFrame,
                    scale: metrics.scale,
                )

            case .anchored(let anchorRect, let edge, let margin, let flipIfOverflow):
                let metrics = screenMetrics(for: targetScreen(for: anchorRect, in: screens, fallback: referenceScreen))
                let resolved = resolveAnchored(
                    anchorRect: anchorRect,
                    size: size,
                    edge: edge,
                    margin: margin,
                    flipIfOverflow: flipIfOverflow,
                    visibleBounds: metrics.visibleFrame,
                )
                return resolved.pixelAligned(scale: metrics.scale)

            case .screenEdge(let edge, let inset, let displayID):
                let metrics = screenMetrics(for: matchedScreen(uuid: nil, displayID: displayID, in: screens, fallback: referenceScreen))
                let bounds = metrics.visibleFrame
                let (point, alignment): (CGPoint, CGPoint) =
                    switch edge {
                        case .leading: (CGPoint(x: bounds.minX + inset, y: bounds.midY), CGPoint(x: 0, y: 0.5))
                        case .trailing: (CGPoint(x: bounds.maxX - inset, y: bounds.midY), CGPoint(x: 1, y: 0.5))
                        case .top: (CGPoint(x: bounds.midX, y: bounds.maxY - inset), CGPoint(x: 0.5, y: 1))
                        case .bottom: (CGPoint(x: bounds.midX, y: bounds.minY + inset), CGPoint(x: 0.5, y: 0))
                    }
                return alignedFrame(size: size, anchorPoint: point, alignment: alignment, visibleBounds: bounds, scale: metrics.scale)

            case .corner(let horizontal, let vertical, let inset, let displayID):
                let metrics = screenMetrics(for: matchedScreen(uuid: nil, displayID: displayID, in: screens, fallback: referenceScreen))
                let bounds = metrics.visibleFrame
                let (x, alignX): (CGFloat, CGFloat) =
                    switch horizontal {
                        case .trailing: (bounds.maxX - inset.width, 1)
                        case .leading, .top, .bottom: (bounds.minX + inset.width, 0)
                    }
                let (y, alignY): (CGFloat, CGFloat) =
                    switch vertical {
                        case .top: (bounds.maxY - inset.height, 1)
                        case .bottom, .leading, .trailing: (bounds.minY + inset.height, 0)
                    }
                return alignedFrame(
                    size: size,
                    anchorPoint: CGPoint(x: x, y: y),
                    alignment: CGPoint(x: alignX, y: alignY),
                    visibleBounds: bounds,
                    scale: metrics.scale,
                )
        }
    }

    public static func resolveAnchored(
        anchorRect: CGRect,
        size: CGSize,
        edge: PanelAnchorEdge,
        margin: CGFloat,
        flipIfOverflow: Bool,
        visibleBounds: CGRect,
    ) -> CGRect {
        let primary = edge.candidateFrame(anchorRect: anchorRect, size: size, margin: margin)
        let chosen =
            flipIfOverflow && edge.overflows(primary, beyond: visibleBounds)
            ? edge.opposite.candidateFrame(anchorRect: anchorRect, size: size, margin: margin)
            : primary
        return DisplayFrame.clampedRect(chosen, to: visibleBounds)
    }

    private static func screenMetrics(for screen: NSScreen?) -> (visibleFrame: CGRect, scale: CGFloat) {
        (screen?.visibleFrame ?? fallbackScreenVisibleBounds, screen?.backingScaleFactor ?? fallbackBackingScale)
    }

    private static func alignedFrame(
        size: CGSize,
        anchorPoint: CGPoint,
        alignment: CGPoint,
        visibleBounds: CGRect,
        scale: CGFloat,
    ) -> CGRect {
        let placement = WindowPlacement.resolve(
            .aligned(size: size, at: anchorPoint, alignment: alignment),
            in: visibleBounds,
        )
        let candidate =
            placement?.frame
            ?? DisplayFrame.clampedRect(
                CGRect(
                    x: anchorPoint.x - size.width * alignment.x,
                    y: anchorPoint.y - size.height * alignment.y,
                    width: size.width,
                    height: size.height,
                ),
                to: visibleBounds,
            )
        return candidate.pixelAligned(scale: scale)
    }

    private static func targetScreen(for rect: CGRect, in screens: [NSScreen], fallback: NSScreen?) -> NSScreen? {
        let best =
            screens
            .compactMap { screen -> (screen: NSScreen, area: CGFloat)? in
                let overlap = rect.intersection(screen.frame)
                guard !overlap.isNull, !overlap.isEmpty else { return nil }
                return (screen, overlap.width * overlap.height)
            }
            .max { lhs, rhs in lhs.area < rhs.area }
        return best?.screen ?? fallback ?? NSScreen.main
    }

    internal static func matchedScreen(
        uuid: UUID?,
        displayID: CGDirectDisplayID?,
        in screens: [NSScreen],
        fallback: NSScreen?,
    ) -> NSScreen? {
        let byUUID: NSScreen? = uuid.flatMap { target in
            screens.first { screen in Desktop.Display.WorkArea(screen: screen)?.uuid == target }
        }
        let byDisplayID: NSScreen? = displayID.flatMap { target in
            screens.first { screen in screen.cgDirectDisplayID == target }
        }
        return byUUID ?? byDisplayID ?? fallback
            ?? NSScreen.main
    }
}

extension CGFloat {
    internal func pixelAligned(scale: CGFloat) -> CGFloat {
        let resolvedScale = scale.isFinite && scale > 0 ? scale : 1
        return (self * resolvedScale).rounded() / resolvedScale
    }
}

extension CGPoint {
    internal func pixelAligned(scale: CGFloat) -> CGPoint {
        CGPoint(x: x.pixelAligned(scale: scale), y: y.pixelAligned(scale: scale))
    }
}

extension CGRect {
    internal func pixelAligned(scale: CGFloat) -> CGRect {
        let alignedMinX = minX.pixelAligned(scale: scale)
        let alignedMinY = minY.pixelAligned(scale: scale)
        let alignedMaxX = maxX.pixelAligned(scale: scale)
        let alignedMaxY = maxY.pixelAligned(scale: scale)
        return CGRect(x: alignedMinX, y: alignedMinY, width: max(0, alignedMaxX - alignedMinX), height: max(0, alignedMaxY - alignedMinY))
    }
}

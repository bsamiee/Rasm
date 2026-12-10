public import AppKit
public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public enum StatusItemVisibility: Hashable, Sendable {
    case visible
    case displacedByManager
    case blockedBySystem
    case hiddenNoProxy
}

// --- [MODELS] --------------------------------------------------------------------------

public struct StatusLayerWindowSnapshot: Equatable, Sendable {
    public let ownerPID: pid_t
    public let bounds: CGRect
    public let alpha: Double
    public let zOrder: Int

    public init(ownerPID: pid_t, bounds: CGRect, alpha: Double, zOrder: Int) {
        self.ownerPID = ownerPID
        self.bounds = bounds
        self.alpha = alpha
        self.zOrder = zOrder
    }
}

public struct DisplayMenuBarStrip: Equatable, Sendable {
    public let displayID: CGDirectDisplayID
    public let quartzRect: CGRect

    public init(displayID: CGDirectDisplayID, quartzRect: CGRect) {
        self.displayID = displayID
        self.quartzRect = quartzRect
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum StatusItemVisibilityProbe: Sendable {
    public static let defaultMenuBarHeight: CGFloat = 24
    private static let minimumStripHeight: CGFloat = 1
    private static let controlCenterExtensionURLString = "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension"
    private static let systemStatusOwnerBlacklist: Set<pid_t> = [0]

    public static func activeMenuBarStrips(barHeight: CGFloat = defaultMenuBarHeight) -> [DisplayMenuBarStrip] {
        var displayCount: UInt32 = 0
        guard unsafe CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard unsafe CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else { return [] }
        return displays.prefix(Int(displayCount)).map { displayID in
            let bounds = CGDisplayBounds(displayID)
            let strip = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: max(Self.minimumStripHeight, barHeight))
            return DisplayMenuBarStrip(displayID: displayID, quartzRect: strip)
        }
    }

    public static func liveStatusWindows() -> [StatusLayerWindowSnapshot] {
        let targetLayer = Int(CGWindowLevelForKey(.statusWindow))
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let layerKey = kCGWindowLayer as String
        let pidKey = kCGWindowOwnerPID as String
        let boundsKey = kCGWindowBounds as String
        let alphaKey = kCGWindowAlpha as String
        return rawList.enumerated().compactMap { index, entry in
            guard let layer = entry[layerKey] as? Int, layer == targetLayer,
                let ownerPID = entry[pidKey] as? pid_t,
                let boundsMap = entry[boundsKey] as? [String: Any],
                let bounds = CGRect(dictionaryRepresentation: boundsMap as CFDictionary)
            else {
                return nil
            }
            let alpha = (entry[alphaKey] as? Double) ?? 1
            return StatusLayerWindowSnapshot(ownerPID: ownerPID, bounds: bounds, alpha: alpha, zOrder: index)
        }
    }

    @MainActor
    public static func probe(
        isItemVisible: Bool,
        barHeight: CGFloat = NSStatusBar.system.thickness,
    ) -> StatusItemVisibility {
        classify(
            isItemVisible: isItemVisible,
            ownerPID: ProcessInfo.processInfo.processIdentifier,
            statusWindows: liveStatusWindows(),
            menuBarStrips: activeMenuBarStrips(barHeight: barHeight),
        )
    }

    public static func classify(
        isItemVisible: Bool,
        ownerPID: pid_t,
        statusWindows: [StatusLayerWindowSnapshot],
        menuBarStrips: [DisplayMenuBarStrip],
    ) -> StatusItemVisibility {
        guard isItemVisible else { return .hiddenNoProxy }

        let ownWindows = statusWindows.filter { window in
            window.ownerPID == ownerPID && window.alpha > 0 && !window.bounds.isEmpty
        }
        guard !ownWindows.isEmpty else { return .blockedBySystem }

        let foreignWindows = statusWindows.filter { window in
            window.ownerPID != ownerPID && !systemStatusOwnerBlacklist.contains(window.ownerPID) && window.alpha > 0
        }

        let hasVisibleUnoccluded = ownWindows.contains { own in
            let onMenuBar = menuBarStrips.contains { strip in strip.quartzRect.intersects(own.bounds) }
            guard onMenuBar else { return false }
            let center = CGPoint(x: own.bounds.midX, y: own.bounds.midY)
            let occluded = foreignWindows.contains { foreign in
                foreign.zOrder < own.zOrder && foreign.bounds.contains(center)
            }
            return !occluded
        }
        return hasVisibleUnoccluded ? .visible : .displacedByManager
    }

    @MainActor
    @discardableResult
    public static func openMenuBarSystemSettings() -> Bool {
        guard let url = URL(string: controlCenterExtensionURLString) else { return false }
        return NSWorkspace.shared.open(url)
    }
}

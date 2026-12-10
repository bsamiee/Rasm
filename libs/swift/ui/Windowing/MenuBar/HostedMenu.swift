public import AppKit
private import CoreImage
private import CoreImage.CIFilterBuiltins
internal import OrderedCollections
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public enum HostedMenu {
    public static let defaultCardWidth: CGFloat = 280
    private static let fallbackCardHeight: CGFloat = 36
    public static func makeMenu<Content: View>(@ContentBuilder rootView: () -> Content) -> NSHostingMenu<Content> {
        NSHostingMenu(rootView: rootView())
    }

    public static func makeMenuItem(
        title: String,
        image: NSImage? = nil,
        preferredImageVisibility: NSMenuItem.ImageVisibility = .visible,
        badge: NSMenuItemBadge? = nil,
        keyEquivalent: String = "",
        modifierMask: NSEvent.ModifierFlags = [.command],
        action: Selector? = nil,
        target: AnyObject? = nil,
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: keyEquivalent)
        item.keyEquivalentModifierMask = modifierMask
        item.target = target
        item.preferredImageVisibility = preferredImageVisibility
        item.image = image
        item.badge = badge
        return item
    }

    public static func installCardRow<Content: View>(
        _ rowView: HostedMenuCardRow<Content>,
        into item: NSMenuItem,
        width: CGFloat = defaultCardWidth,
        typographyKey: String = "regular",
        heightCache: MenuRowHeightCache? = nil,
    ) {
        item.title = ""
        rowView.replant(into: item)
        let measureHeight: () -> CGFloat = {
            let fitting = rowView.fittingSize.height
            return fitting > 0 ? fitting : Self.fallbackCardHeight
        }
        let resolvedHeight = heightCache?.resolveHeight(forKey: typographyKey, width: width, measure: measureHeight) ?? measureHeight()
        rowView.frame = NSRect(x: 0, y: 0, width: width, height: resolvedHeight)
    }
}

@MainActor
public final class MenuRowHeightCache {
    public static let maximumEntries = 128

    private struct CacheKey: Hashable {
        let typographyKey: String
        let roundedWidth: Int

        init(typographyKey: String, width: CGFloat) {
            self.typographyKey = typographyKey
            self.roundedWidth = Int(width.rounded())
        }
    }

    private var storage: OrderedDictionary<CacheKey, CGFloat> = [:]

    public var count: Int {
        storage.count
    }

    public init() {}

    public func cachedHeight(forKey typographyKey: String, width: CGFloat) -> CGFloat? {
        let key = CacheKey(typographyKey: typographyKey, width: width)
        guard let value = storage.removeValue(forKey: key) else { return nil }
        storage[key] = value
        return value
    }

    public func storeHeight(_ height: CGFloat, forKey typographyKey: String, width: CGFloat) {
        let key = CacheKey(typographyKey: typographyKey, width: width)
        _ = storage.removeValue(forKey: key)
        if storage.count >= Self.maximumEntries {
            storage.removeFirst()
        }
        storage[key] = height
    }

    public func resolveHeight(forKey typographyKey: String, width: CGFloat, measure: () -> CGFloat) -> CGFloat {
        if let existing = cachedHeight(forKey: typographyKey, width: width) {
            return existing
        }
        let measured = measure()
        storeHeight(measured, forKey: typographyKey, width: width)
        return measured
    }

    public func invalidateAll() {
        storage.removeAll()
    }
}

@MainActor
public final class HostedMenuCardRow<Content: View>: NSHostingView<Content> {
    private static var highlightLuminanceGain: CGFloat { 1.08 }

    public private(set) var isRowHighlighted = false
    private var appliedHighlightState: Bool?

    public required init(rootView: Content) {
        super.init(rootView: rootView)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    public func replant(into item: NSMenuItem) {
        item.title = ""
        item.view = self
        needsDisplay = true
    }

    public func updateHighlight(_ highlighted: Bool) {
        guard isRowHighlighted != highlighted else { return }
        isRowHighlighted = highlighted
        applyHighlightFilter(highlighted)
    }

    public override func draw(_ dirtyRect: NSRect) {
        let shouldHighlight = enclosingMenuItem?.isHighlighted == true || isRowHighlighted
        applyHighlightFilter(shouldHighlight)
        super.draw(dirtyRect)
    }

    private func applyHighlightFilter(_ highlighted: Bool) {
        guard appliedHighlightState != highlighted else { return }
        appliedHighlightState = highlighted
        guard highlighted else {
            layer?.filters = nil
            return
        }
        let gain = Self.highlightLuminanceGain
        let filter = CIFilter.colorMatrix()
        filter.rVector = CIVector(x: gain, y: 0, z: 0, w: 0)
        filter.gVector = CIVector(x: 0, y: gain, z: 0, w: 0)
        filter.bVector = CIVector(x: 0, y: 0, z: gain, w: 0)
        layer?.filters = [filter]
    }
}

@available(*, unavailable)
extension HostedMenuCardRow: Sendable {}

private final class StatusMenuCoordinator: NSObject, NSMenuDelegate {
    @MainActor var onKeyEquivalent: (@MainActor (NSEvent) -> Bool)?

    @objc
    private func consumeHandledKeyEquivalent() {}

    func menuHasKeyEquivalent(
        _: NSMenu,
        for event: NSEvent,
        target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
        action: UnsafeMutablePointer<Selector?>,
    ) -> Bool {
        guard onKeyEquivalent?(event) == true else { return false }
        unsafe target.pointee = self
        unsafe action.pointee = #selector(consumeHandledKeyEquivalent)
        return true
    }
}

@MainActor
public final class InteractiveStatusMenu: NSMenu {
    public var onKeyEquivalent: (@MainActor (NSEvent) -> Bool)? {
        didSet {
            coordinator.onKeyEquivalent = onKeyEquivalent
            if delegate !== coordinator {
                delegate = coordinator
            }
        }
    }

    private let coordinator = StatusMenuCoordinator()

    public func repostEvent(_ event: NSEvent, into window: NSWindow? = nil) {
        cancelTracking()
        guard let window else { return }
        Task { @MainActor in
            window.sendEvent(event)
        }
    }
}

@MainActor
public final class HostedScenes<Content: Scene> {
    public let representation: NSHostingSceneRepresentation<Content>
    public private(set) var isInstalled = false

    public var environment: EnvironmentValues {
        representation.environment
    }

    public init(@SceneBuilder rootScene: () -> Content) {
        self.representation = NSHostingSceneRepresentation(rootScene: rootScene)
    }

    public func install(into application: NSApplication = .shared) {
        guard !isInstalled else { return }
        application.addSceneRepresentation(representation)
        isInstalled = true
    }
}

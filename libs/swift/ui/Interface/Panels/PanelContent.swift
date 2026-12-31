internal import AppKit
internal import ColorUI
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct PanelControls: ViewModifier {
    struct Actions {
        let presentation: Binding<Bool>
        let pin: Binding<Bool>
        let dismissal: DismissPanelAction
    }

    let controls: Actions?
    let isPinnable: Bool
    let availableSize: CGSize?

    func body(content: Content) -> some View {
        content.environment(\.panelAvailableSize, availableSize).environment(\.panelPin, isPinnable ? controls?.pin : nil).environment(\.panelPresentation, controls?.presentation).environment(
            \.dismissPanel, controls?.dismissal)
    }
}

@MainActor @Observable final class PanelContentBox<Content: View> {
    let standing: Content?
    let transition: SurfaceTransitionConfiguration?
    var shown: Content?
    var scope: WindowScope?
    var notch: NotchBehavior?
    var controls: PanelControls.Actions?
    var corners: SurfaceCornerRadii?
    var isPinned = false
    var isWhole = false
    var theme: Theme
    var profile: PanelProfile

    init(content: Content?, theme: Theme, profile: PanelProfile, transition: SurfaceTransitionConfiguration?) {
        (standing, self.theme, self.profile, self.transition) = (content, theme, profile, transition)
    }

    var panelTheme: Theme { scope?.theme ?? theme }

    func chrome(reduceTransparency: Bool) -> (resolved: PanelChromeConfiguration, native: PanelChromeConfiguration?) {
        let theme = panelTheme
        let chrome = profile.chrome.resolved(in: theme)
        return (chrome, chrome.usesNativeGlass(in: theme, reduceTransparency: reduceTransparency) ? chrome : nil)
    }
}

struct PanelRootView<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection

    let box: PanelContentBox<Content>
    let overlays: OverlayController
    let sleepGate: SurfaceSleepGate
    let windowObserver: WindowObserver
    let onChromeChange: @MainActor (PanelChromeConfiguration, _ isNative: Bool) -> Void
    let onDirectionChange: @MainActor () -> Void
    let onEditingRegionChange: @MainActor (CGRect?) -> Void
    var availableSize: CGSize?

    var body: some View {
        let direction = box.scope?.layoutDirection ?? layoutDirection
        let theme = box.panelTheme
        let (chrome, native) = box.chrome(reduceTransparency: reduceTransparency)
        let radii = box.corners?.resolved(in: direction) ?? chrome.resolvedCornerRadii(in: theme, direction: direction)
        let shape = UnevenRoundedRectangle(cornerRadii: radii, style: .continuous)
        let outline = box.corners == nil ? AnyShape(chrome.outline(in: direction)) : AnyShape(shape)
        let isPinnable = box.profile.allowsPinning
        let takesKey = box.profile.keyFocus == .whenShown
        let hosted = WindowRoot(overlays: overlays) { fitted }.frame(maxHeight: box.profile.sizing == .tallest ? .infinity : nil, alignment: .top).modifier(
            EditingRegionReader(report: onEditingRegionChange)
        ).clipShape(chrome.glassStyle == nil ? AnyShape(Rectangle()) : outline)
        let surfaced = hosted.modifier(SurfaceModifier(backing: .chrome(chrome, isNative: native != nil), outline: outline, elevation: nil)).modifier(
            ChromeReader(chrome: chrome, isNative: native != nil, report: onChromeChange))
        let movable = surfaced.contentShape(shape).gesture(WindowDragGesture(), isEnabled: isPinnable).allowsWindowActivationEvents(isPinnable ? true : nil).containerShape(shape)
        let themed = movable.environment(\.containerCornerRadii, radii).motionPolicy(box.profile.motionPolicy).environment(\.theme, theme).environment(\.surfaceGround, .unknown)
        let observed = themed.transformEnvironment(\.appearsActive) { isActive in isActive = isActive || !takesKey }.environment(\.renderActivity, sleepGate.activity).environment(
            \.windowObserver, windowObserver
        ).modifier(WindowActivity(observer: windowObserver))
        observed.modifier(PanelControls(controls: box.controls, isPinnable: isPinnable, availableSize: availableSize)).onChange(of: direction) { onDirectionChange() }.inheritedWindowScope(box.scope)
    }

    private var fitted: some View {
        let fill: CGFloat? = box.isWhole ? .infinity : nil
        return content.fixedSize(horizontal: box.isWhole, vertical: box.isWhole).frame(maxWidth: fill, maxHeight: fill, alignment: .top)
    }

    @ContentBuilder private var content: some View {
        switch box.notch {
        case let behavior?: NotchIsland(behavior: behavior, overlays: overlays, transition: box.transition, content: box.shown ?? box.standing).environment(behavior)
        case nil: box.shown ?? box.standing
        }
    }
}

private struct ChromeReader: ViewModifier {
    private struct Reading: Equatable {
        let chrome: PanelChromeConfiguration
        let isNative: Bool
    }

    @Environment(\.self) private var environment

    let chrome: PanelChromeConfiguration
    let isNative: Bool
    let report: @MainActor (PanelChromeConfiguration, _ isNative: Bool) -> Void

    private var reading: Reading {
        var chrome = chrome
        chrome.tint = isNative ? chrome.tint.map { tint in SwiftUI.Color(tint.resolvedHDR(in: environment)) } : nil
        return Reading(chrome: chrome, isNative: isNative)
    }

    func body(content: Content) -> some View { content.onChange(of: reading, initial: true) { _, next in report(next.chrome, next.isNative) } }
}

private struct EditingRegionReader: ViewModifier {
    let report: @MainActor (CGRect?) -> Void

    func body(content: Content) -> some View {
        content.backgroundPreferenceValue(EditingRegionKey.self) { region in GeometryReader { proxy in Color.clear.onChange(of: region.map { proxy[$0] }, initial: true) { _, frame in report(frame) } }
        }
    }
}

final class RegionHostingView<Content: View>: NSHostingView<Content> {
    var acceptsFirstMouseClick = true
    var hitRegion: (@MainActor (CGPoint, CGRect) -> Bool)?

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool { acceptsFirstMouseClick }

    override func hitTest(_ point: NSPoint) -> NSView? {
        hitRegion?(topLeftPoint(unsafe convert(point, from: superview)), CGRect(origin: .zero, size: bounds.size)) == false ? nil : super.hitTest(point)
    }
}

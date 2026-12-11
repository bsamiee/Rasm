private import AppKit
public import Color
public import Foundation
public import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SelectionStrength: Hashable, Sendable {
    case hover
    case pressed
    case highlight
    case selected
    case danger

    fileprivate var wash: Palette.InteractionWash {
        switch self {
            case .hover: .hover
            case .pressed: .pressed
            case .highlight: .highlight
            case .selected: .selected
            case .danger: .dangerSurface
        }
    }
}

public enum TrackMaterial: String, CaseIterable, Codable, Hashable, Sendable {
    case regular
    case thin
    case ultraThin
    case thick
    case bar

    public var swiftUIMaterial: Material {
        switch self {
            case .regular: .regularMaterial
            case .thin: .thinMaterial
            case .ultraThin: .ultraThinMaterial
            case .thick: .thickMaterial
            case .bar: .bar
        }
    }
}

public enum NotchState: Hashable, Sendable {
    case compact
    case expanded
}

public enum SurfaceInteractivity: Hashable, Sendable {
    case automatic
    case interactive
    case passive

    func isInteractive(in configuration: SurfaceConfiguration, isEnabled: Bool) -> Bool {
        switch (self, isEnabled) {
            case (_, false), (.passive, true): false
            case (.automatic, true): configuration.interactiveGlassByDefault
            case (.interactive, true): true
        }
    }
}

public enum FieldFocusState: Hashable, Sendable {
    case unfocused
    case focused
}

public enum SurfaceTier: Hashable, Sendable {
    case panel
    case clearPanel
    case notchBezel(NotchState)
    case control(interactivity: SurfaceInteractivity = .automatic)
    case field(focus: FieldFocusState = .unfocused)
    case accent(AdaptiveColor? = nil)
    case selection(strength: SelectionStrength)
    case track(TrackMaterial = .regular)
    case opaque(Palette.Role = .surface)
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SurfaceConfiguration: Equatable, Hashable, Sendable {
    public static let `default` = Self()

    public let defaultDensity: Density
    public let usesConcentricCorners: Bool
    public let interactiveGlassByDefault: Bool

    public init(
        defaultDensity: Density = .regular,
        usesConcentricCorners: Bool = true,
        interactiveGlassByDefault: Bool = true,
    ) {
        self.defaultDensity = defaultDensity
        self.usesConcentricCorners = usesConcentricCorners
        self.interactiveGlassByDefault = interactiveGlassByDefault
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class SystemAccentObserver {
    public private(set) var accent: PerceptualColor

    @ObservationIgnored private var observationTask: Task<Void, Never>?

    public init() {
        self.accent = Self.readSystemAccent()
        startObserving()
    }

    isolated deinit {
        observationTask?.cancel()
    }

    public func refresh() {
        let latest = Self.readSystemAccent()
        if latest != accent { accent = latest }
    }

    private func startObserving() {
        let names = [NSApplication.didBecomeActiveNotification, NSColor.systemColorsDidChangeNotification]
        observationTask = Task { [weak self] in
            await withDiscardingTaskGroup { group in
                for name in names {
                    group.addTask { [weak self] in
                        for await _ in NotificationCenter.default.notifications(named: name) {
                            await self?.refresh()
                        }
                    }
                }
            }
        }
    }

    private static func readSystemAccent() -> PerceptualColor {
        let cg = NSColor.controlAccentColor.cgColor
        return PerceptualColor(cgColor: cg) ?? SchemeSeeds().accent
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SurfaceTierModifier<Outline: Shape>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    let tier: SurfaceTier
    let outline: Outline

    func body(content: Content) -> some View {
        let spec: (glass: Glass, backing: AnyShapeStyle?, focusWidth: CGFloat, borderRole: Palette.Role?) =
            switch tier {
                case .panel:
                    (.regular, nil, 0.0, nil)
                case .clearPanel:
                    (.clear, AnyShapeStyle(theme.colors.scrim), 0.0, nil)
                case .notchBezel(.compact):
                    (.identity, AnyShapeStyle(SwiftUI.Color.black), 0.0, nil)
                case .notchBezel(.expanded):
                    (
                        .clear.tint(SwiftUI.Color.black.opacity(0.65)),
                        AnyShapeStyle(
                            LinearGradient(
                                stops: [
                                    .init(color: .black.opacity(0.85), location: 0.0),
                                    .init(color: .black.opacity(0.60), location: 0.45),
                                    .init(color: .black.opacity(0.35), location: 0.8),
                                    .init(color: .clear, location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom,
                            )
                        ),
                        0.0,
                        nil,
                    )
                case .control(let interactivity):
                    (.regular.interactive(interactivity.isInteractive(in: theme.surface, isEnabled: isEnabled)), nil, 0.0, nil)
                case .field(let focus):
                    (
                        .regular.interactive(SurfaceInteractivity.automatic.isInteractive(in: theme.surface, isEnabled: isEnabled)),
                        nil,
                        focus == .focused ? 2.0 : 0.0,
                        nil,
                    )
                case .accent(let tint):
                    (.clear.tint((tint ?? theme.colors.accent).color(for: colorScheme, contrast: contrast).swiftUIColor), nil, 0.0, nil)
                case .selection(let strength):
                    (.identity, AnyShapeStyle(theme.colors[strength.wash]), 0.0, .borderSubtle)
                case .track(let material):
                    (.identity, AnyShapeStyle(material.swiftUIMaterial), 0.0, nil)
                case .opaque(let role):
                    (.identity, AnyShapeStyle(theme.colors[role]), 0.0, .border)
            }

        content
            .background {
                if let backing = spec.backing {
                    outline.fill(backing)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .overlay {
                if spec.focusWidth > 0 {
                    outline.stroke(theme.colors.accent, lineWidth: spec.focusWidth)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .hairlineBorder(
                theme.colors[spec.borderRole ?? .borderSubtle],
                in: outline,
                widthMultiplier: spec.borderRole == nil ? 0.0 : 1.0,
            )
            .glassEffect(spec.glass, in: outline)
            .contentShape([.interaction, .focusEffect], outline)
    }
}

public struct PanelSections<Primary: View, Results: View>: View {
    private let containerSpacing: CGFloat
    private let sectionSpacing: CGFloat
    private let primary: Primary
    private let results: Results
    private let showsResults: Bool

    public init(
        containerSpacing: CGFloat = 12.0,
        sectionSpacing: CGFloat = 8.0,
        showsResults: Bool = true,
        @ContentBuilder primary: () -> Primary,
        @ContentBuilder results: () -> Results,
    ) {
        self.containerSpacing = containerSpacing
        self.sectionSpacing = sectionSpacing
        self.showsResults = showsResults
        self.primary = primary()
        self.results = results()
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            GlassEffectContainer(spacing: containerSpacing) {
                primary
            }
            if showsResults {
                GlassEffectContainer(spacing: containerSpacing) {
                    results
                }
            }
        }
    }
}

extension View {
    public func surface(_ tier: SurfaceTier, in outline: some Shape = ConcentricRectangle()) -> some View {
        modifier(SurfaceTierModifier(tier: tier, outline: outline))
    }
}

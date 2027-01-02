internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct OutlinedFigures: PreferenceKey {
    static let defaultValue: [LayerFigure] = []

    static func reduce(value: inout [LayerFigure], nextValue: () -> [LayerFigure]) { value += nextValue() }
}

private struct OutlinedControl: ViewModifier {
    @Environment(\.outlinedSpace) private var space

    let corners: LayerCorners
    let isIncluded: Bool

    @State private var frame: CGRect?

    func body(content: Content) -> some View {
        content.onGeometryChange(for: CGRect?.self) { [space] proxy in
            space.map { proxy.frame(in: .named($0)) }
        } action: {
            frame = $0
        }.preference(key: OutlinedFigures.self, value: isIncluded ? frame.map { [.rounded(corners, within: $0)] } ?? [] : [])
    }
}

private struct ControlsOverEffect<Controls: View>: ViewModifier {
    let alignment: Alignment
    let drivers: EffectDriver
    let isEnabled: Bool
    let controls: Controls
    let effect: ([LayerFigure]) -> EffectChain

    @State private var space = UUID()
    @State private var figures: [LayerFigure] = []

    func body(content: Content) -> some View {
        content.surfaceEffect(effect(figures), drivers: drivers, isEnabled: isEnabled && !figures.isEmpty).overlay(alignment: alignment) { controls.environment(\.outlinedSpace, space) }
            .coordinateSpace(.named(space)).onPreferenceChange(OutlinedFigures.self) { next in figures = next }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry fileprivate var outlinedSpace: UUID? }

extension View {
    public func outlined(_ corners: LayerCorners = .theme, isIncluded: Bool = true) -> some View { modifier(OutlinedControl(corners: corners, isIncluded: isIncluded)) }

    public func surfaceEffect(
        under alignment: Alignment = .center, drivers: EffectDriver = [], isEnabled: Bool = true, @ContentBuilder controls: () -> some View,
        @EffectChain effect: @escaping ([LayerFigure]) -> EffectChain
    ) -> some View { modifier(ControlsOverEffect(alignment: alignment, drivers: drivers, isEnabled: isEnabled, controls: controls(), effect: effect)) }
}

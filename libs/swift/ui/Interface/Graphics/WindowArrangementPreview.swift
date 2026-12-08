public import CoreGraphics
import Foundation
import Host
public import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct WindowArrangementPreview<WindowID: Hashable>: View {
    // --- [COORDINATES]

    public enum VerticalAxis: Sendable {
        case down
        case up
    }

    private struct Footprint: Identifiable {
        let id: WindowID
        let number: Int
        let frame: CGRect
    }

    private let aspectRatio: CGFloat
    private let footprints: [Footprint]
    private let label: Text

    public init?(
        frames: OrderedDictionary<WindowID, CGRect>,
        in bounds: CGRect,
        verticalAxis: VerticalAxis,
        label: Text,
    ) {
        let bounds = bounds.standardized
        guard DesktopGeometry.isUsable(bounds) else { return nil }
        let aspectRatio = bounds.width / bounds.height
        guard aspectRatio.isFinite, aspectRatio > 0 else { return nil }
        self.aspectRatio = aspectRatio
        self.label = label
        footprints = frames.elements.enumerated().compactMap { index, entry -> Footprint? in
            guard DesktopGeometry.isUsable(entry.value) else { return nil }
            let visible = entry.value.intersection(bounds)
            guard DesktopGeometry.isUsable(visible) else { return nil }
            let top = verticalAxis == .down ? visible.minY - bounds.minY : bounds.maxY - visible.maxY
            let frame = CGRect(
                x: (visible.minX - bounds.minX) / bounds.width,
                y: top / bounds.height,
                width: visible.width / bounds.width,
                height: visible.height / bounds.height,
            )
            guard DesktopGeometry.isUsable(frame) else { return nil }
            return Footprint(id: entry.key, number: index + 1, frame: frame)
        }
    }

    // --- [PRESENTATION]

    @Environment(\.self) private var environment

    public var body: some View {
        let theme = environment.interfaceTheme
        let palette = theme.colors
        let canvas = Color(palette.opaque(palette.canvas, in: environment))
        let border = palette.foreground(palette.border, on: canvas, in: environment, for: .graphic)
        let material = Material.regular
        let opaqueFill = InterfaceMaterial.control(material: material).opaqueFill(in: environment)
        let fill = opaqueFill.map(AnyShapeStyle.init) ?? AnyShapeStyle(material)
        let outline = palette.foreground(palette.accent, on: opaqueFill ?? canvas, in: environment, for: .graphic)
        let lineWidth = theme.metrics.borderWidth(in: environment)
        let shape = theme.metrics.surfaceShape
        return Rectangle()
            .fill(canvas)
            .overlay {
                GeometryReader { geometry in
                    let transform = CGAffineTransform(scaleX: geometry.size.width, y: geometry.size.height)
                    ForEach(footprints) { footprint in
                        let frame = footprint.frame.applying(transform)
                        shape
                            .fill(fill)
                            .stroke(outline, lineWidth: lineWidth * 2)
                            .clipShape(shape)
                            .frame(width: frame.width, height: frame.height)
                            .position(x: frame.midX, y: frame.midY)
                    }
                }
                .environment(\.layoutDirection, .leftToRight)
                .layoutDirectionBehavior(.fixed)
                .clipped()
            }
            .overlay { Rectangle().strokeBorder(border, lineWidth: lineWidth) }
            .aspectRatio(aspectRatio, contentMode: .fit)
            .allowsHitTesting(false)
            .motionPreference(.system)
            .accessibilityRepresentation { accessibilityLayout }
    }

    // --- [ACCESSIBILITY]

    private var accessibilityLayout: some View {
        let percent: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0...2))
        return VStack {
            if footprints.isEmpty { Text("No windows", bundle: .module, comment: "Empty window arrangement preview.") }
            ForEach(footprints) { footprint in
                let frame = footprint.frame
                Text("Window \(footprint.number)", bundle: .module, comment: "Window number in an arrangement preview.")
                    .accessibilityValue(
                        Text(
                            "\(Double(frame.width), format: percent) wide, \(Double(frame.height), format: percent) high, \(Double(frame.minX), format: percent) from left, \(Double(frame.minY), format: percent) from top",
                            bundle: .module,
                            comment: "Window width, height, left offset, and top offset as percentages of the preview area.",
                        )
                    )
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

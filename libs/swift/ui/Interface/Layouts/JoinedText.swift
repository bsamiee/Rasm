internal import Algorithms
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct JoinedText: View {
    private struct Separator: TextAttribute {}

    private struct Renderer: TextRenderer {
        func draw(layout: Text.Layout, in context: inout GraphicsContext) { layout.forEach { line in line.trimming { run in run[Separator.self] != nil }.forEach { run in context.draw(run) } } }
    }

    private let text: Text

    public init(_ parts: some Collection<Text>, separator: String = "\u{00A0}· ") {
        let mark = Text(verbatim: separator).customAttribute(Separator())
        text = parts.dropFirst().reduce(parts.first ?? Text(verbatim: "")) { joined, part in Text("\(joined)\(mark)\(part)") }
    }

    public var body: some View { text.textRenderer(Renderer()) }
}

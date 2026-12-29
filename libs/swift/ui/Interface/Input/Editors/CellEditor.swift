internal import Algorithms
internal import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CellEditor: View {
    public struct Mark: Equatable, Sendable {
        public var name: String?
        public var isFilled: Bool

        public init(_ name: String? = nil, isFilled: Bool = false) { (self.name, self.isFilled) = (name, isFilled) }
    }

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.focusRingWidth) private var focusRingWidth
    @FocusState private var isFocused: Bool
    @State private var size: CGSize = .zero
    @State private var stroke: [Int] = []
    @State private var cursor = 0
    private let title: Text
    private let columns: Int
    private let marks: [Mark]
    private let side: CGFloat?
    private let paint: (([Int]) -> Void)?
    private let onEditingChanged: (Bool) -> Void

    public init(_ title: Text, columns: Int, marks: [Mark], side: CGFloat? = nil, onEditingChanged: @escaping (Bool) -> Void = { _ in }, paint: ((_ cells: [Int]) -> Void)? = nil) {
        (self.title, self.columns, self.marks, self.side) = (title, max(1, columns), marks, side)
        (self.onEditingChanged, self.paint) = (onEditingChanged, paint)
    }

    private var rows: Int { max(1, (marks.count + columns - 1) / columns) }
    private var isEditable: Bool { isEnabled && paint != nil && !marks.isEmpty }
    private var held: Int? { marks.indices.last.map { last in min(cursor, last) } }

    public var body: some View {
        let focus = isFocused ? held : nil
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            title.font(theme.typography.callout).foregroundStyle(.theme(isEnabled ? .primary : .disabled)).accessibilityHidden(true)
            Canvas { context, size in draw(in: context, size: size, around: focus) }.aspectRatio(CGFloat(columns) / CGFloat(rows), contentMode: .fit).frame(
                maxWidth: CGFloat(columns) * (side ?? theme.spacing.lg)
            ).contentShape([.interaction, .focusEffect], .rect).onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }.pointerDrag(
                Drag.Configuration(minimumDistance: 0), isEnabled: isEditable, onTransition: drag
            ).focusable(isEditable).focused($isFocused).onRovingMoveCommand(perform: move).onKeyPress(keys: [.space, .return]) { _ in
                held.map(press)
                return .handled
            }.accessibilityElement(children: .contain).accessibilityLabel(title).accessibilityChildren {
                ForEach(marks.enumerated(), id: \.offset) { cell, mark in
                    Button {
                        press(cell)
                    } label: {
                        Text("Row \(cell / columns + 1), column \(cell % columns + 1)", bundle: .module)
                    }.accessibilityValue(Text(verbatim: mark.name ?? "")).accessibilityAddTraits(mark.isFilled ? .isSelected : []).disabled(!isEditable)
                }
            }
        }
    }

    // --- [EDITING]

    private func press(_ cell: Int) {
        paint?([cell].filter(marks.indices.contains))
        onEditingChanged(false)
    }

    private func draw(_ cells: [Int]) {
        stroke += cells
        paint?(stroke.filter(marks.indices.contains))
    }

    private func drag(_ transition: Drag.Transition) {
        switch (transition.phase, transition.sample.map { sample in cell(at: sample.location) }) {
        case (.active, let cell?):
            cursor = cell
            switch stroke.last {
            case nil:
                onEditingChanged(true)
                draw([cell])
            case let last? where last != cell: draw(crossed(from: last, to: cell))
            case .some: ()
            }
        case (.ended, _), (.cancelled, _):
            stroke = []
            onEditingChanged(false)
        case (.idle, _), (.pending, _), (.active, nil): ()
        }
    }

    private func move(_ delta: RovingDelta) -> Bool {
        cursor = RovingFocus.step2D(in: marks.indices.chunks(ofCount: columns).map(Array.init), current: held, delta: delta, layoutDirection: layoutDirection) ?? cursor
        return true
    }

    private func cell(at place: CGPoint) -> Int {
        let across = Int((place.x / max(size.width, 1) * CGFloat(columns)).rounded(.down))
        let down = Int((place.y / max(size.height, 1) * CGFloat(rows)).rounded(.down))
        return min(max(down, 0), rows - 1) * columns + min(max(across, 0), columns - 1)
    }

    private func crossed(from start: Int, to end: Int) -> [Int] {
        let (first, last) = (start.quotientAndRemainder(dividingBy: columns), end.quotientAndRemainder(dividingBy: columns))
        let (down, across) = (last.quotient - first.quotient, last.remainder - first.remainder)
        let steps = max(abs(down), abs(across), 1)
        return (1...steps).map { step in
            let share = Double(step) / Double(steps)
            let row = first.quotient + Int((share * Double(down)).rounded())
            return row * columns + first.remainder + Int((share * Double(across)).rounded())
        }
    }

    // --- [DRAWING]

    private func draw(in context: GraphicsContext, size: CGSize, around focus: Int?) {
        let cell = CGSize(width: size.width / CGFloat(columns), height: size.height / CGFloat(rows))
        func frame(_ index: Int) -> CGRect { CGRect(origin: CGPoint(x: CGFloat(index % columns) * cell.width, y: CGFloat(index / columns) * cell.height), size: cell) }
        let filled = marks.indices.filter { index in marks[index].isFilled }.map(frame)
        context.fill(Path { path in path.addRects(filled) }, with: .style(.theme(isEnabled ? .accent : .disabled)))
        let named = Set(marks.compactMap(\.name))
        let texts = Dictionary(
            uniqueKeysWithValues: named.compactMap { name -> (String, GraphicsContext.ResolvedText)? in
                let text = context.resolve(Text(verbatim: name).font(theme.typography.caption).foregroundStyle(.theme(isEnabled ? .primary : .disabled)))
                let measured = text.measure(in: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
                return measured.width <= cell.width && measured.height <= cell.height ? (name, text) : nil
            })
        marks.indices.forEach { index in
            let text = marks[index].name.flatMap { name in texts[name] }
            text.map { text in context.draw(text, at: CGPoint(x: frame(index).midX, y: frame(index).midY)) }
        }
        let lines = Path { path in
            (0...columns).forEach { column in path.addLines([CGPoint(x: CGFloat(column) * cell.width, y: 0), CGPoint(x: CGFloat(column) * cell.width, y: size.height)]) }
            (0...rows).forEach { row in path.addLines([CGPoint(x: 0, y: CGFloat(row) * cell.height), CGPoint(x: size.width, y: CGFloat(row) * cell.height)]) }
        }
        context.stroke(lines, with: .style(.theme(.controlBorder)), lineWidth: hairline)
        focus.map { cell in context.stroke(Path(frame(cell)), with: .style(.theme(.borderFocused)), lineWidth: focusRingWidth) }
    }
}

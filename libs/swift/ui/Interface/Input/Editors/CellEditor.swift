private import CasePathsCore
internal import Color
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CellEditor: View {
    public struct Mark: Equatable, Sendable {
        public var name: String?
        public var isFilled: Bool

        public init(_ name: String? = nil, isFilled: Bool = false) { (self.name, self.isFilled) = (name, isFilled) }
    }

    private struct Stroke {
        let paint: ([Int]) -> Void
        let onEditingChanged: (Bool) -> Void
        var place: Int?
        var cells: [Int] = []
    }

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.focusRingWidth) private var focusRingWidth
    @Environment(\.resolvedFocusModality) private var focusModality

    @FocusState private var isFocused: Bool

    @State private var size: CGSize = .zero
    @State private var stroke: Stroke?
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

    public var body: some View {
        let focus = isFocused && focusModality != .pointer ? held : nil
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            title.font(theme.typography.callout).foregroundStyle(.theme(isEnabled ? .primary : .disabled)).accessibilityHidden(true)
            Canvas { context, size in draw(in: context, size: size, around: focus) }.aspectRatio(CGFloat(columns) / CGFloat(rows), contentMode: .fit).frame(
                maxWidth: CGFloat(columns) * (side ?? theme.spacing.lg)
            ).contentShape([.interaction, .focusEffect], .rect).onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }.pointerDrag(
                Drag.Configuration(minimumDistance: 0), isEnabled: isEditable, shouldBegin: { contact in marks.indices.contains(place(at: contact.start)) }, onTransition: drag
            ).onDisappear(perform: end).id([columns, marks.count]).onChange(of: isEditable, end).focusable(isEditable, interactions: .edit).focused($isFocused).onRovingMoveCommand(perform: move)
                .onFieldKey([.space, .return]) { key in key.heldModifiers.isEmpty && (key.phase == .repeat || held.map(press) != nil) }.accessibilityElement(children: .contain).accessibilityLabel(
                    title
                ).accessibilityChildren {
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

    private var rows: Int { max(1, 1 + (marks.count - 1) / columns) }
    private var isEditable: Bool { isEnabled && paint != nil && !marks.isEmpty }
    private var held: Int? { marks.indices.last.map { last in min(cursor, last) } }

    private func shownColumn(_ column: Int) -> Int { layoutDirection == .rightToLeft ? columns - 1 - column : column }

    // --- [EDITING]

    private enum Effect {
        case begin(Int)
        case extend(Int)
        case end
    }

    private func press(_ cell: Int) { apply([.end, .begin(cell), .end]) }

    private func apply(_ effects: [Effect]) {
        effects.forEach { effect in
            switch effect {
            case .begin(let cell):
                stroke = isEditable && marks.indices.contains(cell) ? paint.map { Stroke(paint: $0, onEditingChanged: onEditingChanged) } : nil
                stroke?.onEditingChanged(true)
                extend(to: cell)
            case .extend(let cell): extend(to: cell)
            case .end: end()
            }
        }
    }

    private func extend(to place: Int) {
        let path = stroke?.place.map { start in crossed(from: start, to: place) } ?? [place]
        let last = stroke?.cells.last
        let painted = path.filter(marks.indices.contains).drop { $0 == last }
        switch (stroke, painted.last) {
        case (var current?, let cell?):
            current.place = place
            current.cells.append(contentsOf: painted)
            (stroke, cursor) = (current, cell)
            current.paint(current.cells)
        case (.some, nil), (nil, _): stroke?.place = place
        }
    }

    private func end() { stroke.take()?.onEditingChanged(false) }

    private func drag(_ transition: Drag.Transition) {
        let effects: [Effect]
        switch (transition.phase, transition.sample) {
        case (.active, let sample?):
            let cell = place(at: sample.location)
            let start = stroke == nil ? place(at: sample.startLocation) : nil
            effects = (start.map { [.begin($0)] } ?? []) + ((start ?? stroke?.place) == cell ? [] : [.extend(cell)])
        case (.ended, let sample?) where stroke != nil: effects = [.extend(place(at: sample.location)), .end]
        case (.ended, _), (.cancelled, _): effects = [.end]
        case (.idle, _), (.pending, _), (.active, nil): effects = []
        }
        apply(effects)
    }

    private func move(_ delta: RovingDelta) -> Bool {
        cursor = RovingFocus.step2D(in: marks.indices, columns: columns, current: held, delta: delta) ?? cursor
        return true
    }

    private func place(at point: CGPoint) -> Int {
        let across = Int((point.x / max(size.width, 1) * CGFloat(columns)).rounded(.down))
        let down = Int((point.y / max(size.height, 1) * CGFloat(rows)).rounded(.down))
        return min(max(down, 0), rows - 1) * columns + shownColumn(min(max(across, 0), columns - 1))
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
        func frame(_ index: Int) -> CGRect { CGRect(origin: CGPoint(x: CGFloat(shownColumn(index % columns)) * cell.width, y: CGFloat(index / columns) * cell.height), size: cell) }
        let filled = marks.indices.filter { index in marks[index].isFilled }.map(frame)
        let (fill, ink, filledInk): (SolvedColorScheme.Role, SolvedColorScheme.Role, SolvedColorScheme.Role) = isEnabled ? (.accent, .primary, .accentForeground) : (.disabled, .disabled, .canvas)
        context.fill(Path { path in path.addRects(filled) }, with: .style(.theme(fill)))
        let named = Set(marks.compactMap(\.name))
        let texts = Dictionary(
            uniqueKeysWithValues: named.compactMap { name -> (String, GraphicsContext.ResolvedText)? in
                let text = context.resolve(Text(verbatim: name).font(theme.typography.caption))
                let measured = text.measure(in: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
                return measured.width <= cell.width && measured.height <= cell.height ? (name, text) : nil
            })
        marks.enumerated().compactMap { index, mark in mark.name.flatMap { texts[$0] }.map { (index, mark, $0) } }.forEach { index, mark, label in
            let rect = frame(index)
            var text = label
            text.shading = .style(mark.isFilled ? filledInk : ink)
            context.draw(text, at: CGPoint(x: rect.midX, y: rect.midY))
        }
        let lines = Path { path in
            (0...columns).forEach { column in path.addLines([CGPoint(x: CGFloat(column) * cell.width, y: 0), CGPoint(x: CGFloat(column) * cell.width, y: size.height)]) }
            (0...rows).forEach { row in path.addLines([CGPoint(x: 0, y: CGFloat(row) * cell.height), CGPoint(x: size.width, y: CGFloat(row) * cell.height)]) }
        }
        context.stroke(lines, with: .style(.theme(.controlBorder)), lineWidth: hairline)
        context.stroke(focus.map { Path(frame($0)) } ?? Path(), with: .style(.theme(.borderFocused)), lineWidth: focusRingWidth)
    }
}

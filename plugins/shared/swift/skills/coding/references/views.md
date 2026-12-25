# [VIEWS]

SwiftUI views on macOS: text fields and drafts, keys, identity, tasks, lazy containers, scrolling, reduced motion, and AppKit animations and alerts beside them.

## [01]-[FIELDS_AND_KEYS]

Fields over a value hold a draft while a person types, and commit it on Return or once focus leaves:

```swift
struct AmountField: View {
    let value: Double
    let commit: (Double) -> Void
    let step: (Double) -> Void
    @State private var draft: String?
    @FocusState private var isFocused: Bool
    private var shown: String { value.formatted() }

    var body: some View {
        TextField("Amount", text: Binding(get: { draft ?? shown }, set: { draft = $0 == shown ? nil : $0 }))
            .focused($isFocused)
            .onSubmit(accept)
            .onChange(of: isFocused) { isFocused ? () : accept() }
            .onChange(of: value) { draft = nil }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                let isComposing = NSTextInputContext.current?.client.hasMarkedText() == true
                switch isComposing || !press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) {
                case true: return .ignored
                case false:
                    step(press.key == .upArrow ? 1 : -1)
                    return .handled
                }
            }
    }

    private func accept() {
        switch draft.map({ text in Result { try Double(text, format: .number) } }) {
        case .success(let amount)?: commit(amount)
        case .failure?, nil: ()
        }
        draft = nil
    }
}
```

- Text equal to what was shown is no edit, as `formatted()` rounds and committing it replaces the exact value
- New values drop the draft, as losing focus otherwise writes an old draft over a newer value with no key pressed
- `onKeyPress` runs ahead of the input method, so handlers for Return, Escape, and arrows answer `.ignored` while `hasMarkedText()` holds
- Arrow keys arrive with `.numericPad` in `modifiers`, so compare the 4 modifiers a handler means, as `modifiers.isEmpty` is `false` for each arrow
- Backspace arrives as U+007F and `KeyEquivalent.delete` is U+0008, so take `onDeleteCommand` or `KeyEquivalent("\u{7F}")`
- Default phases include `.repeat`, so handlers that toggle or remove state `phases: .down`
- Handlers on a container see keys typed in a field inside it, so state changes only where the answer is `.handled`
- `onChange(of: code)` reports each complete code, where `onChange(of: code.count == length)` misses one complete code replacing another
- Lists opened over a value start their highlight at the selection, as Return with a highlight on the first row changes a value nobody touched

## [02]-[IDENTITY_AND_CONTENT]

- `ForEach(values, id: \.self)` over 2 equal values gives 2 views one identity with undefined results, so remove duplicates first
- Pickers show an empty label for a selection no row is tagged with, so derive rows from every case the value can hold
- `List` with `contextMenu(forSelectionType:menu:primaryAction:)` selects on a click on macOS and runs `primaryAction` on a double click
- `AnyLayout` keeps child state and builds every child, so long content takes a `switch` over lazy stacks, which drops that state on a change
- `.task` and the state it writes cost each instance a task and a second update, so a view of its own holds both for the sources that load
- Defaults from the theme are optional parameters resolved in `body`, as a default argument is evaluated by a caller with no `@Environment`

## [03]-[SCROLLING]

Views following their end stop once the visible end moves up, and follow again once it reaches the last line:

```swift
struct Transcript: View {
    let lines: [Line]
    @State private var follows = true
    @State private var position = ScrollPosition(edge: .bottom)

    var body: some View {
        ScrollView { LazyVStack(alignment: .leading) { ForEach(lines) { Text($0.text) } } }
            .scrollPosition($position)
            .onChange(of: lines.last?.id) { follows ? position.scrollTo(edge: .bottom) : () }
            .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { old, new in
                let isAtEnd = new.visibleRect.maxY >= new.contentSize.height - 1
                follows = isAtEnd || follows && new.visibleRect.maxY >= old.visibleRect.maxY
            }
    }
}
```

- New lines grow the content and leave the visible end in place, so geometry tells them from a scroll up
- `ScrollPosition.isPositionedByUser` has no documented reset at the end, and a position by ID can leave it `false` through a scroll by hand
- `scrollTo` during phase `.interacting` or `.decelerating` takes the content from under the hand, so other jumps wait for `.idle`

## [04]-[MOTION_AND_ALERTS]

- Under `accessibilityReduceMotion` a fade replaces a stated transition alone (`stated.map { reducesMotion ? .opacity : $0 } ?? .identity`)
- Endless motion stands still under the setting, so `keyframeAnimator(initialValue:repeating:content:keyframes:)` takes `repeating: !reducesMotion`
- Setting a property through `animator()` at `duration` 0 stops its AppKit animation, as any other duration gives that animation a new target
- `NSAlert.runModal()` blocks every window and ignores cancellation, so background work awaits a window for `beginSheetModal(for:)`

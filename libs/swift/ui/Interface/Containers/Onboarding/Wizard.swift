import CoreFoundation
public import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct Wizard<StepID: Hashable, Step, Page: View>: View {
    // --- [CONTENT]

    private let steps: OrderedDictionary<StepID, Step>
    private let validatedSteps: Set<StepID>
    private let title: KeyPath<Step, String>
    private let back: Text
    private let advance: Text
    private let finish: Text
    private let cancel: Text
    private let advanceShortcut: KeyboardShortcut?
    private let cancelShortcut: KeyboardShortcut?
    private let onCancel: () -> Void
    private let onFinish: () -> Void
    private let page: (StepID, Step) -> Page

    @Binding private var current: StepID?
    @Environment(\.interfaceTheme) private var theme
    @ScaledMetric(relativeTo: .body) private var sidebarWidth: CGFloat = 180
    @State private var railPosition: StepID?

    public init(
        _ steps: OrderedDictionary<StepID, Step>,
        current: Binding<StepID?>,
        validatedSteps: Set<StepID>,
        title: KeyPath<Step, String>,
        back: Text,
        advance: Text,
        finish: Text,
        cancel: Text,
        advanceShortcut: KeyboardShortcut? = .defaultAction,
        cancelShortcut: KeyboardShortcut? = .cancelAction,
        onCancel: @escaping () -> Void,
        onFinish: @escaping () -> Void,
        @ViewBuilder page: @escaping (StepID, Step) -> Page,
    ) {
        self.steps = steps
        _current = current
        self.validatedSteps = validatedSteps
        self.title = title
        self.back = back
        self.advance = advance
        self.finish = finish
        self.cancel = cancel
        self.advanceShortcut = advanceShortcut
        self.cancelShortcut = cancelShortcut
        self.onCancel = onCancel
        self.onFinish = onFinish
        self.page = page
    }

    // --- [LAYOUT]

    public var body: some View {
        let selected = selection(for: current)
        VStack(spacing: 0) {
            if let selected {
                let step = steps.values[selected.index]
                GeometryReader { bounds in
                    let compact = bounds.size.width < sidebarWidth * 3
                    let layout = compact ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
                    layout {
                        stepList(selected: selected, compact: compact)
                            .frame(width: compact ? nil : sidebarWidth)
                            .fixedSize(horizontal: false, vertical: compact)
                        Divider().accessibilityHidden(true)
                        WizardPageViewport(content: page(selected.id, step))
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(Text(step[keyPath: title]))
                            .id(selected.id)
                    }
                }
            }
            actionBar(selected: selected)
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
    }

    // --- [STEPS]

    private enum StepProgress: Equatable {
        case complete
        case current
        case upcoming

        var presentation: (symbol: String, value: Text) {
            switch self {
                case .complete: ("checkmark", Text("Complete", bundle: .module))
                case .current: ("circle.inset.filled", Text("Current", bundle: .module))
                case .upcoming: ("circle", Text("Upcoming", bundle: .module))
            }
        }
    }

    private func stepList(selected: Selection, compact: Bool) -> some View {
        let spacing = theme.metrics.itemSpacing
        let layout = compact ? AnyLayout(HStackLayout(spacing: spacing)) : AnyLayout(VStackLayout(alignment: .leading, spacing: spacing))
        return ScrollView(compact ? .horizontal : .vertical) {
            layout {
                ForEach(steps.elements.enumerated(), id: \.element.key) { index, step in
                    let progress: StepProgress =
                        switch index {
                            case ..<selected.index: .complete
                            case selected.index: .current
                            default: .upcoming
                        }
                    let presentation = progress.presentation
                    let label = Label {
                        Text(step.value[keyPath: title])
                            .lineLimit(compact ? 1 : nil)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: presentation.symbol).accessibilityHidden(true)
                    }
                    .frame(maxWidth: compact ? nil : .infinity, alignment: .leading)

                    if progress == .complete {
                        Button {
                            if selection(for: current) == selected { current = step.key }
                        } label: {
                            label.contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(presentation.value)
                    } else {
                        label
                            .foregroundStyle(progress == .current ? .primary : .secondary)
                            .accessibilityElement(children: .combine)
                            .accessibilityValue(presentation.value)
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.all, theme.metrics.contentPadding)
        }
        .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
        .scrollPosition(id: $railPosition)
        .onChange(of: selected.id, initial: true) { railPosition = selected.id }
        .onChange(of: compact) { railPosition = selected.id }
        .background(.bar)
    }

    // --- [ROUTE]

    private struct Selection: Equatable {
        let index: Int
        let id: StepID
    }

    private func selection(for id: StepID?) -> Selection? {
        let ids = steps.keys
        guard let requested = id.flatMap(steps.index(forKey:)) ?? ids.indices.first else { return nil }
        let index = ids[..<requested].firstIndex { !validatedSteps.contains($0) } ?? requested
        return Selection(index: index, id: ids[index])
    }

    // --- [ACTIONS]

    private func actionBar(selected: Selection?) -> some View {
        let ids = steps.keys
        let previous: StepID? = selected.flatMap { step in step.index > ids.startIndex ? ids[ids.index(before: step.index)] : nil }
        let isLast = selected.map { step in step.index == ids.indices.last } ?? false
        let allowsAdvance = selected.map { step in validatedSteps.contains(step.id) } ?? false

        return AdaptiveRowLayout {
            Button(role: .cancel, action: onCancel) {
                cancel.lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            }
            .keyboardShortcut(cancelShortcut)
            AdaptiveRowLayout {
                Button {
                    if let previous, selection(for: current) == selected {
                        current = previous
                    }
                } label: {
                    back.lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                }
                .disabled(previous == nil)
                Button {
                    let requested = current
                    guard let selected, allowsAdvance, selection(for: requested) == selected else { return }
                    if isLast {
                        if requested != selected.id { current = selected.id }
                        onFinish()
                    } else {
                        current = ids[ids.index(after: selected.index)]
                    }
                } label: {
                    (isLast ? finish : advance).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(advanceShortcut)
                .disabled(!allowsAdvance)
            }
        }
        .padding(.all, theme.metrics.contentPadding)
        .background(.bar)
    }
}

private struct WizardPageViewport<Content: View>: View {
    let content: Content

    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                WizardPageLayout(viewport: bounds.size) {
                    content.frame(maxWidth: .infinity)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

private struct WizardPageLayout: Layout {
    let viewport: CGSize

    func sizeThatFits(proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        guard let page = subviews.first else { return viewport }
        let content = page.sizeThatFits(ProposedViewSize(viewport))
        return CGSize(width: viewport.width, height: max(content.height, viewport.height))
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        guard let page = subviews.first else { return }
        page.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(viewport))
    }
}

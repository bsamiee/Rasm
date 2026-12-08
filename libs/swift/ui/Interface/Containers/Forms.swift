import Algorithms
public import CoreFoundation
public import OrderedCollections
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct FormValidation<Values, FieldID: Hashable & Sendable, Issue>: Sendable {
    // --- [RULES]

    public typealias Rule = (field: FieldID, issue: @Sendable (Values) -> Issue?)

    private let rules: OrderedDictionary<FieldID, [@Sendable (Values) -> Issue?]>

    public init(_ rules: [Rule]) {
        self.rules = rules.reduce(into: [:]) { grouped, rule in
            grouped[rule.field, default: []].append(rule.issue)
        }
    }

    // --- [INTERACTION]

    public private(set) var touched: Set<FieldID> = []
    public private(set) var hasSubmitted = false

    public mutating func touch(_ field: FieldID) {
        touched.insert(field)
    }

    public mutating func submit(_ values: Values) -> OrderedDictionary<FieldID, Issue> {
        hasSubmitted = true
        return issues(in: values)
    }

    // --- [ISSUES]

    public func issues(in values: Values) -> OrderedDictionary<FieldID, Issue> {
        issues(in: values, including: { _ in true })
    }

    public func visibleIssues(in values: Values) -> OrderedDictionary<FieldID, Issue> {
        if hasSubmitted { return issues(in: values) }
        guard !touched.isEmpty else { return [:] }
        return issues(in: values, including: touched.contains)
    }

    private func issues(in values: Values, including includes: (FieldID) -> Bool) -> OrderedDictionary<FieldID, Issue> {
        rules.elements.reduce(into: [:]) { issues, field in
            if includes(field.key), let issue = field.value.firstNonNil({ validate in validate(values) }) {
                issues.updateValue(issue, forKey: field.key)
            }
        }
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct ReadableFormStyle: FormStyle {
    private let contentWidth: CGFloat?

    public init(contentWidth: CGFloat) {
        self.contentWidth = contentWidth.isFinite && contentWidth > 0 ? contentWidth : nil
    }

    public func makeBody(configuration: Configuration) -> some View {
        ReadableFormContent(contentWidth: contentWidth, content: configuration.content)
    }
}

private struct ReadableFormContent<Content: View>: View {
    let contentWidth: CGFloat?
    let content: Content
    @State private var viewport: CGFloat = 0

    var body: some View {
        let gutters = contentWidth.map { max(0, (viewport - $0) / 2) }
        return Form { content }
            .formStyle(.grouped)
            .contentMargins(.horizontal, gutters, for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.size.width
            } action: { width in
                viewport = width
            }
    }
}

public struct AdaptiveLabeledContentStyle: LabeledContentStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        AdaptiveRowLayout {
            configuration.label
            configuration.content
        }
    }
}

struct AdaptiveRowLayout: Layout {
    // --- [MEASUREMENT]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        arrangement(proposal.width, subviews).size
    }

    private func arrangement(
        _ proposedWidth: CGFloat?,
        _ subviews: Subviews,
    )
        -> (size: CGSize, proposal: ProposedViewSize, trailingOffset: CGFloat?)
    {
        guard subviews.count == 2 else { return (.zero, .unspecified, nil) }
        let leading = subviews[0]
        let trailing = subviews[1]
        let first = leading.sizeThatFits(.unspecified)
        let second = trailing.sizeThatFits(.unspecified)
        let horizontal = leading.spacing.distance(to: trailing.spacing, along: .horizontal)
        let natural = first.width + horizontal + second.width
        let width = proposedWidth.flatMap { proposed in proposed.isFinite ? max(0, proposed) : nil } ?? natural
        guard width < natural else { return (CGSize(width: width, height: max(first.height, second.height)), .unspecified, nil) }

        let vertical = leading.spacing.distance(to: trailing.spacing, along: .vertical)
        let proposal = ProposedViewSize(width: width, height: nil)
        let stackedLeading = leading.sizeThatFits(proposal)
        let stackedTrailing = trailing.sizeThatFits(proposal)
        let trailingOffset = stackedLeading.height + vertical
        let size = CGSize(width: max(width, stackedLeading.width, stackedTrailing.width), height: trailingOffset + stackedTrailing.height)
        return (size, proposal, trailingOffset)
    }

    // --- [PLACEMENT]

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        guard subviews.count == 2 else { return }
        let row = arrangement(proposal.width, subviews)
        let stacked = row.trailingOffset != nil
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: stacked ? bounds.minY : bounds.midY),
            anchor: stacked ? .topLeading : .leading,
            proposal: row.proposal,
        )
        subviews[1].place(
            at: CGPoint(x: bounds.maxX, y: row.trailingOffset.map { bounds.minY + $0 } ?? bounds.midY),
            anchor: stacked ? .topTrailing : .trailing,
            proposal: row.proposal,
        )
    }
}

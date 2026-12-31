internal import AppKit
internal import Observation
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct HostedContent<Content: View>: View {
    @MainActor @Observable fileprivate final class Source {
        var shown: (content: Content, environment: EnvironmentValues)

        init(_ content: Content, environment: EnvironmentValues) { shown = (content, environment) }
    }

    private let source: Source

    init(_ content: Content, environment: EnvironmentValues) { source = Source(content, environment: environment) }

    var body: some View {
        let (content, environment) = source.shown
        content.environment(\.self, environment)
    }

    func update(_ content: Content, environment: EnvironmentValues, transaction: Transaction) { withTransaction(transaction) { source.shown = (content, environment) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSHostingView {
    func update<Hosted: View>(_ content: Hosted, environment: EnvironmentValues, transaction: Transaction) where Content == HostedContent<Hosted> {
        rootView.update(content, environment: environment, transaction: transaction)
        switch transaction.animation {
        case .some where !transaction.disablesAnimations: layoutSubtreeIfNeeded()
        case .some, nil: ()
        }
    }
}

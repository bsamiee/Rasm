internal import Algorithms
public import Applications
internal import CasePaths
private import Color
internal import Concurrency
internal import Files
public import Foundation
internal import IdentifiedCollections
public import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable private enum ApplicationPickerPhase: Equatable {
    case closed
    case choosing
    case importing
    case reading(URL)
}

public struct ApplicationPicker<Title: View>: View {
    public enum Presentation: Hashable, Sendable {
        case inline
        case popover
    }

    private struct Search: Equatable {
        let scope: Installation.SearchScope
        let configuration: Installation.SearchConfiguration
    }

    private let unset: LocalizedStringResource?
    private let presentation: Presentation
    private let title: Title
    private let search: Search
    private let includes: (Installation) -> Bool

    private let selection: OptionSelection<String>

    @Environment(\.theme) private var theme
    @Environment(\.actionFailureHandler) private var failureHandler

    @State private var step = ApplicationPickerPhase.closed
    @State private var catalog: (apps: [Installation], issue: ApplicationError?)?

    public init(
        selection: OptionSelection<String>, unset: LocalizedStringResource? = nil, presentation: Presentation = .inline, in scope: Installation.SearchScope = .computer,
        configuration: Installation.SearchConfiguration = .init(), including includes: @escaping (Installation) -> Bool = { $0.activationPolicy == .regular }, @ContentBuilder title: () -> Title
    ) {
        (self.selection, self.unset, self.presentation, self.title) = (selection, selection.isRequired ? nil : unset, presentation, title())
        search = Search(scope: scope, configuration: configuration)
        self.includes = includes
    }

    public init(
        selection: OptionSelection<String>, unset: LocalizedStringResource? = nil, presentation: Presentation = .inline, in scope: Installation.SearchScope = .computer,
        configuration: Installation.SearchConfiguration = .init(), including includes: @escaping (Installation) -> Bool = { $0.activationPolicy == .regular }
    ) where Title == EmptyView { self.init(selection: selection, unset: unset, presentation: presentation, in: scope, configuration: configuration, including: includes, title: { EmptyView() }) }

    public var body: some View {
        let isOpen = step == .choosing
        let selected = selection.ids
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Button {
                step = isOpen ? .closed : .choosing
            } label: {
                Group(subviews: title) { labels in
                    switch (labels.isEmpty, selected.first, unset) {
                    case (false, _, _): labels
                    case (true, .some, _) where selected.count > 1: Text("^[\(selected.count) Application](inflect: true)", bundle: .module)
                    case (true, let id?, _): ApplicationLabel(bundleID: id)
                    case (true, nil, let unset?): Text(unset)
                    case (true, nil, nil): Label(title: { Text("Application", bundle: .module) }, icon: { Image(systemName: theme.symbols.add.name) })
                    }
                }
            }.disabled(!isOpen && step != .closed).accessibilityValue(isOpen ? Text("Expanded", bundle: .module) : Text("Collapsed", bundle: .module), isEnabled: presentation == .inline)
            presentation == .inline && isOpen ? choices : nil
        }.popover(isPresented: shows(.choosing, in: .popover)) { choices.frame(width: theme.panels.popoverIdealWidth).padding(theme.spacing.contentPadding) }.fileImporter(
            isPresented: shows(.importing), allowedContentTypes: [.applicationBundle]
        ) { result in
            do { step = .reading(try result.get()) } catch let error where error.isCancellation { step = .closed } catch {
                step = .closed
                failureHandler?.value(error)
            }
        }.background {
            step[case: \.reading].map { url in
                SwiftUI.Color.clear.task(id: url) {
                    do {
                        let app = try await [url].withSecurityScope { () async throws(ApplicationError) in try await Installation.read(at: url) }
                        try Task.checkCancellation()
                        step = .closed
                        selection.choose(includes(app) && selection.canSelect(app.identifier) ? app.identifier : nil)
                    } catch let error where error.isCancellation || Task.isCancelled { step = step == .reading(url) ? .closed : step } catch {
                        step = .closed
                        failureHandler?.value(error)
                    }
                }
            }
        }
    }

    private var choices: some View {
        var options = selection
        options.didChoose = selection.allowsSeveral ? nil : { @MainActor in step = .closed }
        return VStack(alignment: .leading, spacing: theme.spacing.sm) {
            unset.map { name in Button(name) { options.select([]) } }
            switch catalog {
            case let catalog?:
                let apps = catalog.apps.lazy.filter(includes).uniqued(on: \.identifier).map { Identified($0, id: \.identifier) }
                SearchPicker(LocalizedStringResource("Application", bundle: .module), Array(apps), selection: options) { app in
                    PickerOption(app.value.name, keywords: [app.id], icon: .file(app.value.url))
                }.searchPickerStyle(.inline())
                catalog.issue.map { issue in Text("Some applications could not be read", bundle: .module).textRole(.caption).foregroundStyle(.theme(.secondary)).help(issue.localizedDescription) }
            case nil: ProgressView { Text("Finding applications…", bundle: .module) }.controlSize(.small)
            }
            Button(LocalizedStringResource("Choose Application…", bundle: .module)) { step = .importing }
        }.onExitCommand { step = .closed }.task(id: search) {
            catalog = nil
            await Installation.search(in: search.scope, configuration: search.configuration).forEach { listing in
                let apps = listing.installations.sorted(using: KeyPathComparator(\.name, comparator: .localizedStandard))
                catalog = (apps, listing.unreadable.first?.failure)
            }
        }.onDisappear { catalog = nil }
    }

    private func shows(_ target: ApplicationPickerPhase, in only: Presentation? = nil) -> Binding<Bool> {
        Binding(get: { step == target && (only ?? presentation) == presentation }, set: { shown in step = shown ? target : step == target ? .closed : step })
    }

}

public struct ApplicationLabel: View {
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.locale) private var locale
    private let bundleID: String

    @State private var lookup: (id: String, result: Result<Installation?, ApplicationError>)?

    public init(bundleID: String) { self.bundleID = bundleID }

    public nonisolated static func title(_ name: String?, failure: ApplicationError? = nil, locale: Locale = .current) -> String {
        name ?? failure?.localizedDescription ?? LocalizedStringResource("Unavailable application", bundle: .module).resolved(in: locale)
    }

    public var body: some View {
        let (app, failure): (Installation?, ApplicationError?) =
            switch lookup.flatMap({ $0.id == bundleID ? $0.result : nil }) {
            case .success(let match?)? where match.identifier == bundleID: (match, nil)
            case .failure(let error)?: (nil, error)
            case .success?, nil: (nil, nil)
            }
        let title = Self.title(app?.name, failure: failure, locale: locale)
        Label {
            Text(verbatim: title).lineLimit(1).help(Text(verbatim: title))
        } icon: {
            Glyph(app.map { .file($0.url) } ?? .artwork(.symbol(symbols.application)))
        }.task(id: bundleID) {
            lookup = nil
            let result = await Result { () async throws(ApplicationError) in try await Installation.read(bundleIdentifier: bundleID) }
            lookup = Task.isCancelled ? lookup : (bundleID, result)
        }
    }
}

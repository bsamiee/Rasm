internal import Foundation
internal import Interface
public import Materials
internal import MaterialsLayout
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialPicker: View {
    @Environment(\.theme) private var theme
    @Binding private var selection: MaterialSearch.Match?
    @State private var text = ""
    @State private var matches: MaterialSearch.Matches?
    @State private var refusal: RenderingError?
    @State private var pointed: MaterialSearch.Match?
    private let title: LocalizedStringResource
    private let search: MaterialSearch
    private let studio: Studio?

    public init(_ title: LocalizedStringResource, selection: Binding<MaterialSearch.Match?>, in search: MaterialSearch, by studio: Studio? = nil) {
        _selection = selection
        self.title = title
        self.search = search
        self.studio = studio
    }

    public var body: some View {
        let chosen = Binding(get: { selection?.id }, set: { id in selection = id.flatMap { id in matches?.first { match in match.id == id } } })
        HStack(alignment: .top, spacing: theme.spacing.md) {
            VStack(alignment: .leading, spacing: theme.spacing.sm) {
                SearchField(text: $text)
                List(selection: chosen) {
                    matches.map { matches in
                        ForEach(matches) { match in
                            row(match).onHoverIntent { isInside in pointed = isInside ? match : pointed?.id == match.id ? nil : pointed }
                        }
                    }
                }.overlay { matches?.isEmpty == true ? ContentUnavailableView.search(text: text) : nil }
                refusal.map { error in MaterialFailure(error: error, isBrief: true) }
            }
            (pointed ?? selection).map { match in MaterialProof(match: match, search: search, studio: studio).frame(maxWidth: .infinity) }
        }.accessibilityElement(children: .contain).accessibilityLabel(Text(title)).task(id: text) { await find(text) }
    }

    private func row(_ match: MaterialSearch.Match) -> some View {
        let reasons = match.answers.filter { answer in answer.kind != .name }.map(\.text)
        return VStack(alignment: .leading) {
            Text(verbatim: match.title)
            reasons.isEmpty ? nil : Text(verbatim: reasons.joined(separator: " · ")).font(theme.typography.caption2).foregroundStyle(.theme(.secondary))
        }
    }

    private func find(_ text: String) async {
        do throws(RenderingError) {
            let found = try await Self.matches(text, in: search)
            (matches, refusal) = Task.isCancelled ? (matches, refusal) : (found, nil)
        } catch { refusal = error }
    }

    @concurrent private static func matches(_ text: String, in search: MaterialSearch) async throws(RenderingError) -> MaterialSearch.Matches { try search.matches(text) }
}

private struct MaterialProof: View {
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var shown: (design: String?, outcome: Result<MaterialProgram?, RenderingError>)?
    let match: MaterialSearch.Match
    let search: MaterialSearch
    let studio: Studio?

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch shown.flatMap({ shown in shown.design == match.design ? shown.outcome : nil }) {
            case .success(let program)?: program.map { program in MaterialPreview(program, spanning: match.width, by: studio) }
            case .failure(let error)?: MaterialFailure(error: error)
            case nil: ProgressView { Text("Preparing material", bundle: .module) }.frame(maxWidth: .infinity).aspectRatio(1, contentMode: .fit)
            }
            Text(verbatim: match.title)
            match.width.map { width in
                Text(Measurement(value: Double(width), unit: UnitLength.meters), format: .measurement(width: .abbreviated, usage: .asProvided).locale(locale)).foregroundStyle(.theme(.secondary))
            }
            match.source.map { source in Text(verbatim: source).font(theme.typography.caption2).foregroundStyle(.theme(.secondary)) }
        }.task(id: match.design) { await prepare() }
    }

    private func prepare() async {
        do { try await Task.sleep(for: .seconds(theme.motion.micro.duration)) } catch { return }
        do throws(RenderingError) {
            shown = (match.design, .success(try await Self.program(of: match, in: search)))
        } catch {
            shown = error == .cancelled ? shown : (match.design, .failure(error))
        }
    }

    @concurrent private static func program(of match: MaterialSearch.Match, in search: MaterialSearch) async throws(RenderingError) -> MaterialProgram? {
        switch try search.design(of: match) {
        case let design?: try await MaterialProgram(design)
        case nil: nil
        }
    }
}

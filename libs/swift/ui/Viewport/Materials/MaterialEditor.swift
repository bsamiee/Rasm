internal import Concurrency
public import Foundation
internal import Interface
public import Materials
internal import MaterialsLayout
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialEditor: View {
    private struct Document: Equatable, Sendable {
        let text: String
        let directory: URL?
        let library: ObjectIdentifier
        let revision: UInt
    }

    private enum Look: Hashable {
        case face
        case grazing
        case close
        case corner
        case all

        var views: [material_view] {
            switch self {
            case .face: [.face]
            case .grazing: [.grazing]
            case .close: [.close]
            case .corner: [.corner]
            case .all: [.face, .grazing, .close, .corner]
            }
        }
    }

    @Environment(\.theme) private var theme
    @Binding private var text: String
    @State private var revision: UInt = 0
    @State private var meters: Float?
    @State private var form = MaterialPreview.Form.tile
    @State private var look = Look.face
    @State private var made: (design: MaterialDesign, program: MaterialProgram)?
    @State private var refusal: RenderingError?
    private let library: MaterialLibrary
    private let directory: URL?
    private let studio: Studio?

    public init(_ text: Binding<String>, in library: MaterialLibrary, relativeTo directory: URL? = nil, by studio: Studio? = nil) {
        _text = text
        self.library = library
        self.directory = directory
        self.studio = studio
    }

    public var body: some View {
        let document = Document(text: text, directory: directory, library: ObjectIdentifier(library), revision: revision)
        HSplitView {
            CodeEditor(LocalizedStringResource("Material design", bundle: .module), text: $text, highlight: .standard.language("json"))
            VStack {
                HStack {
                    Picker(LocalizedStringResource("Form", bundle: .module), selection: $form) {
                        Text("Tile", bundle: .module).tag(MaterialPreview.Form.tile)
                        Text("Sphere", bundle: .module).tag(MaterialPreview.Form.sphere)
                        Text("Cube", bundle: .module).tag(MaterialPreview.Form.cube)
                    }
                    Picker(LocalizedStringResource("View", bundle: .module), selection: $look) {
                        Text("Face", bundle: .module).tag(Look.face)
                        Text("Grazing", bundle: .module).tag(Look.grazing)
                        Text("Close-up", bundle: .module).tag(Look.close)
                        Text("Corner", bundle: .module).tag(Look.corner)
                        Text("Contact sheet", bundle: .module).tag(Look.all)
                    }
                    Button(LocalizedStringResource("Reload images", bundle: .module), systemImage: "arrow.clockwise") { revision &+= 1 }.labelStyle(.iconOnly)
                }
                made.map { made in preview(made.program, of: made.design) }
                switch (refusal, made) {
                case (let refusal?, _): MaterialFailure(error: refusal, isBrief: made != nil)
                case (nil, nil): ProgressView { Text("Preparing material", bundle: .module) }
                case (nil, .some): EmptyView()
                }
            }.padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.task(id: document) { await prepare(document) }
    }

    @ViewBuilder private func preview(_ program: MaterialProgram, of design: MaterialDesign) -> some View {
        let width = Binding(get: { meters ?? program.width }, set: { meters = $0 })
        TextField(value: width, format: .number) { Text("Width (m)", bundle: .module) }
        MaterialPreview(program, as: form, spanning: width.wrappedValue, seen: look.views, by: studio)
        DisclosureGroup(LocalizedStringResource("Stages", bundle: .module)) {
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(design.steps) { step in
                        Text(verbatim: [step.stage.name, step.preset].compactMap(\.self).joined(separator: ".")).monospaced()
                        step.preset.flatMap { preset in step.stage.presets[preset]?.source }.map { source in Text(verbatim: source).foregroundStyle(.secondary) }
                    }
                }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func prepare(_ document: Document) async {
        do { try await Task.sleep(for: .seconds(theme.motion.micro.duration)) } catch { return }
        do throws(RenderingError) {
            let prepared = try await Self.program(of: document, in: library)
            (made, refusal) = (prepared, nil)
        } catch {
            refusal = error == .cancelled ? refusal : error
        }
    }

    @concurrent private static func program(of document: Document, in library: MaterialLibrary) async throws(RenderingError) -> (design: MaterialDesign, program: MaterialProgram) {
        try RenderingError.checkCancellation()
        let design = try MaterialDesign(document.text, in: library, relativeTo: document.directory)
        return (design, try await MaterialProgram(design))
    }
}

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

    @Environment(\.theme) private var theme
    @Binding private var text: String
    @State private var revision: UInt = 0
    @State private var meters: Float?
    @State private var view = material_view_flags.whole.rawValue
    @State private var prepared: Result<MaterialProgram, RenderingError>?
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
                    Picker(selection: $view) {
                        Text("Face", bundle: .module).tag(material_view_flags.whole.rawValue)
                        Text("Grazing", bundle: .module).tag(material_view_flags.grazing.rawValue)
                        Text("Close-up", bundle: .module).tag(material_view_flags.macro.rawValue)
                        Text("Sphere", bundle: .module).tag(material_view_flags.sphere.rawValue)
                        Text("Cube", bundle: .module).tag(material_view_flags.cube.rawValue)
                        Text("Contact sheet", bundle: .module).tag(material_view_flags.usual.rawValue)
                    } label: {
                        Text("View", bundle: .module)
                    }
                    Button {
                        revision &+= 1
                    } label: {
                        Label {
                            Text("Reload images", bundle: .module)
                        } icon: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }.labelStyle(.iconOnly)
                }
                switch prepared {
                case .success(let program):
                    let width = Binding(get: { meters ?? program.width }, set: { meters = $0 })
                    TextField(value: width, format: .number) { Text("Width (m)", bundle: .module) }
                    MaterialPreview(program, spanning: width.wrappedValue, views: material_view_flags(rawValue: view), by: studio)
                    DisclosureGroup {
                        ScrollView {
                            VStack(alignment: .leading) {
                                ForEach(program.stages.enumerated(), id: \.offset) { _, entry in
                                    Text(verbatim: [entry.stage.name, entry.preset].compactMap(\.self).joined(separator: ".")).monospaced()
                                    entry.preset.flatMap { entry.stage.presets[$0]?.source }.map { Text(verbatim: $0).foregroundStyle(.secondary) }
                                }
                            }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } label: {
                        Text("Stages", bundle: .module)
                    }
                case .failure(let error): MaterialFailure(error: error)
                case nil: ProgressView { Text("Preparing material", bundle: .module) }
                }
            }.padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.task(id: document) {
            do { try await Task.sleep(for: .seconds(theme.motion.micro.duration)) } catch { return }
            let result = await Result { () async throws(RenderingError) in try await Self.prepare(document, in: library) }
            switch Task.isCancelled {
            case true: return
            case false: prepared = result
            }
        }
    }

    @concurrent private static func prepare(_ document: Document, in library: MaterialLibrary) async throws(RenderingError) -> MaterialProgram {
        try RenderingError.checkCancellation()
        let design = try MaterialDesign(document.text, in: library, relativeTo: document.directory)
        return try await MaterialProgram(design)
    }
}

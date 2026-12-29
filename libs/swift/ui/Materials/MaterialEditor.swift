internal import Effects
internal import Foundation
public import Interface
public import Materials
internal import MaterialsLayout
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct MaterialEditor: View {
    private enum Pane: Hashable {
        case controls
        case text
    }

    private struct Measured: Equatable {
        let design: ObjectIdentifier
        let meters: Float?
    }

    private static let angles: [(name: LocalizedStringResource, view: material_view)] = [
        (LocalizedStringResource("Face", bundle: .module), .face), (LocalizedStringResource("Grazing", bundle: .module), .grazing), (LocalizedStringResource("Close-up", bundle: .module), .close),
        (LocalizedStringResource("Corner", bundle: .module), .corner)
    ]

    @Environment(\.theme) private var theme
    @Binding private var history: History<MaterialDesign>
    @State private var pane = Pane.controls
    @State private var variant: String?
    @State private var typed: (text: String, design: MaterialDesign, refusal: RenderingError?)?
    @State private var meters: Float?
    @State private var form: MaterialPreview.Form? = .tile
    @State private var angle: Int? = MaterialEditor.angles.indices.first
    @State private var widths: [Float] = []
    @State private var isFinding = false
    @State private var isExporting = false
    private let search: MaterialSearch?
    private let studio: Studio?

    public init(_ history: Binding<History<MaterialDesign>>, finding search: MaterialSearch? = nil, by studio: Studio? = nil) { (_history, self.search, self.studio) = (history, search, studio) }

    public var body: some View {
        let shown = history.current.shown(in: variant)
        HSplitView {
            VStack {
                HStack {
                    Picker(LocalizedStringResource("Editor", bundle: .module), selection: $pane) {
                        Text("Controls", bundle: .module).tag(Pane.controls)
                        Text("Text", bundle: .module).tag(Pane.text)
                    }.pickerStyle(.segmented).labelsHidden()
                    Button(LocalizedStringResource("Open a material", bundle: .module), systemImage: "magnifyingglass") { isFinding = true }
                    Button(LocalizedStringResource("Export material", bundle: .module), systemImage: "square.and.arrow.up") { isExporting = true }.popover(isPresented: $isExporting) {
                        MaterialExporter(design: shown, meters: meters)
                    }
                }.labelStyle(.iconOnly)
                switch pane {
                case .controls: MaterialInspector($history, in: $variant)
                case .text: text
                }
            }.padding(theme.spacing.sm)
            VStack {
                HStack {
                    Picker(LocalizedStringResource("Form", bundle: .module), selection: $form) {
                        Text("Tile", bundle: .module).tag(MaterialPreview.Form?.some(.tile))
                        Text("Sphere", bundle: .module).tag(MaterialPreview.Form?.some(.sphere))
                        Text("Cube", bundle: .module).tag(MaterialPreview.Form?.some(.cube))
                        Text("Layer", bundle: .module).tag(MaterialPreview.Form?.none)
                    }
                    Picker(LocalizedStringResource("View", bundle: .module), selection: $angle) {
                        ForEach(Self.angles.enumerated(), id: \.offset) { index, angle in Text(angle.name).tag(Int?.some(index)) }
                        Text("Contact sheet", bundle: .module).tag(Int?.none)
                    }.disabled(form == nil)
                    Button(LocalizedStringResource("Reload images", bundle: .module), systemImage: "arrow.clockwise") { restate(history.current.text, isContinuing: true) }.labelStyle(.iconOnly)
                }
                HStack {
                    TextField(value: $meters, format: .number) { Text("Width (m)", bundle: .module) }
                    Menu(LocalizedStringResource("Widths that close the pattern", bundle: .module), systemImage: "arrow.left.and.right") {
                        ForEach(widths, id: \.self) { width in
                            Button {
                                meters = width
                            } label: {
                                Text(width, format: .number)
                            }
                        }
                    }.labelStyle(.iconOnly).fixedSize().disabled(widths.isEmpty)
                }
                switch form {
                case let form?: MaterialPreview(shown, as: form, spanning: meters, seen: angle.map { index in [Self.angles[index].view] } ?? Self.angles.map(\.view), by: studio)
                case nil: MaterialLayer(design: shown, meters: meters)
                }
            }.padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity)
        }.task(id: Measured(design: ObjectIdentifier(shown), meters: meters)) { widths = await Self.widths(closing: shown, near: meters) }.sheet(isPresented: $isFinding) {
            MaterialFinder(library: shown.library, search: search, studio: studio) { design in
                history.commit(design)
                variant = nil
            }
        }
    }

    private static func widths(closing design: MaterialDesign, near meters: Float?) async -> [Float] {
        do throws(RenderingError) {
            let program = try await design.program
            let patterns = try await program.spacings().map(\.steps)
            let sizes = design.library.widths(closing: patterns, near: material_tile(width: meters ?? program.width, height: 0, stretch: 0))
            let known: Set<Float> = Set([sizes.shorter, sizes.longer].filter { width in width > 0 })
            return patterns.isEmpty ? [] : known.sorted()
        } catch { return [] }
    }

    private var text: some View {
        let own = typed.flatMap { typed in typed.design === history.current ? typed : nil }
        return VStack {
            CodeEditor(
                LocalizedStringResource("Material design", bundle: .module), text: Binding(get: { own?.text ?? history.current.text }, set: { text in restate(text, isContinuing: own != nil) }),
                highlight: .standard.language("json"))
            own?.refusal.map { error in MaterialFailure(error: error, isBrief: true) }
        }
    }

    private func restate(_ text: String, isContinuing: Bool) {
        do throws(RenderingError) {
            let design = try history.current.restated(as: text)
            isContinuing ? history.amend(design) : history.commit(design)
            typed = (text, history.current, nil)
        } catch { typed = (text, history.current, error) }
    }
}

private struct MaterialFinder: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var opened: Result<MaterialSearch, RenderingError>?
    @State private var chosen: MaterialSearch.Match?
    @State private var refusal: RenderingError?
    let library: MaterialLibrary
    let search: MaterialSearch?
    let studio: Studio?
    let open: (MaterialDesign) -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: theme.spacing.sm) {
            switch opened {
            case .success(let search)?: MaterialPicker(LocalizedStringResource("Open a material", bundle: .module), selection: $chosen, in: search, by: studio)
            case .failure(let error)?: MaterialFailure(error: error)
            case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            refusal.map { error in MaterialFailure(error: error, isBrief: true) }
            HStack {
                Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(LocalizedStringResource("Open", bundle: .module), action: take).keyboardShortcut(.defaultAction).disabled(chosen == nil)
            }
        }.padding(theme.spacing.md).frame(minWidth: 720, minHeight: 480).task {
            opened = Result { () throws(RenderingError) in
                switch search {
                case let search?: search
                case nil: try MaterialSearch(of: library)
                }
            }
        }
    }

    private func take() {
        do throws(RenderingError) {
            switch try chosen.flatMap({ match throws(RenderingError) in try opened?.get().design(of: match) }) {
            case let design?: open(design)
            case nil: ()
            }
            dismiss()
        } catch { refusal = error }
    }
}

private struct MaterialLayer: View {
    private struct Request: Equatable {
        let design: ObjectIdentifier
        let meters: Float?
        let side: Float
    }

    @Environment(\.theme) private var theme
    @State private var tile: Result<MaterialTile, RenderingError>?
    let design: MaterialDesign
    let meters: Float?

    var body: some View {
        GeometryReader { geometry in
            let side = Float(min(geometry.size.width, geometry.size.height))
            ZStack {
                switch tile {
                case .success(let tile)?:
                    RoundedRectangle(cornerRadius: theme.radii.control).surfaceEffect { LayerBody(surface: LayerSurface(material: LayerMaterial(surface: tile.surface, tile: tile.bytes))) }
                case .failure(let error)?: MaterialFailure(error: error)
                case nil: ProgressView { Text("Rendering material", bundle: .module) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).task(id: Request(design: ObjectIdentifier(design), meters: meters, side: side)) { await form(filling: side) }
        }.aspectRatio(1, contentMode: .fit)
    }

    private func form(filling side: Float) async {
        do throws(RenderingError) {
            let program = try await design.program
            let width = meters ?? program.width
            tile = .success(try await program.tile(spanning: width, pointsPerMeter: max(side, 1) / width))
        } catch { tile = error == .cancelled ? tile : .failure(error) }
    }
}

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
    @Binding private var history: History<MaterialDesign>
    @State private var pane = Pane.controls
    @State private var variant: String?
    @State private var typed: (text: String, design: MaterialDesign, refusal: RenderingError?)?
    @State private var meters: Double?
    @State private var form = MaterialPreview.Form.tile
    @State private var look = Look.face
    private let studio: Studio?

    public init(_ history: Binding<History<MaterialDesign>>, by studio: Studio? = nil) { (_history, self.studio) = (history, studio) }

    public var body: some View {
        HSplitView {
            VStack {
                Picker(LocalizedStringResource("Editor", bundle: .module), selection: $pane) {
                    Text("Controls", bundle: .module).tag(Pane.controls)
                    Text("Text", bundle: .module).tag(Pane.text)
                }.pickerStyle(.segmented).labelsHidden()
                switch pane {
                case .controls: MaterialInspector($history, in: $variant)
                case .text: text
                }
            }.padding(theme.spacing.sm)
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
                    Button(LocalizedStringResource("Reload images", bundle: .module), systemImage: "arrow.clockwise") { restate(history.current.text, isContinuing: true) }.labelStyle(.iconOnly)
                }
                TextField(value: $meters, format: .number) { Text("Width (m)", bundle: .module) }
                MaterialPreview(history.current.shown(in: variant), as: form, spanning: meters.map { meters in Float(meters) }, seen: look.views, by: studio)
            }.padding(theme.spacing.sm).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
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
            switch isContinuing {
            case true: history.amend(design)
            case false: history.commit(design)
            }
            typed = (text, history.current, nil)
        } catch { typed = (text, history.current, error) }
    }
}

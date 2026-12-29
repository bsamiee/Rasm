internal import AppKit
internal import Foundation
internal import Interface
internal import Materials
internal import OrderedCollections
internal import Rendering
internal import SwiftUI
internal import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

struct MaterialExporter: View {
    private struct Request: Equatable {
        let design: ObjectIdentifier
        let meters: Float?
        let format: MaterialFormat
    }

    @Environment(\.theme) private var theme
    @State private var format = MaterialFormat.gltf
    @State private var side = 2048
    @State private var losses: OrderedSet<String>?
    @State private var destination: URL?
    @State private var progress = 0.0
    @State private var refusal: RenderingError?
    let design: MaterialDesign
    let meters: Float?

    var body: some View {
        let limit = design.library.device.maximumTexture2DExtent
        let resolutions = Array(sequence(first: 1024) { side in side <= limit / 2 ? side * 2 : nil })
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Picker(LocalizedStringResource("Format", bundle: .module), selection: $format) {
                ForEach(MaterialFormat.allCases, id: \.self) { format in Text(verbatim: design.library.deliveries[format.delivery]?.title ?? format.extensions[0]) }
            }
            Picker(LocalizedStringResource("Resolution", bundle: .module), selection: $side) { ForEach(resolutions, id: \.self) { side in Text(side, format: .number.grouping(.never)) } }
            switch losses {
            case let losses? where losses.isEmpty: Text("Nothing is lost", bundle: .module)
            case let losses?: ScrollView { ForEach(losses, id: \.self) { loss in Text(verbatim: loss).frame(maxWidth: .infinity, alignment: .leading) } }.frame(maxHeight: 240)
            case nil: ProgressView().controlSize(.small)
            }
            refusal.map { error in MaterialFailure(error: error, isBrief: true) }
            HStack {
                destination == nil ? nil : ProgressView(value: progress)
                Button(LocalizedStringResource("Export…", bundle: .module), action: choose).disabled(destination != nil)
            }
        }.padding(theme.spacing.md).frame(width: 360).task(id: Request(design: ObjectIdentifier(design), meters: meters, format: format)) { await look() }.task(id: destination) { await write() }
    }

    private func choose() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = format.extensions.compactMap { ending in UTType(filenameExtension: ending) }
        panel.begin { answer in destination = answer == .OK ? panel.url : nil }
    }

    private func bake(texels: Int) async throws(RenderingError) -> MaterialBake {
        let program = try await design.program
        return try MaterialBake(program, over: program.domain(spanning: meters ?? 0, texels: SIMD2(repeating: texels)))
    }

    private func look() async {
        do throws(RenderingError) {
            losses = nil
            let outcomes =
                switch design.library.deliveries[format.delivery] {
                case let delivery?: try await bake(texels: 256).outcomes(in: delivery)
                case nil: [MaterialDelivery.Outcome]()
                }
            (losses, refusal) = (OrderedSet(outcomes.filter { outcome in outcome.rule.fidelity != .kept }.compactMap(\.rule.reason)), nil)
        } catch { refusal = error == .cancelled ? refusal : error }
    }

    private func write() async {
        switch destination {
        case nil: ()
        case let url?:
            do throws(RenderingError) {
                _ = try await bake(texels: side).write(to: url) { @MainActor share in progress = share }
                refusal = nil
            } catch { refusal = error }
            (destination, progress) = (nil, 0)
        }
    }
}

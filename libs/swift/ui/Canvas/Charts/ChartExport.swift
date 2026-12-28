internal import AppKit
public import CoreTransferable
public import Foundation
internal import Interface
public import SwiftUI
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartExport: Sendable {
    public static let types: [UTType] = [.commaSeparatedText, .pdf, .png]

    public let name: String
    private let table: @Sendable () -> [[String]]
    private let picture: @MainActor @Sendable (UTType) -> Data?

    @MainActor public init(_ name: String, style: ChartStyle.Export = ChartStyle.Export(), table: @escaping @Sendable () -> [[String]], picture: @escaping @MainActor () -> some View) {
        self.name = name.replacing("/", with: "-")
        self.table = table
        self.picture = { type in
            let renderer = ImageRenderer(content: picture().frame(width: style.width, height: style.height))
            renderer.scale = style.scale
            return type == .pdf ? Self.page(renderer) : renderer.cgImage.flatMap { image in NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) }
        }
    }

    public var text: String { table().map { row in row.map(Self.field).joined(separator: ",") }.joined(separator: "\r\n") }

    @MainActor public func data(as type: UTType) throws(CocoaError) -> Data {
        let encoded: Data? =
            switch type {
            case .commaSeparatedText: Data(text.utf8)
            case .pdf, .png: picture(type)
            default: nil
            }
        switch encoded {
        case let data?: return data
        case nil: throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func field(_ text: String) -> String { text.rangeOfCharacter(from: CharacterSet(charactersIn: ",\"\r\n")) == nil ? text : "\"\(text.replacing("\"", with: "\"\""))\"" }

    @MainActor private static func page(_ renderer: ImageRenderer<some View>) -> Data? {
        let data = NSMutableData()
        renderer.render { size, draw in
            var page = CGRect(origin: .zero, size: size)
            switch CGDataConsumer(data: data as CFMutableData).flatMap({ consumer in unsafe CGContext(consumer: consumer, mediaBox: &page, nil) }) {
            case let context?:
                context.beginPDFPage(nil)
                draw(context)
                context.endPDFPage()
                context.closePDF()
            case nil: ()
            }
        }
        return data.length > 0 ? data as Data : nil
    }
}

extension ChartExport: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .commaSeparatedText) { export in Data(export.text.utf8) }.suggestedFileName { export in export.name }
        DataRepresentation(exportedContentType: .pdf) { export in try await export.data(as: .pdf) }.suggestedFileName { export in export.name }
        DataRepresentation(exportedContentType: .png) { export in try await export.data(as: .png) }.suggestedFileName { export in export.name }
    }
}

struct PaperContent<Content: View>: NSViewRepresentable {
    final class Sheet: NSView {
        var drawn: (@MainActor (CGContext) -> Void)?

        override func draw(_: NSRect) {
            switch NSGraphicsContext.current {
            case let paper? where !paper.isDrawingToScreen: drawn?(paper.cgContext)
            case .some, nil: ()
            }
        }
    }

    let content: Content

    func makeNSView(context _: Context) -> Sheet {
        let sheet = Sheet()
        sheet.layerContentsRedrawPolicy = .never
        return sheet
    }

    func updateNSView(_ sheet: Sheet, context: Context) {
        let shown = content.environment(\.self, context.environment)
        sheet.drawn = { paper in ImageRenderer(content: shown).render { _, draw in draw(paper) } }
    }
}

private struct ChartExporting<Picture: View>: ViewModifier {
    @Environment(\.self) private var environment
    @State private var isExporting = false

    let title: LocalizedStringResource
    let table: @Sendable () -> [[String]]
    let picture: @MainActor () -> Picture

    @ContentBuilder func body(content: Content) -> some View {
        switch environment.chartStyle.export {
        case let style?:
            let export = ChartExport(title.resolved(in: environment.locale), style: style, table: table) { [environment, picture] in picture().environment(\.self, environment) }
            content.copyable([export]).draggable(export).contextMenu {
                Button(LocalizedStringResource("Copy Chart", bundle: .module), systemImage: "doc.on.doc") { copy(export) }
                Button(LocalizedStringResource("Export Chart…", bundle: .module), systemImage: "square.and.arrow.up") { isExporting = true }
            }.fileExporter(isPresented: $isExporting, item: export, contentTypes: ChartExport.types, defaultFilename: export.name) { outcome in
                switch outcome {
                case .success: ()
                case .failure(let error): _ = NSApplication.shared.presentError(error)
                }
            }
        case nil: content
        }
    }

    private func copy(_ export: ChartExport) {
        let item = NSPasteboardItem()
        let text = export.text
        ChartExport.types.lazy.compactMap { type in
            let data = type == .commaSeparatedText ? Data(text.utf8) : (try? export.data(as: type))
            return data.map { (NSPasteboard.PasteboardType(type.identifier), $0) }
        }.forEach { type, data in item.setData(data, forType: type) }
        item.setString(text, forType: .string)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([item])
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func chartExport(_ title: LocalizedStringResource, table: @escaping @Sendable () -> [[String]], @ContentBuilder picture: @escaping @MainActor () -> some View) -> some View {
        modifier(ChartExporting(title: title, table: table, picture: picture))
    }
}

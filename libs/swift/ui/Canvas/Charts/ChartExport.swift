internal import AppKit
public import CoreTransferable
internal import Encoding
public import Foundation
internal import Imaging
internal import Interface
public import SwiftUI
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartExport: Sendable {
    public static let types: [UTType] = [.commaSeparatedText, .pdf, .png]

    public let name: String

    private let table: @Sendable () -> [[String]]
    private let image: @MainActor @Sendable () -> CGImage?
    private let document: @MainActor @Sendable () -> Data?

    @MainActor public init(_ name: String, style: ChartStyle.Export = ChartStyle.Export(), table: @escaping @Sendable () -> [[String]], picture: @escaping @MainActor () -> some View) {
        self.name = name.replacing("/", with: "-")
        self.table = table
        let renderer = { @MainActor in
            let output = ImageRenderer(content: picture().frame(width: style.width, height: style.height))
            output.isObservationEnabled = false
            output.allowedDynamicRange = style.dynamicRange
            output.scale = style.scale
            return output
        }
        image = { style.isRenderable ? renderer().cgImage : nil }
        document = { style.isRenderable ? Self.page(renderer(), scale: style.scale) : nil }
    }

    public var text: String { table().map { row in row.map(Self.field).joined(separator: ",") }.joined(separator: "\r\n") }

    @MainActor public func data(as type: UTType) throws(CocoaError) -> Data {
        switch type {
        case .commaSeparatedText: Data(text.utf8)
        case .png: try Self.encoded(image())
        case .pdf: try CocoaError.require(document(), or: CocoaError(.fileWriteUnknown))
        default: throw CocoaError(.featureUnsupported)
        }
    }

    @MainActor func copy(to pasteboard: NSPasteboard) throws(CocoaError) {
        let item = NSPasteboardItem()
        let (csv, pdf, png) = (text, try data(as: .pdf), try data(as: .png))
        let parts: [(type: NSPasteboard.PasteboardType, data: Data)] = [(.init(UTType.commaSeparatedText.identifier), Data(csv.utf8)), (.pdf, pdf), (.png, png)]
        try CocoaError.require(item.setString(csv, forType: .string) && parts.allSatisfy { part in item.setData(part.data, forType: part.type) }, CocoaError(.fileWriteUnknown))
        pasteboard.clearContents()
        try CocoaError.require(pasteboard.writeObjects([item]), CocoaError(.fileWriteUnknown))
    }

    @concurrent private func png() async throws(CocoaError) -> Data { try Self.encoded(await image()) }

    private static func field(_ text: String) -> String { text.rangeOfCharacter(from: CharacterSet(charactersIn: ",\"\r\n")) == nil ? text : "\"\(text.replacing("\"", with: "\"\""))\"" }

    private static func encoded(_ image: CGImage?) throws(CocoaError) -> Data {
        let image = try CocoaError.require(image, or: CocoaError(.fileWriteUnknown))
        do { return try image.encoded() } catch { throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: error]) }
    }

    @MainActor private static func page(_ renderer: ImageRenderer<some View>, scale: CGFloat) -> Data? {
        let data = NSMutableData()
        renderer.render(rasterizationScale: scale) { size, draw in
            var page = CGRect(origin: .zero, size: size)
            CGDataConsumer(data: data as CFMutableData).flatMap { consumer in unsafe CGContext(consumer: consumer, mediaBox: &page, nil) }.map { context in
                context.beginPDFPage(nil)
                draw(context)
                context.endPDFPage()
                context.closePDF()
            }
        }
        return data.length > 0 ? data as Data : nil
    }
}

extension ChartExport: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .commaSeparatedText) { export in Data(export.text.utf8) }.suggestedFileName { export in export.name }
        DataRepresentation(exportedContentType: .pdf) { export in try await export.data(as: .pdf) }.suggestedFileName { export in export.name }
        DataRepresentation(exportedContentType: .png) { export in try await export.png() }.suggestedFileName { export in export.name }
    }
}

struct PaperContent<Content: View>: NSViewRepresentable {
    final class Sheet: NSView {
        var content: (@MainActor () -> Content)?
        var environment: EnvironmentValues?

        override func draw(_: NSRect) {
            switch (NSGraphicsContext.current, content, environment) {
            case (let paper?, let content?, let environment?) where !paper.isDrawingToScreen && !bounds.isEmpty:
                let renderer = ImageRenderer(content: content().environment(\.self, environment))
                renderer.isObservationEnabled = false
                renderer.allowedDynamicRange = environment.chartStyle.export?.dynamicRange
                renderer.proposedSize = ProposedViewSize(bounds.size)
                renderer.render { _, draw in draw(paper.cgContext) }
            default: ()
            }
        }
    }

    let content: @MainActor () -> Content

    func makeNSView(context _: Context) -> Sheet {
        let sheet = Sheet()
        sheet.layerContentsRedrawPolicy = .never
        return sheet
    }

    func updateNSView(_ sheet: Sheet, context: Context) {
        sheet.content = content
        sheet.environment = context.environment
    }

    static func dismantleNSView(_ sheet: Sheet, coordinator _: ()) { (sheet.content, sheet.environment) = (nil, nil) }
}

private struct ChartExporting<Picture: View>: ViewModifier {
    @Environment(\.self) private var environment
    @Environment(\.chartStyle.export) private var options
    @Environment(\.locale) private var locale

    @State private var chosen: ChartExport?
    @State private var isExporting = false

    let title: LocalizedStringResource
    let table: @Sendable () -> [[String]]
    let picture: @MainActor () -> Picture

    func body(content: Content) -> some View {
        offering(content).fileExporter(isPresented: $isExporting, item: chosen, contentTypes: ChartExport.types, defaultFilename: chosen?.name) { outcome in
            chosen = nil
            report { () throws(any Error) in _ = try outcome.get() }
        } onCancellation: {
            chosen = nil
        }
    }

    @ContentBuilder private func offering(_ content: Content) -> some View {
        switch options {
        case let style?:
            let export = ChartExport(title.resolved(in: locale), style: style, table: table) { [environment, picture] in picture().environment(\.self, environment) }
            let offered = content.copyable([export]).draggable(export)
            if style.showsMenu {
                offered.contextMenu {
                    Button(LocalizedStringResource("Copy Chart", bundle: .module), systemImage: "doc.on.doc") { report { () throws(any Error) in try export.copy(to: .general) } }
                    Button(LocalizedStringResource("Export Chart…", bundle: .module), systemImage: "square.and.arrow.up") { (chosen, isExporting) = (export, true) }.disabled(chosen != nil)
                }
            } else {
                offered
            }
        case nil: content
        }
    }

    private func report(_ action: () throws(any Error) -> Void) { do { try action() } catch { _ = NSApplication.shared.presentError(error) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func chartExport(_ title: LocalizedStringResource, table: @escaping @Sendable () -> [[String]], @ContentBuilder picture: @escaping @MainActor () -> some View) -> some View {
        modifier(ChartExporting(title: title, table: table, picture: picture))
    }
}

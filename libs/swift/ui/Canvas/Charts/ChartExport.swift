public import AppKit
internal import CoreGraphics
public import CoreTransferable
internal import Encoding
public import Foundation
internal import Imaging
internal import Interface
public import SwiftUI
public import UniformTypeIdentifiers

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartExport: Sendable {
    @MainActor private struct Picture {
        let image: () throws(CocoaError) -> CGImage
        let page: () throws(CocoaError) -> Data
    }

    public let name: String

    private let table: @Sendable () -> [[String]]
    private let makePicture: @MainActor () throws(CocoaError) -> Picture

    @MainActor public init(
        _ name: String, summary: String? = nil, locale: Locale = .current, style: ChartStyle.Export = ChartStyle.Export(), table: @escaping @Sendable () -> [[String]],
        picture: @escaping @MainActor () -> some View
    ) {
        self.name = name.replacing("/", with: "-")
        self.table = table
        makePicture = { () throws(CocoaError) in
            try CocoaError.require(style.isRenderable, CocoaError(.fileWriteUnknown))
            let size = CGSize(width: style.width, height: style.height)
            let content = picture().environment(\.locale, locale).frame(width: size.width, height: size.height)
            let renderer = ImageRenderer(content: content, style: style)
            return Picture(
                image: { () throws(CocoaError) in
                    let budget = style.maximumBitmapBytes.map(PixelBudget.init(bytes:)) ?? .memory
                    do {
                        let pixels = try CGRect(x: 0, y: 0, width: size.width * renderer.scale, height: size.height * renderer.scale).finitePixelExtent()
                        try budget.admit(width: pixels.width, height: pixels.height, bytesPerPixel: BitmapLayout.rgba32Float.bytesPerPixel)
                    } catch { throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: error]) }
                    return try CocoaError.require(renderer.cgImage, or: CocoaError(.fileWriteUnknown))
                }, page: { () throws(CocoaError) in try renderer.page(size: size, title: name, summary: summary, language: locale.language) })
        }
    }

    public var text: String { table().lazy.map { row in row.lazy.map(Self.field).joined(separator: ",") }.joined(separator: "\r\n") }

    private var csv: Data { Data(text.utf8) }

    @MainActor public func data(as type: UTType) throws(CocoaError) -> Data {
        switch type {
        case .commaSeparatedText, .utf8PlainText: csv
        case .png: try Self.encoded(makePicture().image())
        case .pdf: try makePicture().page()
        default: throw CocoaError(.featureUnsupported)
        }
    }

    @MainActor public func copy(to pasteboard: NSPasteboard = .general) throws(CocoaError) {
        let picture = try makePicture()
        let png = try Self.encoded(picture.image())
        let pdf = try picture.page()
        let rows = text
        let item = NSPasteboardItem()
        try CocoaError.require(
            item.setString(rows, forType: .string) && item.setData(Data(rows.utf8), forType: .init(UTType.commaSeparatedText.identifier)) && item.setData(pdf, forType: .pdf)
                && item.setData(png, forType: .png), CocoaError(.fileWriteUnknown))
        pasteboard.clearContents()
        try CocoaError.require(pasteboard.writeObjects([item]), CocoaError(.fileWriteUnknown))
    }

    private static func field(_ text: String) -> String { text.utf8.contains(where: ",\"\r\n".utf8.contains) ? "\"\(text.replacing("\"", with: "\"\""))\"" : text }

    private static func encoded(_ image: CGImage) throws(CocoaError) -> Data {
        do { return try image.encoded() } catch { throw CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: error]) }
    }
}

extension ChartExport: Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        representation(.commaSeparatedText) { $0.csv }
        representation(.utf8PlainText) { $0.csv }
        representation(.pdf) { export in try await MainActor.run { try export.makePicture().page() } }
        representation(.png) { export in
            let image = try await MainActor.run { try export.makePicture().image() }
            try Task.checkCancellation()
            return try encoded(image)
        }
    }

    private static func representation(_ type: UTType, exporting: @escaping @Sendable (Self) async throws(any Error) -> Data) -> some TransferRepresentation<Self> {
        DataRepresentation<Self>(exportedContentType: type) { @concurrent export in
            try Task.checkCancellation()
            let bytes = try await exporting(export)
            try Task.checkCancellation()
            return bytes
        }.suggestedFileName { $0.name }
    }
}

struct PaperContent<Content: View>: NSViewRepresentable {
    final class Sheet: NSView {
        var picture: (content: @MainActor () -> Content, environment: EnvironmentValues)?

        override func draw(_: NSRect) {
            switch (NSGraphicsContext.current, picture) {
            case (let paper?, let picture?) where !paper.isDrawingToScreen && !bounds.isEmpty:
                let renderer = ImageRenderer(content: picture.content().environment(\.self, picture.environment), style: picture.environment.chartStyle.export)
                renderer.proposedSize = ProposedViewSize(bounds.size)
                renderer.render(rasterizationScale: renderer.scale) { _, draw in draw(paper.cgContext) }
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

    func updateNSView(_ sheet: Sheet, context: Context) { sheet.picture = (content, context.environment) }

    static func dismantleNSView(_ sheet: Sheet, coordinator _: ()) { sheet.picture = nil }
}

private struct ChartExporting<Picture: View>: ViewModifier {
    @Environment(\.theme.symbols) private var symbols
    @Environment(\.self) private var environment

    @State private var chosen: ChartExport?

    let title: LocalizedStringResource
    let table: @Sendable () -> [[String]]
    let picture: @MainActor () -> Picture

    func body(content: Content) -> some View {
        let presented = Binding(get: { chosen != nil }, set: { chosen = $0 ? chosen : nil })
        offering(content).fileExporter(isPresented: presented, item: chosen, defaultFilename: chosen?.name) { outcome in
            do { _ = try outcome.get() } catch { _ = NSApplication.shared.presentError(error) }
        }
    }

    @ContentBuilder private func offering(_ content: Content) -> some View {
        switch environment.chartStyle.export {
        case let style?:
            let locale = environment.locale
            let summary = environment.chartDescription?.summary?.resolved(in: locale)
            let export = ChartExport(title.resolved(in: locale), summary: summary, locale: locale, style: style, table: table) { [environment, picture] in picture().environment(\.self, environment) }
            let copy: @MainActor () -> Void = { do { try export.copy() } catch { _ = NSApplication.shared.presentError(error) } }
            let offered = content.copyable([export]).draggable(export)
            if style.showsMenu {
                offered.contextMenu {
                    Button(LocalizedStringResource("Copy Chart", bundle: .module), systemImage: symbols.copy.name, action: copy)
                    Button(LocalizedStringResource("Export Chart…", bundle: .module), systemImage: symbols.share.name) { chosen = export }.disabled(chosen != nil)
                }
            } else {
                offered
            }
        case nil: content
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@MainActor extension ImageRenderer {
    fileprivate convenience init(content: Content, style: ChartStyle.Export?) {
        self.init(content: content)
        isObservationEnabled = false
        allowedDynamicRange = style?.dynamicRange
        colorMode = style?.colorMode ?? (allowedDynamicRange == .standard ? colorMode : .extendedLinear)
        isOpaque = style?.isOpaque ?? isOpaque
        scale = style.flatMap { $0.scale.isFinite && $0.scale > 0 ? $0.scale : nil } ?? scale
    }

    fileprivate func page(size: CGSize, title: String, summary: String?, language: Locale.Language) throws(CocoaError) -> Data {
        func inserted(_ status: OSStatus) throws(CocoaError) {
            try CocoaError.require(status == noErr, CocoaError(.fileWriteUnknown, userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: Int(status))]))
        }

        let failure = CocoaError(.fileWriteUnknown)
        let data = NSMutableData()
        let consumer = try CocoaError.require(CGDataConsumer(data: data as CFMutableData), or: failure)
        var metadata = [kCGPDFContextTitle: title]
        metadata[kCGPDFContextSubject] = summary
        do {
            var page = CGRect(origin: .zero, size: size)
            let context = try unsafe CocoaError.require(CGContext(consumer: consumer, mediaBox: &page, metadata as CFDictionary), or: failure)
            defer { context.closePDF() }
            context.beginPDFPage(nil)
            defer { context.endPDFPage() }
            let item = try CocoaError.require(context.beginMarkedContentSequence(.figure), or: failure)
            render(rasterizationScale: scale) { _, draw in draw(context) }
            context.endMarkedContentSequence()
            let figure = CGPDFStructureElement(tagType: .figure, attributes: .init(title: title, language: language, alternativeText: summary ?? title))
            try inserted(figure.addMarkedContentItem(item))
            try inserted(context.addStructureTreeRootChild(figure))
        }
        try CocoaError.require(data.length > 0, failure)
        return data as Data
    }
}

extension View {
    public func chartExport(_ title: LocalizedStringResource, table: @escaping @Sendable () -> [[String]], @ContentBuilder picture: @escaping @MainActor () -> some View) -> some View {
        modifier(ChartExporting(title: title, table: table, picture: picture))
    }
}

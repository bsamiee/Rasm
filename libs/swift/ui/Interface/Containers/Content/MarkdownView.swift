import AppKit
import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

private struct MarkdownDocument {
    struct Block {
        let kind: PresentationIntent.Kind
        var children: [Int] = []
        var cells: [Int: Int] = [:]
        var content = AttributedString()
    }

    var roots: [Int] = []
    var blocks: [Int: Block] = [:]

    init(_ markdown: String) {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            roots = [0]
            blocks = [0: Block(kind: .paragraph, content: AttributedString(markdown))]
            return
        }
        for run in parsed.runs {
            var parent: Int?
            for part in run.presentationIntent?.components.reversed() ?? [].reversed() {
                if blocks[part.identity] == nil {
                    blocks[part.identity] = Block(kind: part.kind)
                    if let parent, case .tableCell(let column) = part.kind {
                        blocks[parent]?.cells[column] = part.identity
                    } else if let parent {
                        blocks[parent]?.children.append(part.identity)
                    } else {
                        roots.append(part.identity)
                    }
                }
                parent = part.identity
            }
            let leaf = parent ?? 0
            if blocks[leaf] == nil {
                roots.append(leaf)
                blocks[leaf] = Block(kind: .paragraph)
            }
            var text = AttributedString(parsed[run.range])
            text.presentationIntent = nil
            if let inline = run.inlinePresentationIntent {
                if inline.contains(.softBreak) {
                    text = AttributedString(" ")
                } else if inline.contains(.lineBreak) {
                    text = AttributedString("\n")
                } else if inline.contains(.code) {
                    text.swiftUI.backgroundColor = Color.primary.opacity(0.08)
                }
            }
            blocks[leaf]?.content.append(text)
        }
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct MarkdownView<Code: View>: View {
    private let document: MarkdownDocument
    private let code: (String, String?) -> Code

    public init(_ markdown: String, @ViewBuilder codeBlock: @escaping (String, String?) -> Code) {
        document = MarkdownDocument(markdown)
        code = codeBlock
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(document.roots, id: \.self) { id in
                MarkdownBlock(document: document, id: id, code: code)
            }
        }
        .lineLimit(nil)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension MarkdownView where Code == MarkdownCode {
    public init(_ markdown: String) {
        self.init(markdown) { text, language in MarkdownCode(text: text, language: language) }
    }
}

public struct MarkdownCode: View {
    private let text: String
    private let language: String?

    public init(text: String, language: String? = nil) {
        self.text = text
        self.language = language
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let language, !language.isEmpty {
                    Text(verbatim: language)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(LocalizedStringResource("Copy code", bundle: #bundle), systemImage: "document.on.document") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(text, forType: .string)
                }
                .buttonStyle(.borderless)
            }
            ScrollView(.horizontal) {
                Text(verbatim: text)
                    .font(.body.monospaced())
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(8)
        .background(.quaternary, in: .rect(cornerRadius: 6))
    }
}

private struct MarkdownBlock<Code: View>: View {
    let document: MarkdownDocument
    let id: Int
    let code: (String, String?) -> Code
    var ordered = false
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        if let block = document.blocks[id] {
            switch block.kind {
                case .paragraph, .tableCell:
                    Text(block.content).fixedSize(horizontal: false, vertical: true)
                case .header(let level):
                    Text(block.content)
                        .font(level == 1 ? .title : level == 2 ? .title2 : .headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                case .orderedList, .unorderedList:
                    children(block, ordered: block.kind == .orderedList)
                case .listItem(let ordinal):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: ordered ? "\(ordinal.formatted())." : "•")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        children(block)
                    }
                case .blockQuote:
                    children(block)
                        .padding(.leading, 10)
                        .overlay(alignment: .leading) {
                            Rectangle()
                                .fill(.tertiary)
                                .frame(width: 2)
                                .accessibilityHidden(true)
                        }
                case .codeBlock(let language):
                    code(String(block.content.characters), language)
                case .thematicBreak:
                    Divider()
                case .table(let columns):
                    table(block, columns: columns)
                case .tableRow, .tableHeaderRow:
                    children(block)
                @unknown default:
                    children(block)
            }
        }
    }

    private func children(_ block: MarkdownDocument.Block, ordered: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(block.children, id: \.self) { child in
                Self(document: document, id: child, code: code, ordered: ordered)
            }
        }
    }

    private func table(_ block: MarkdownDocument.Block, columns: [PresentationIntent.TableColumn]) -> some View {
        let alignmentRow = block.children.first { document.blocks[$0]?.kind == .tableHeaderRow } ?? block.children.first
        return ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 5) {
                ForEach(block.children, id: \.self) { rowID in
                    if let row = document.blocks[rowID] {
                        let isHeader = row.kind == .tableHeaderRow
                        GridRow {
                            ForEach(columns.indices, id: \.self) { index in
                                let cell = Group {
                                    if let id = row.cells[index], let cell = document.blocks[id] {
                                        Text(cell.content)
                                            .fontWeight(isHeader ? .semibold : .regular)
                                            .accessibilityAddTraits(isHeader ? .isHeader : [])
                                    } else {
                                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                                            .accessibilityHidden(true)
                                    }
                                }
                                if rowID == alignmentRow {
                                    let alignment: HorizontalAlignment =
                                        switch columns[index].alignment {
                                            case .left: layoutDirection == .rightToLeft ? .trailing : .leading
                                            case .center: .center
                                            case .right: layoutDirection == .rightToLeft ? .leading : .trailing
                                            @unknown default: .leading
                                        }
                                    cell.gridColumnAlignment(alignment)
                                } else {
                                    cell
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

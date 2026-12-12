import SwiftUI

/// Hermes's answers as Markdown blocks: paragraphs, headings, lists (nested and numbered),
/// quotes, code blocks, rules and tables. Apple's parser (`AttributedString(markdown:)` with
/// full syntax) does the reading; each block keeps its inline bold, italics, code, strikethrough
/// and links. A single line break shows as a line break, the way chat text is written, not as
/// the space CommonMark would make of it.
struct MarkdownView: View {
    let text: String

    /// The answer without its inline marks (bold, links, code ticks), for Copy and Share.
    static func plainText(_ text: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)).map { String($0.characters) } ?? text
    }

    var body: some View {
        let blocks = MarkdownBlocks.parse(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                BlockView(block: block)
            }
        }
    }
}

struct MarkdownBlock: Identifiable {
    enum Kind {
        case paragraph
        case heading(Int)
        case code(String?)
        case rule
        case table(MarkdownTable)
    }

    /// One level of list around a block, outermost first.
    struct ListLevel {
        let ordered: Bool
        let ordinal: Int
        let itemID: Int
    }

    let id: Int
    var kind: Kind
    var content: AttributedString = AttributedString()
    var lists: [ListLevel] = []
    var quoteDepth = 0
    /// False for a later paragraph of the same list item: indented, but with no bullet.
    var firstInItem = true
}

struct MarkdownTable {
    var alignments: [HorizontalAlignment] = []
    var header: [AttributedString] = []
    var rows: [[AttributedString]] = []
}

enum MarkdownBlocks {
    private static let cache = NSCache<NSString, Box>()
    private final class Box { let blocks: [MarkdownBlock]; init(_ b: [MarkdownBlock]) { blocks = b } }

    static func parse(_ text: String) -> [MarkdownBlock] {
        if let hit = cache.object(forKey: text as NSString) { return hit.blocks }
        let blocks = build(text)
        cache.setObject(Box(blocks), forKey: text as NSString)
        return blocks
    }

    private static func build(_ text: String) -> [MarkdownBlock] {
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: text, options: options) else {
            return [MarkdownBlock(id: 0, kind: .paragraph, content: AttributedString(text))]
        }

        var blocks: [MarkdownBlock] = []
        var currentID: Int?
        var tableID: Int?
        var seenItems: Set<Int> = []

        for run in parsed.runs {
            var piece = AttributedString(parsed[run.range])
            piece.presentationIntent = nil
            if run.inlinePresentationIntent?.contains(.softBreak) == true {
                piece = AttributedString("\n")
            }
            guard let intent = run.presentationIntent, let innermost = intent.components.first else {
                appendLoose(piece, to: &blocks)
                currentID = nil
                continue
            }

            // Table cells: gather into one table block.
            if let table = tableComponent(intent) {
                if tableID != table.identity {
                    tableID = table.identity
                    var block = MarkdownBlock(id: table.identity, kind: .table(MarkdownTable()))
                    if case .table(let columns) = table.kind {
                        block.kind = .table(MarkdownTable(alignments: columns.map(alignment)))
                    }
                    apply(context: intent, to: &block, seenItems: &seenItems)
                    blocks.append(block)
                }
                addCell(piece, intent: intent, to: &blocks[blocks.count - 1])
                currentID = nil
                continue
            }
            tableID = nil

            if currentID == innermost.identity, !blocks.isEmpty {
                blocks[blocks.count - 1].content += piece
                continue
            }
            currentID = innermost.identity
            var block: MarkdownBlock
            switch innermost.kind {
            case .header(let level):
                block = MarkdownBlock(id: innermost.identity, kind: .heading(level))
            case .codeBlock(let language):
                block = MarkdownBlock(id: innermost.identity, kind: .code(language))
            case .thematicBreak:
                block = MarkdownBlock(id: innermost.identity, kind: .rule)
                piece = AttributedString()
            default:
                block = MarkdownBlock(id: innermost.identity, kind: .paragraph)
            }
            block.content = piece
            apply(context: intent, to: &block, seenItems: &seenItems)
            blocks.append(block)
        }
        for index in blocks.indices {
            if case .code = blocks[index].kind {
                blocks[index].content = trimmedTrailingNewlines(blocks[index].content)
            }
        }
        return blocks
    }

    private static func tableComponent(_ intent: PresentationIntent) -> PresentationIntent.IntentType? {
        intent.components.first { if case .table = $0.kind { return true } else { return false } }
    }

    private static func addCell(_ piece: AttributedString, intent: PresentationIntent, to block: inout MarkdownBlock) {
        guard case .table(var table) = block.kind else { return }
        var column = 0, header = false, row = -1
        for component in intent.components {
            switch component.kind {
            case .tableCell(let index): column = index
            case .tableHeaderRow: header = true
            case .tableRow(let index): row = index
            default: break
            }
        }
        func put(_ cells: inout [AttributedString]) {
            while cells.count <= column { cells.append(AttributedString()) }
            cells[column] += piece
        }
        if header {
            put(&table.header)
        } else {
            // Rows count from 1 under the header.
            let at = max(0, row - 1)
            while table.rows.count <= at { table.rows.append([]) }
            put(&table.rows[at])
        }
        block.kind = .table(table)
    }

    /// Lists and quotes around a block, from the outer components of its intent.
    private static func apply(context intent: PresentationIntent, to block: inout MarkdownBlock,
                              seenItems: inout Set<Int>) {
        var levels: [MarkdownBlock.ListLevel] = []
        var pendingItem: (ordinal: Int, id: Int)?
        for component in intent.components {  // innermost first
            switch component.kind {
            case .listItem(let ordinal):
                pendingItem = (ordinal, component.identity)
            case .orderedList, .unorderedList:
                if let item = pendingItem {
                    let ordered: Bool
                    if case .orderedList = component.kind { ordered = true } else { ordered = false }
                    levels.insert(MarkdownBlock.ListLevel(ordered: ordered, ordinal: item.ordinal, itemID: item.id), at: 0)
                    pendingItem = nil
                }
            case .blockQuote:
                block.quoteDepth += 1
            default:
                break
            }
        }
        block.lists = levels
        if let innermost = levels.last {
            block.firstInItem = seenItems.insert(innermost.itemID).inserted
        }
    }

    private static func appendLoose(_ piece: AttributedString, to blocks: inout [MarkdownBlock]) {
        if let last = blocks.indices.last, case .paragraph = blocks[last].kind {
            blocks[last].content += piece
        } else {
            blocks.append(MarkdownBlock(id: -blocks.count - 1, kind: .paragraph, content: piece))
        }
    }

    private static func alignment(_ column: PresentationIntent.TableColumn) -> HorizontalAlignment {
        switch column.alignment {
        case .center: return .center
        case .right: return .trailing
        default: return .leading
        }
    }

    private static func trimmedTrailingNewlines(_ text: AttributedString) -> AttributedString {
        var text = text
        while let last = text.characters.last, last == "\n" {
            text.removeSubrange(text.index(beforeCharacter: text.endIndex)..<text.endIndex)
        }
        return text
    }
}

private struct BlockView: View {
    let block: MarkdownBlock

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if !block.lists.isEmpty {
                Spacer().frame(width: CGFloat(block.lists.count - 1) * 18)
                Text(marker)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 14, alignment: .trailing)
                    .opacity(block.firstInItem ? 1 : 0)
            }
            content
        }
        .padding(.leading, block.quoteDepth > 0 ? 12 : 0)
        .overlay(alignment: .leading) {
            if block.quoteDepth > 0 {
                RoundedRectangle(cornerRadius: 1.5).fill(.tertiary).frame(width: 3)
            }
        }
        .foregroundStyle(block.quoteDepth > 0 ? .secondary : .primary)
    }

    private var marker: String {
        guard let level = block.lists.last else { return "" }
        if level.ordered { return "\(level.ordinal)." }
        return ["•", "◦", "▪︎"][min(block.lists.count - 1, 2)]
    }

    @ViewBuilder private var content: some View {
        switch block.kind {
        case .paragraph:
            Text(block.content)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .heading(let level):
            Text(block.content)
                .font(level == 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.bold())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        case .code:
            ScrollView(.horizontal, showsIndicators: false) {
                Text(String(block.content.characters))
                    .font(.callout.monospaced())
                    .padding(10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        case .rule:
            // Not Divider(): inside the block's HStack it would draw a vertical line.
            Rectangle().fill(.separator).frame(height: 1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
        case .table(let table):
            TableView(table: table)
        }
    }
}

private struct TableView: View {
    let table: MarkdownTable

    private var columns: Int { max(table.header.count, table.rows.map(\.count).max() ?? 0) }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                if !table.header.isEmpty {
                    row(table.header, header: true, setsAlignment: true)
                    Divider().gridCellUnsizedAxes(.horizontal)
                }
                ForEach(Array(table.rows.enumerated()), id: \.offset) { index, cells in
                    row(cells, header: false, setsAlignment: table.header.isEmpty && index == 0)
                    if index < table.rows.count - 1 {
                        Divider().opacity(0.5).gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .padding(.vertical, 2)
            // On the grid, not the scroll view, so the box hugs a narrow table.
            .background(.background.secondary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    /// `setsAlignment` on one row only: a column takes its alignment from a single cell.
    private func row(_ cells: [AttributedString], header: Bool, setsAlignment: Bool) -> some View {
        GridRow {
            ForEach(0..<columns, id: \.self) { column in
                let cell = Text(column < cells.count ? cells[column] : AttributedString())
                    .font(header ? .subheadline.bold() : .subheadline)
                    .frame(maxWidth: 260, alignment: frameAlignment(column))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                if setsAlignment {
                    cell.gridColumnAlignment(column < table.alignments.count ? table.alignments[column] : .leading)
                } else {
                    cell
                }
            }
        }
    }

    private func frameAlignment(_ column: Int) -> Alignment {
        guard column < table.alignments.count else { return .leading }
        switch table.alignments[column] {
        case .center: return .center
        case .trailing: return .trailing
        default: return .leading
        }
    }
}

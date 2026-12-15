import AppKit

/// Markdown → NSAttributedString，用于弹窗 NSTextView。
///
/// 结构解析统一走 `MarkdownDocument`（与历史详情的 SwiftUI 版共用），这里只负责排版：
/// 标题按层级放大加粗、列表加项目符号、引用加竖线并转次要色、代码块等宽、分隔线画横线、
/// 表格用 `NSTextTable` 排成带细边框的网格，行内支持加粗 / 行内代码 / 链接。
enum MarkdownRenderer {
    /// 正文基准字号（取统一 token，弹窗正文与输入框同号）
    static let fontSize: CGFloat = CTKFont.body

    /// 逐块转换；颜色全部用动态系统色，自动适配亮暗外观
    static func render(_ markdown: String) -> NSAttributedString {
        let document = MarkdownDocument.parse(markdown)
        let output = NSMutableAttributedString()

        for (index, block) in document.blocks.enumerated() {
            if index > 0 {
                // 列表项之间单换行，其余块之间空一行，保持可读段落感
                output.append(NSAttributedString(string: separator(between: document.blocks[index - 1], and: block)))
            }
            output.append(render(block))
        }
        return output
    }

    /// 行内元字符转义：给 `\` `` ` `` `*` `_` `[` `]` 逐个前置反斜杠，
    /// 让直接来自用户的文本（如失败提示里回显的选中原文）只被当字面文字渲染，
    /// 不会被解析成强调 / 行内代码 / 链接（`MarkdownDocument.inlineSegments` 会把反斜杠吃掉，
    /// 所以转义后不会多出可见字符）。
    ///
    /// 只管**行内**标记：块级前缀（`#` / `>` / `-` 等）必须由调用方自行规避
    /// （例如先压掉换行，避免元字符落到行首）。
    static func escapingInline(_ text: String) -> String {
        var output = ""
        output.reserveCapacity(text.count)
        for character in text {
            if MarkdownDocument.escapableInlineCharacters.contains(character) {
                output.append("\\")
            }
            output.append(character)
        }
        return output
    }

    /// 块间距：列表与列表/标题之间紧凑，其他空行分隔
    private static func separator(between previous: MarkdownDocument.Block, and next: MarkdownDocument.Block) -> String {
        if case .bullet = previous, case .bullet = next { return "\n" }
        return "\n\n"
    }

    /// 单块排版
    private static func render(_ block: MarkdownDocument.Block) -> NSAttributedString {
        switch block {
        case .heading(let text, let level):
            return inline(text, font: headingFont(level), color: NSColor.labelColor)
        case .bullet(let text, let marker):
            let output = NSMutableAttributedString()
            output.append(NSAttributedString(string: "\(marker) ", attributes: attributes(
                font: bodyFont, color: NSColor.secondaryLabelColor
            )))
            output.append(inline(text, font: bodyFont, color: NSColor.labelColor))
            return output
        case .quote(let text):
            let output = NSMutableAttributedString()
            output.append(NSAttributedString(string: "▏", attributes: attributes(
                font: bodyFont, color: NSColor.tertiaryLabelColor
            )))
            output.append(inline(text, font: bodyFont, color: NSColor.secondaryLabelColor))
            return output
        case .code(let code):
            return NSAttributedString(string: code, attributes: attributes(font: codeFont, color: NSColor.labelColor))
        case .divider:
            return divider()
        case .paragraph(let text):
            return inline(text, font: bodyFont, color: NSColor.labelColor)
        case .table(let header, let rows):
            return table(header: header, rows: rows)
        }
    }

    /// 表格：`NSTextTable` 自动分列 + collapsed 边框画成网格，表头加粗。
    /// 每个单元是一个带 `NSTextTableBlock` 的段落，单元内仍走行内渲染（粗体 / 行内代码 / 链接）。
    /// 短行补空单元、单元格数固定按表头列数，流式半截表格也不会错位。
    private static func table(header: [String], rows: [[String]]) -> NSAttributedString {
        let columnCount = max(header.count, rows.map(\.count).max() ?? 0)
        guard columnCount > 0 else { return NSAttributedString() }

        let table = NSTextTable()
        table.numberOfColumns = columnCount
        // 成员名用旧写法：macOS 27 SDK 把 `NSTextTableAutomaticLayoutAlgorithm`
        // 的 Swift 名从 `.automaticLayoutAlgorithm` 改成了 `.automatic`（旧名保留为别名），
        // 而 CI 的 macOS 15 SDK 只认旧名。改回 `.automatic` 会让 CI 编译失败。
        table.layoutAlgorithm = .automaticLayoutAlgorithm
        table.collapsesBorders = true
        table.hidesEmptyCells = false

        let output = NSMutableAttributedString()
        let allRows = [header] + rows

        for (rowIndex, cells) in allRows.enumerated() {
            let isHeader = rowIndex == 0
            let font = isHeader ? NSFont.boldSystemFont(ofSize: fontSize) : bodyFont
            for column in 0..<columnCount {
                let block = NSTextTableBlock(
                    table: table, startingRow: rowIndex, rowSpan: 1,
                    startingColumn: column, columnSpan: 1
                )
                block.setBorderColor(.separatorColor)
                // 显式 absolute：默认宽度类型依赖上下文，边框 / 内边距必须按点数固定。
                // 同 `layoutAlgorithm`：macOS 27 SDK 把 `.absoluteValueType` 改名成 `.absolute`，
                // 旧名在两边都能编译，写 `.absolute` 则 CI（macOS 15 SDK）不认识。
                block.setWidth(0.5, type: .absoluteValueType, for: .border)
                block.setWidth(4, type: .absoluteValueType, for: .padding)

                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [block]
                paragraph.lineBreakMode = .byWordWrapping

                let text = cells.indices.contains(column) ? cells[column] : ""
                let cell = NSMutableAttributedString(
                    attributedString: inline(text, font: font, color: NSColor.labelColor)
                )
                if cell.length == 0 {
                    cell.append(NSAttributedString(
                        string: " ", attributes: attributes(font: font, color: NSColor.labelColor)
                    ))
                }
                // 最后一个单元不补换行：多出来的空段落会撑高表格底部
                let isLastCell = rowIndex == allRows.count - 1 && column == columnCount - 1
                if !isLastCell {
                    cell.append(NSAttributedString(
                        string: "\n", attributes: attributes(font: font, color: NSColor.labelColor)
                    ))
                }
                // 段落样式必须覆盖含结尾换行的整个单元范围，否则换行会另起一个无表格块的段落
                cell.addAttribute(
                    .paragraphStyle, value: paragraph,
                    range: NSRange(location: 0, length: cell.length)
                )
                output.append(cell)
            }
        }
        return output
    }

    /// 分隔线：`NSTextAttachment` 自绘一条 1pt `separatorColor` 细线，宽度跟随排版时拿到的行片段宽度
    /// （见 `DividerAttachmentCell`），不再是固定 5 个「─」字符——短内容时拖不满一行、长内容时又像正文。
    private static func divider() -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.attachmentCell = DividerAttachmentCell(imageCell: nil)
        return NSAttributedString(attachment: attachment)
    }

    /// 行内片段：普通 / 加粗 / 行内代码 / 链接
    private static func inline(_ text: String, font: NSFont, color: NSColor) -> NSAttributedString {
        let output = NSMutableAttributedString()
        for segment in MarkdownDocument.inlineSegments(text) {
            var attrs = attributes(font: font, color: color)
            switch segment.style {
            case .normal:
                break
            case .bold:
                attrs[.font] = NSFont.boldSystemFont(ofSize: font.pointSize)
            case .code:
                attrs[.font] = NSFont.monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
            case .link(let url):
                attrs[.foregroundColor] = NSColor.linkColor
                if let parsed = URL(string: url) { attrs[.link] = parsed }
            }
            output.append(NSAttributedString(string: segment.text, attributes: attrs))
        }
        return output
    }

    // MARK: - 字体

    private static var bodyFont: NSFont { NSFont.systemFont(ofSize: fontSize) }
    private static var codeFont: NSFont { NSFont.monospacedSystemFont(ofSize: fontSize - 1, weight: .regular) }

    /// 标题字号随层级递减，一级最醒目（弹窗宽度有限，不做超大标题）
    private static func headingFont(_ level: Int) -> NSFont {
        switch level {
        case 1: return NSFont.boldSystemFont(ofSize: fontSize + 4)
        case 2: return NSFont.boldSystemFont(ofSize: fontSize + 2)
        case 3: return NSFont.boldSystemFont(ofSize: fontSize + 1)
        default: return NSFont.boldSystemFont(ofSize: fontSize)
        }
    }

    private static func attributes(font: NSFont, color: NSColor) -> [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: color]
    }
}

/// 分隔线附件单元：字形本身只占 1pt 宽（不撑开行），绘制时按排版器给出的行片段宽度画满一整行。
/// `attachmentBounds(for:proposedLineFragment:…)` 拿到的 proposedLineFragment 就是当前文本容器的
/// 可用宽度，因此线宽随弹窗宽度自适应；行高保持正文行高，分隔线在前后段落之间留出呼吸感。
private final class DividerAttachmentCell: NSTextAttachmentCell {
    /// 与正文行等高的占位高度，线本身只画 1pt 并垂直居中
    private static let lineHeight: CGFloat = MarkdownRenderer.fontSize + 3
    /// 线宽（1pt 细线）
    private static let lineWidth: CGFloat = 1

    override init(imageCell image: NSImage?) {
        // 真实线宽在 attachmentBounds 中按容器宽度决定，这里不需要占位图
        super.init(imageCell: nil)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) not supported") }

    /// 字形尺寸：只占 1pt 宽、正文行高，不撑开行；线宽由 attachmentBounds 决定
    override func cellSize() -> NSSize {
        NSSize(width: 1, height: Self.lineHeight)
    }

    /// 返回绘制矩形：宽 = 行片段宽（即容器可用宽度），高 = 正文行高。
    /// 这是 NSTextAttachmentCellProtocol 的可选实现，排版器据此决定分隔线的实际绘制框；
    /// 需显式 @objc 才能被 AppKit 排版器按选择器派发到（否则回落基类默认实现）
    @objc func attachmentBounds(
        for textContainer: NSTextContainer?,
        proposedLineFragment lineFrag: NSRect,
        glyphPosition position: NSPoint,
        characterIndex charIndex: Int
    ) -> NSRect {
        NSRect(x: 0, y: 0, width: max(lineFrag.width, 1), height: Self.lineHeight)
    }

    /// 绘制：1pt `separatorColor` 水平细线，垂直居中于单元
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let lineY = cellFrame.midY - Self.lineWidth / 2
        NSColor.separatorColor.setFill()
        NSRect(x: cellFrame.minX, y: lineY, width: cellFrame.width, height: Self.lineWidth).fill()
    }

    /// 分隔线无交互，不参与点击 / 鼠标跟踪
    override func wantsToTrackMouse() -> Bool { false }
}
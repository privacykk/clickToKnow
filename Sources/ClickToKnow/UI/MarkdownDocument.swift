import Foundation

/// 共享的 Markdown 结构解析。
///
/// 原先弹窗（`MarkdownRenderer` → NSAttributedString）与历史详情（`MarkdownText` → SwiftUI）
/// 各写一套解析：一边只认 `**粗体**` 与 `- `，另一边还认标题/引用/代码块/分隔线。
/// 结果是**同一段释义在两处显示不一样**，且给弹窗补格式时必须改两份。
/// 现在解析只此一份，两个渲染器只决定「怎么画」。
///
/// 明确的支持边界（够 LLM 释义用，不做完整 CommonMark）：
/// - 支持：段落、`#`~`######` 标题、无序（`-`/`*`/`•`）与有序（`1.`/`1)`）列表、
///   `> ` 引用、``` 代码围栏、`---`/`***`/`___` 分隔线、`|` 表格；
/// - 行内：`**粗体**`、`` `行内代码` ``、`[文字](链接)`；不支持行内嵌套（粗体里再嵌代码）；
/// - 表格忽略对齐标记（`:---:`），单元格按左对齐排版；列数以表头为准，短行补空单元。
struct MarkdownDocument: Equatable {
    /// 块级元素
    enum Block: Equatable {
        case heading(String, level: Int)
        case bullet(String, marker: String)
        case quote(String)
        case code(String)
        case divider
        case paragraph(String)
        /// 表格：表头 + 数据行（单元格保留原始行内标记，由渲染器决定强调方式）
        case table(header: [String], rows: [[String]])
    }

    /// 行内片段及其强调方式
    struct InlineSegment: Equatable {
        enum Style: Equatable {
            case normal
            case bold
            /// 行内代码（等宽显示）
            case code
            /// 链接：显示 label，保留 url 供渲染器决定是否可点
            case link(url: String)
        }

        let text: String
        let style: Style
    }

    let blocks: [Block]

    /// 可被反斜杠转义的行内标记字符：`\` 本身 + 会触发强调 / 行内代码 / 链接判定的字符。
    /// 转义方（`MarkdownRenderer.escapingInline`）与解析方必须用同一张表，否则会出现
    /// 「转义了但仍被解析」或「转义符残留成可见字符」两种不一致。
    static let escapableInlineCharacters: Set<Character> = ["\\", "`", "*", "_", "[", "]"]

    /// 空文本 / 纯空白视为零块（渲染器无需特判）
    ///
    /// 用下标遍历而不是 `for line in lines`：表格要一次消费「表头 + 分隔行 + 数据行」多行，
    /// 流式回答里表格可能只到一半（分隔行还没到），解析必须能随时在任意行重新开始。
    static func parse(_ markdown: String) -> MarkdownDocument {
        var blocks: [Block] = []
        var codeLines: [String] = []
        var inCodeFence = false
        let lines = markdown.components(separatedBy: .newlines)
        var index = 0

        while index < lines.count {
            let rawLine = lines[index]
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            // 代码围栏：进入/退出时把累积内容合并成一个代码块
            if line.hasPrefix("```") {
                if inCodeFence {
                    blocks.append(.code(codeLines.joined(separator: "\n")))
                    codeLines.removeAll()
                }
                inCodeFence.toggle()
                index += 1
                continue
            }
            if inCodeFence {
                codeLines.append(rawLine)
                index += 1
                continue
            }

            guard !line.isEmpty else {
                index += 1
                continue
            }

            if line == "---" || line == "***" || line == "___" {
                blocks.append(.divider)
                index += 1
                continue
            }
            if let heading = heading(from: line) {
                blocks.append(heading)
                index += 1
                continue
            }
            if let item = bullet(from: line) {
                blocks.append(item)
                index += 1
                continue
            }
            if line.hasPrefix("> ") {
                blocks.append(.quote(String(line.dropFirst(2))))
                index += 1
                continue
            }
            if let table = table(from: lines, at: index) {
                blocks.append(table.block)
                index = table.nextIndex
                continue
            }
            blocks.append(.paragraph(line))
            index += 1
        }

        // 围栏未闭合时也保留已读内容，避免静默丢字
        if inCodeFence, !codeLines.isEmpty {
            blocks.append(.code(codeLines.joined(separator: "\n")))
        }
        return MarkdownDocument(blocks: blocks)
    }

    /// 行内切分：`**粗体**`、`` `代码` ``、`[文字](链接)`。
    /// 标记不成对时按普通文字处理，保证任何输入都能读出内容。
    /// 反斜杠转义（`\*` / `` \` `` / `\[` …）按字面字符处理，与 `MarkdownRenderer.escapingInline` 配套。
    static func inlineSegments(_ text: String) -> [InlineSegment] {
        var segments: [InlineSegment] = []
        var plain = ""
        var index = text.startIndex

        func flushPlain() {
            guard !plain.isEmpty else { return }
            segments.append(InlineSegment(text: plain, style: .normal))
            plain = ""
        }

        while index < text.endIndex {
            let remainder = text[index...]

            // 反斜杠转义：下一个字符若是行内标记字符，就只当字面字符（反斜杠不进入结果）。
            // 没有这层支持，转义方补的反斜杠既挡不住成对标记（行内代码只要后面还有反引号就会成段），
            // 又会在正文里多出一个可见的反斜杠。
            if remainder.hasPrefix("\\") {
                let next = text.index(after: index)
                if next < text.endIndex, escapableInlineCharacters.contains(text[next]) {
                    plain.append(text[next])
                    index = text.index(after: next)
                    continue
                }
            }
            // **粗体**
            if remainder.hasPrefix("**") {
                let contentStart = text.index(index, offsetBy: 2)
                if let close = text.range(of: "**", range: contentStart..<text.endIndex) {
                    flushPlain()
                    let content = String(text[contentStart..<close.lowerBound])
                    if !content.isEmpty { segments.append(InlineSegment(text: content, style: .bold)) }
                    index = close.upperBound
                    continue
                }
            }
            // `行内代码`
            if remainder.hasPrefix("`") {
                let contentStart = text.index(after: index)
                if let close = text[contentStart..<text.endIndex].firstIndex(of: "`") {
                    flushPlain()
                    let content = String(text[contentStart..<close])
                    if !content.isEmpty { segments.append(InlineSegment(text: content, style: .code)) }
                    index = text.index(after: close)
                    continue
                }
            }
            // [文字](链接)
            if remainder.hasPrefix("["),
               let closeBracket = text[index...].firstIndex(of: "]") {
                let afterBracket = text.index(after: closeBracket)
                if afterBracket < text.endIndex, text[afterBracket] == "(",
                   let closeParen = text[afterBracket...].firstIndex(of: ")") {
                    flushPlain()
                    let labelStart = text.index(after: index)
                    let label = String(text[labelStart..<closeBracket])
                    let urlStart = text.index(after: afterBracket)
                    let url = String(text[urlStart..<closeParen])
                    if !label.isEmpty { segments.append(InlineSegment(text: label, style: .link(url: url))) }
                    index = text.index(after: closeParen)
                    continue
                }
            }

            plain.append(text[index])
            index = text.index(after: index)
        }
        flushPlain()
        return segments
    }

    // MARK: - 块级识别

    /// 表格识别：表头行 + 可选分隔行 + 数据行。
    ///
    /// 判定刻意保守，避免把正文里偶然的竖线误判成表格：
    /// - 分隔行（`| --- | :---: |`）是最强信号，命中即认表格；
    /// - 没有分隔行时，只有「以 `|` 开头」的多列行才按表格渲染——流式回答里表头先到、
    ///   分隔行还没到的那一小段也能立刻画成表格，而不是先把原始竖线糊在屏幕上。
    private static func table(
        from lines: [String], at index: Int
    ) -> (block: Block, nextIndex: Int)? {
        let headerLine = lines[index].trimmingCharacters(in: .whitespaces)
        guard let header = cells(in: headerLine), header.count >= 2 else { return nil }
        let nextLine = index + 1 < lines.count
            ? lines[index + 1].trimmingCharacters(in: .whitespaces)
            : nil
        let hasSeparator = nextLine.map(isTableSeparator) ?? false
        guard headerLine.hasPrefix("|") || hasSeparator else { return nil }

        var rows: [[String]] = []
        var cursor = index + 1
        if hasSeparator { cursor += 1 }
        while cursor < lines.count {
            let line = lines[cursor].trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { break }
            // 表头先到时，分隔行会在下一帧出现：跳过它，不当成数据行
            if isTableSeparator(line) {
                cursor += 1
                continue
            }
            guard let row = cells(in: line) ?? singleCellRow(in: line) else { break }
            rows.append(row)
            cursor += 1
        }
        return (.table(header: header, rows: rows), cursor)
    }

    /// 拆分表格单元格：去掉行首/行尾竖线造成的空单元，保留单元内 `\|` 转义。
    /// 少于两列不认表格（单个竖线更像正文标点）。
    private static func cells(in line: String) -> [String]? {
        guard line.contains("|") else { return nil }
        var pieces: [String] = []
        var current = ""
        let characters = Array(line)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count, characters[index + 1] == "|" {
                current.append("|")
                index += 2
                continue
            }
            if character == "|" {
                pieces.append(current)
                current = ""
            } else {
                current.append(character)
            }
            index += 1
        }
        pieces.append(current)

        if pieces.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            pieces.removeFirst()
        }
        if pieces.last?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            pieces.removeLast()
        }
        let result = pieces.map { $0.trimmingCharacters(in: .whitespaces) }
        return result.count >= 2 ? result : nil
    }

    /// 单列数据行：`| 3 |` 在 `cells(in:)` 下会被判成「少于两列」。
    /// 但表格一旦成立，竖线包裹的单值行仍是数据——列数由表头决定，短行由渲染器补空单元。
    private static func singleCellRow(in line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("|"), trimmed.hasSuffix("|") else { return nil }
        let inner = trimmed.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty, !inner.contains("|") else { return nil }
        return [inner]
    }

    /// 分隔行判定：每个单元只由 `-` 与对齐冒号组成（如 `---`、`:---:`、`--:`）
    private static func isTableSeparator(_ line: String) -> Bool {
        guard let cells = cells(in: line) else { return false }
        return cells.allSatisfy { cell in
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return false }
            let core = trimmed.replacingOccurrences(of: ":", with: "")
            return !core.isEmpty && core.allSatisfy { $0 == "-" }
        }
    }

    /// `#` / `##` / `###` … 标题（最多 6 级）
    private static func heading(from line: String) -> Block? {
        let hashes = line.prefix { $0 == "#" }
        guard (1...6).contains(hashes.count) else { return nil }
        let rest = line.dropFirst(hashes.count)
        guard rest.hasPrefix(" ") else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return .heading(text, level: hashes.count)
    }

    /// 无序列表（- / * / •）与有序列表（1. / 1)）
    private static func bullet(from line: String) -> Block? {
        for prefix in ["- ", "* ", "• "] where line.hasPrefix(prefix) {
            let text = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : .bullet(text, marker: "•")
        }

        // 有序列表：数字前缀 + 点/右括号 + 空格
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        let text = String(rest.dropFirst(2)).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : .bullet(text, marker: "\(digits).")
    }
}
import AppKit
import XCTest

@testable import ClickToKnow

/// 共享 Markdown 解析（评审工程项 3）：弹窗与历史详情必须读到同一份结构，
/// 行内强调要覆盖加粗 / 行内代码 / 链接，且任何输入都不能丢内容。
final class MarkdownDocumentTests: XCTestCase {
    // MARK: - 块级解析

    /// 典型 LLM 释义：标题 + 粗体标签 + 列表 + 空行
    func test_parsesTypicalInterpretation() {
        let markdown = """
        ## helm

        - **音标**：/hɛlm/
        - **领域**：Kubernetes
        **含义**：Kubernetes 的包管理器
        """
        let blocks = MarkdownDocument.parse(markdown).blocks
        XCTAssertEqual(blocks.count, 4)
        XCTAssertEqual(blocks[0], .heading("helm", level: 2))
        XCTAssertEqual(blocks[1], .bullet("**音标**：/hɛlm/", marker: "•"))
        XCTAssertEqual(blocks[2], .bullet("**领域**：Kubernetes", marker: "•"))
        XCTAssertEqual(blocks[3], .paragraph("**含义**：Kubernetes 的包管理器"))
    }

    /// 有序列表保留序号，无序列表统一项目符号
    func test_parsesListMarkers() {
        let blocks = MarkdownDocument.parse("1. 第一\n2) 第二\n- 第三\n* 第四").blocks
        // 有序列表的 marker 自带分隔符，渲染器只补空格（"1. 第一"）
        XCTAssertEqual(blocks, [
            .bullet("第一", marker: "1."),
            .bullet("第二", marker: "2."),
            .bullet("第三", marker: "•"),
            .bullet("第四", marker: "•"),
        ])
    }

    /// 代码块合并为单块，且围栏未闭合也不丢内容
    func test_parsesCodeFenceAndUnclosedFence() {
        XCTAssertEqual(MarkdownDocument.parse("```swift\nlet a = 1\nlet b = 2\n```").blocks,
                       [.code("let a = 1\nlet b = 2")])
        XCTAssertEqual(MarkdownDocument.parse("```\n未闭合").blocks, [.code("未闭合")])
    }

    /// 引用、分隔线、空输入
    func test_parsesQuoteDividerAndEmpty() {
        XCTAssertEqual(MarkdownDocument.parse("> 出自 RFC 7540").blocks, [.quote("出自 RFC 7540")])
        XCTAssertEqual(MarkdownDocument.parse("---").blocks, [.divider])
        XCTAssertTrue(MarkdownDocument.parse("").blocks.isEmpty)
        XCTAssertTrue(MarkdownDocument.parse("   \n\n").blocks.isEmpty)
    }

    /// 表格：表头 + 分隔行 + 数据行收成一个表格块，分隔行被吞掉、不对用户显示
    func test_parsesTableWithSeparator() {
        let blocks = MarkdownDocument.parse("| 列 A | 列 B |\n| --- | :---: |\n| 1 | 2 |\n| 3 |").blocks
        XCTAssertEqual(blocks, [
            .table(header: ["列 A", "列 B"], rows: [["1", "2"], ["3"]]),
        ])
    }

    /// 流式半截表格：表头先到（分隔行还没到）也要立刻认成表格，
    /// 不能先把原始竖线糊在屏幕上；分隔行随后到达时被跳过，只追加数据行。
    func test_parsesStreamingPartialTable() {
        XCTAssertEqual(MarkdownDocument.parse("| 阶段 | 时间 |").blocks, [
            .table(header: ["阶段", "时间"], rows: []),
        ])
        XCTAssertEqual(MarkdownDocument.parse("| 阶段 | 时间 |\n| --- | --- |").blocks, [
            .table(header: ["阶段", "时间"], rows: []),
        ])
        XCTAssertEqual(MarkdownDocument.parse("| 阶段 | 时间 |\n| --- | --- |\n| 解析 | 今天 |").blocks, [
            .table(header: ["阶段", "时间"], rows: [["解析", "今天"]]),
        ])
    }

    /// 没有分隔行、也不以 `|` 开头的正文不算表格：
    /// 系统词典的 "helm | /hɛlm/ | 舵" 必须原样保留（单竖线更像正文标点）。
    func test_pipeTextWithoutTableSignalStaysParagraph() {
        XCTAssertEqual(
            MarkdownDocument.parse("helm | /hɛlm/ | 舵").blocks,
            [.paragraph("helm | /hɛlm/ | 舵")]
        )
        // 有分隔行仍然认表格（列名不以竖线开头也合法）
        XCTAssertEqual(MarkdownDocument.parse("列 A | 列 B\n--- | ---\n1 | 2").blocks, [
            .table(header: ["列 A", "列 B"], rows: [["1", "2"]]),
        ])
    }

    /// 表格走 NSTextTable 排版：单元格内容保留，分隔行与竖线不进正文
    func test_rendererBuildsTextTable() {
        let rendered = MarkdownRenderer.render("| 阶段 | 时间 |\n| --- | --- |\n| 解析 | 今天 |")
        XCTAssertTrue(rendered.string.contains("阶段"))
        XCTAssertTrue(rendered.string.contains("解析"))
        XCTAssertFalse(rendered.string.contains("---"))
        XCTAssertFalse(rendered.string.contains("|"))
        var hasTableBlock = false
        rendered.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let style = value as? NSParagraphStyle, !style.textBlocks.isEmpty { hasTableBlock = true }
        }
        XCTAssertTrue(hasTableBlock, "表格单元应带 NSTextTableBlock 段落属性")
    }

    /// `#xxx`（无空格）不是标题；`#######`（7 级）也不认
    func test_headingRequiresSpaceAndMaxSixLevels() {
        XCTAssertEqual(MarkdownDocument.parse("#hashtag").blocks, [.paragraph("#hashtag")])
        XCTAssertEqual(MarkdownDocument.parse("####### 七级").blocks, [.paragraph("####### 七级")])
    }

    // MARK: - 行内解析

    /// 粗体 / 行内代码 / 链接混排
    func test_inlineSegmentsCoverBoldCodeAndLink() {
        let segments = MarkdownDocument.inlineSegments("**粗体** 与 `code()` 和 [文档](https://example.com)")
        XCTAssertEqual(segments, [
            .init(text: "粗体", style: .bold),
            .init(text: " 与 ", style: .normal),
            .init(text: "code()", style: .code),
            .init(text: " 和 ", style: .normal),
            .init(text: "文档", style: .link(url: "https://example.com")),
        ])
    }

    /// 标记不成对时按普通文字处理，绝不吞字符
    func test_unpairedMarkersStayLiteral() {
        XCTAssertEqual(MarkdownDocument.inlineSegments("2 ** 3 = 8"), [.init(text: "2 ** 3 = 8", style: .normal)])
        XCTAssertEqual(MarkdownDocument.inlineSegments("`未闭合"), [.init(text: "`未闭合", style: .normal)])
        XCTAssertEqual(MarkdownDocument.inlineSegments("[标题]"), [.init(text: "[标题]", style: .normal)])
    }

    /// 拼接后的文字必须与原文一致（除标记本身）——保证不丢内容
    func test_inlineSegmentsPreserveAllVisibleText() {
        let source = "**音标**：/hɛlm/，`helm` 见 [文档](https://helm.sh)"
        let joined = MarkdownDocument.inlineSegments(source).map(\.text).joined()
        XCTAssertEqual(joined, "音标：/hɛlm/，helm 见 文档")
    }

    // MARK: - 弹窗渲染器

    /// 渲染器不把 Markdown 标记原样显示给用户
    func test_rendererStripsMarkers() {
        let rendered = MarkdownRenderer.render("## helm\n\n- **音标**：/hɛlm/\n- `kubectl` 命令")
        let text = rendered.string
        XCTAssertFalse(text.contains("##"))
        XCTAssertFalse(text.contains("**"))
        XCTAssertTrue(text.contains("音标：/hɛlm/"))
        XCTAssertTrue(text.contains("• "))
    }

    /// 行内代码用等宽字体，粗体用粗体字体（弹窗侧的「怎么画」）
    func test_rendererAppliesInlineStyles() {
        let rendered = MarkdownRenderer.render("**粗**与`窄`")
        var boldTraits: NSFontTraitMask?
        var mono = false
        rendered.enumerateAttribute(.font, in: NSRange(location: 0, length: rendered.length)) { value, range, _ in
            guard let font = value as? NSFont else { return }
            let substring = (rendered.string as NSString).substring(with: range)
            if substring == "粗" {
                boldTraits = NSFontManager.shared.traits(of: font)
            }
            if substring == "窄" {
                mono = font.isFixedPitch || NSFontManager.shared.traits(of: font).contains(.fixedPitchFontMask)
            }
        }
        XCTAssertTrue(boldTraits?.contains(.boldFontMask) ?? false, "粗体片段应为粗体字体")
        XCTAssertTrue(mono, "行内代码应为等宽字体")
    }

    /// 标题比正文更大更粗
    func test_rendererHeadingIsLargerThanBody() {
        let rendered = MarkdownRenderer.render("# 标题\n正文")
        var sizes: [CGFloat] = []
        rendered.enumerateAttribute(.font, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let font = value as? NSFont { sizes.append(font.pointSize) }
        }
        XCTAssertEqual(sizes.max(), MarkdownRenderer.fontSize + 4)
        XCTAssertEqual(sizes.min(), MarkdownRenderer.fontSize)
    }

    /// 链接保留可点属性与 url
    func test_rendererKeepsLinkAttribute() {
        let rendered = MarkdownRenderer.render("见 [文档](https://helm.sh)")
        var found: URL?
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let url = value as? URL { found = url }
        }
        XCTAssertEqual(found?.absoluteString, "https://helm.sh")
    }

    /// 空输入渲染成空串（调用方不必特判）
    func test_rendererHandlesEmptyInput() {
        XCTAssertEqual(MarkdownRenderer.render("").string, "")
        XCTAssertEqual(MarkdownRenderer.render("   ").string, "")
    }

    /// 纯文本（系统词典结果）原样渲染
    func test_rendererKeepsPlainText() {
        let rendered = MarkdownRenderer.render("helm | /hɛlm/ | 舵")
        XCTAssertTrue(rendered.string.contains("helm | /hɛlm/ | 舵"))
    }

    // MARK: - 行内转义（用户原文回显）

    /// 转义方与解析方必须配套：转义后的行内标记只当字面字符，反斜杠本身不进入结果。
    /// 没有解析侧支持，转义既挡不住成对标记（行内代码只要后面还有反引号就成段），
    /// 又会在正文里多出一个可见的反斜杠。
    func test_escapedInlineMarkersStayLiteral() {
        let source = "**粗** `code` [x](y) \\ 路径"
        let segments = MarkdownDocument.inlineSegments(MarkdownRenderer.escapingInline(source))

        XCTAssertTrue(
            segments.allSatisfy { $0.style == .normal },
            "转义后不得再产生强调 / 行内代码 / 链接片段：\(segments)"
        )
        XCTAssertEqual(segments.map(\.text).joined(), source, "内容必须一字不差，转义符不得残留")
    }

    /// 反斜杠后跟的不是行内标记字符时按普通文字保留，绝不吞字符（Windows 路径、LaTeX 片段都常见）
    func test_backslashBeforePlainCharacterStaysLiteral() {
        XCTAssertEqual(MarkdownDocument.inlineSegments("C:\\Users").map(\.text).joined(), "C:\\Users")
        XCTAssertEqual(MarkdownDocument.inlineSegments("结尾\\").map(\.text).joined(), "结尾\\")
    }

    /// m3：失败提示回显的选中文本含行内元字符时，渲染后不得产生强调 / 行内代码 / 链接
    @MainActor
    func test_failureOriginalRendersUserTextLiterally() {
        let raw = "**粗体** _斜体_ `code` [链接](https://example.com)"
        let rendered = MarkdownRenderer.render("原文：\(AppDelegate.failureOriginal(raw))")

        var hasLink = false
        var hasEmphasisOrCode = false
        rendered.enumerateAttributes(in: NSRange(location: 0, length: rendered.length)) { attributes, _, _ in
            if attributes[.link] != nil { hasLink = true }
            if let font = attributes[.font] as? NSFont {
                let traits = NSFontManager.shared.traits(of: font)
                if traits.contains(.boldFontMask)
                    || font.isFixedPitch
                    || traits.contains(.fixedPitchFontMask) {
                    hasEmphasisOrCode = true
                }
            }
        }

        XCTAssertFalse(hasLink, "原文里的链接标记不得被解析成可点链接")
        XCTAssertFalse(hasEmphasisOrCode, "原文里的 ** / _ / ` 不得被解析成强调或行内代码")
        XCTAssertTrue(rendered.string.contains("**粗体**"), "实际：\(rendered.string)")
        XCTAssertTrue(rendered.string.contains("_斜体_"), "实际：\(rendered.string)")
        XCTAssertTrue(rendered.string.contains("`code`"), "实际：\(rendered.string)")
        XCTAssertTrue(rendered.string.contains("[链接](https://example.com)"), "实际：\(rendered.string)")
        XCTAssertFalse(rendered.string.contains("\\"), "转义用的反斜杠不得残留成可见字符")
    }
}
import AppKit
import XCTest

@testable import ClickToKnow

/// 快捷词换行布局（纯逻辑）：单行、恰好换行、单个 chip 超宽、空列表。
/// 抽成纯函数是为了不开 GUI 就能锁住「文字被截 / 间距错位」这类视觉回归。
final class ChipFlowMetricsTests: XCTestCase {
    private let spacing: CGFloat = 8
    private let chipHeight: CGFloat = 24

    /// 空列表：没有任何 frame，高度 0（面板据此收起快捷词区）
    func testEmptySizes() {
        let metrics = ChipFlowMetrics.layout(sizes: [], width: 400, spacing: spacing)
        XCTAssertTrue(metrics.frames.isEmpty)
        XCTAssertEqual(metrics.height, 0, accuracy: 0.01)
    }

    /// 宽度为 0（还没完成布局）：不摆放，避免把 chip 挤成 0 宽
    func testZeroWidth() {
        let metrics = ChipFlowMetrics.layout(
            sizes: [NSSize(width: 100, height: chipHeight)], width: 0, spacing: spacing
        )
        XCTAssertTrue(metrics.frames.isEmpty)
        XCTAssertEqual(metrics.height, 0, accuracy: 0.01)
    }

    /// 单行：按「上一块宽 + 间距」依次右排，首行贴容器顶部（AppKit 原点在左下）
    func testSingleRow() {
        let sizes = [
            NSSize(width: 100, height: chipHeight),
            NSSize(width: 120, height: chipHeight),
        ]
        let metrics = ChipFlowMetrics.layout(sizes: sizes, width: 400, spacing: spacing)
        XCTAssertEqual(metrics.frames.count, 2)
        XCTAssertEqual(metrics.height, chipHeight, accuracy: 0.01)
        XCTAssertEqual(metrics.frames[0].origin.x, 0, accuracy: 0.01)
        XCTAssertEqual(metrics.frames[1].origin.x, 108, accuracy: 0.01)
        // 单行时两块都贴顶
        XCTAssertEqual(metrics.frames[0].origin.y, 0, accuracy: 0.01)
        XCTAssertEqual(metrics.frames[1].origin.y, 0, accuracy: 0.01)
    }

    /// 恰好等于容器宽：仍算同一行（判定是「超出才换行」，不是「等于就换行」）
    func testExactlyFitsKeepsOneRow() {
        let sizes = [
            NSSize(width: 100, height: chipHeight),
            NSSize(width: 100, height: chipHeight),
        ]
        let exact = ChipFlowMetrics.layout(sizes: sizes, width: 208, spacing: spacing)
        XCTAssertEqual(exact.height, chipHeight, accuracy: 0.01)
        XCTAssertEqual(exact.frames[1].origin.x, 108, accuracy: 0.01)

        let oneLess = ChipFlowMetrics.layout(sizes: sizes, width: 207, spacing: spacing)
        XCTAssertEqual(oneLess.height, chipHeight * 2 + spacing, accuracy: 0.01)
        // 第二行回到左边缘，并落到第一行下方一个间距处
        XCTAssertEqual(oneLess.frames[1].origin.x, 0, accuracy: 0.01)
        XCTAssertEqual(oneLess.frames[1].origin.y, 0, accuracy: 0.01)
        XCTAssertEqual(oneLess.frames[0].origin.y, chipHeight + spacing, accuracy: 0.01)
    }

    /// 单个 chip 宽过容器：宽度夹到容器宽（绘制侧据此截断文字），不越出面板
    func testOversizedChipClampsToWidth() {
        let metrics = ChipFlowMetrics.layout(
            sizes: [NSSize(width: 500, height: chipHeight)], width: 300, spacing: spacing
        )
        XCTAssertEqual(metrics.frames.count, 1)
        XCTAssertEqual(metrics.frames[0].width, 300, accuracy: 0.01)
        XCTAssertEqual(metrics.height, chipHeight, accuracy: 0.01)
    }

    /// 多行：总高 = 各行行高之和 + 间距，行高取该行最高的 chip
    func testMultipleRowsAccumulateHeight() {
        let sizes = [
            NSSize(width: 200, height: chipHeight),
            NSSize(width: 200, height: chipHeight),
            NSSize(width: 200, height: chipHeight + 4),
        ]
        let metrics = ChipFlowMetrics.layout(sizes: sizes, width: 300, spacing: spacing)
        XCTAssertEqual(metrics.frames.count, 3)
        XCTAssertEqual(metrics.height, chipHeight * 2 + (chipHeight + 4) + spacing * 2, accuracy: 0.01)
    }
}

/// 面板尺寸常量：`resizePanel` 的总高公式与视图约束共用这些值，
/// 这里固定住它们，改动常量时若忘了同步公式会被用例挡住。
final class FollowUpPanelMetricsTests: XCTestCase {
    func testPanelMetrics() {
        XCTAssertEqual(FollowUpPanelMetrics.width, 460)
        XCTAssertEqual(FollowUpPanelMetrics.inset, 18)
        // 三个分区自带上内边距，主栈贴面板边缘：这里为 0，改动时别忘了同步 resizePanel 的公式
        XCTAssertEqual(FollowUpPanelMetrics.topInset, 0)
        XCTAssertEqual(FollowUpPanelMetrics.bottomInset, 0)
        XCTAssertEqual(FollowUpPanelMetrics.inputHeight, 72)
        XCTAssertEqual(FollowUpPanelMetrics.transcriptHeight, 300)
    }

    /// 正文宽度 = 面板宽 - 左右留白（输入区与回答区排版都依赖它）
    func testContentWidth() {
        XCTAssertEqual(FollowUpPanelMetrics.contentWidth, 424, accuracy: 0.01)
    }
}

/// 输入框排版几何（回归）：文本视图与文本容器宽度必须钉在输入框自身宽度上。
/// 一旦文本视图被撑宽，整行就不再换行、文字在输入框右边缘被裁掉（实机反馈）。
final class InputBoxGeometryTests: XCTestCase {
    private let boxWidth: CGFloat = 424
    private let longText = String(repeating: "这是一段很长的追问内容用来测试换行。", count: 8)

    private func makeBox() -> InputBox {
        let box = InputBox(frame: NSRect(x: 0, y: 0, width: boxWidth, height: FollowUpPanelMetrics.inputHeight))
        box.needsLayout = true
        box.layoutSubtreeIfNeeded()
        return box
    }

    /// 长文本在容器宽度内折行：任何一行都不得超出文本容器宽度
    func testLongTextWrapsInsideBox() {
        let box = makeBox()
        box.textView.string = longText
        box.needsLayout = true
        box.layoutSubtreeIfNeeded()

        XCTAssertEqual(box.textView.frame.width, boxWidth, accuracy: 0.5)
        let containerWidth = box.textView.textContainer?.containerSize.width ?? 0
        XCTAssertEqual(containerWidth, boxWidth - box.textView.textContainerInset.width * 2, accuracy: 0.5)
        let metrics = lineMetrics(of: box.textView)
        XCTAssertGreaterThan(metrics.lines, 1, "长文本应折成多行")
        XCTAssertLessThanOrEqual(metrics.widest, containerWidth + 0.5, "任何一行都不得超出容器宽度")
    }

    /// 回归：文本视图 / 文本容器被外部撑宽后，下一次布局必须拉回输入框宽度并按新宽度重排
    func testDriftedWidthIsPulledBackAndRelaidOut() {
        let box = makeBox()
        box.textView.string = longText
        box.needsLayout = true
        box.layoutSubtreeIfNeeded()

        // 模拟漂移：文本视图与文本容器一起被撑到两倍宽（旧实现下这个状态会一直留着）
        box.textView.setFrameSize(NSSize(width: boxWidth * 2, height: box.textView.frame.height))
        box.textView.textContainer?.containerSize = NSSize(
            width: boxWidth * 2 - box.textView.textContainerInset.width * 2,
            height: .greatestFiniteMagnitude
        )
        box.textView.layoutManager?.ensureLayout(for: box.textView.textContainer!)
        box.needsLayout = true
        box.layoutSubtreeIfNeeded()

        XCTAssertEqual(box.textView.frame.width, boxWidth, accuracy: 0.5)
        let containerWidth = box.textView.textContainer?.containerSize.width ?? 0
        XCTAssertEqual(containerWidth, boxWidth - box.textView.textContainerInset.width * 2, accuracy: 0.5)
        let metrics = lineMetrics(of: box.textView)
        XCTAssertGreaterThan(metrics.lines, 1, "拉回宽度后必须重新折行")
        XCTAssertLessThanOrEqual(metrics.widest, containerWidth + 0.5, "重排后不得留下超出容器宽度的旧行")
    }

    /// 文本比输入框高时文本视图跟着变高（超出部分在框内滚动），不能停在输入框高度
    func testTextViewGrowsWithContent() {
        let box = makeBox()
        box.textView.string = longText
        box.needsLayout = true
        box.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(box.textView.frame.height, FollowUpPanelMetrics.inputHeight)
    }

    /// 程序化写入（点快捷词填入长提示词）同样要同步几何：直接改 string 不触发 didChangeText
    func testProgrammaticWriteSyncsGeometryWithoutLayout() {
        let box = makeBox()
        box.setText(longText)

        let containerWidth = box.textView.textContainer?.containerSize.width ?? 0
        let metrics = lineMetrics(of: box.textView)
        XCTAssertGreaterThan(metrics.lines, 1, "填入的长提示词应折成多行")
        XCTAssertLessThanOrEqual(metrics.widest, containerWidth + 0.5, "任何一行都不得超出容器宽度")
        XCTAssertGreaterThan(box.textView.frame.height, FollowUpPanelMetrics.inputHeight)
    }

    /// 逐行统计行片段数与最宽行（与绘制同源：直接问排版管理器）
    private func lineMetrics(of textView: NSTextView) -> (lines: Int, widest: CGFloat) {
        guard let container = textView.textContainer, let manager = textView.layoutManager else {
            return (0, 0)
        }
        manager.ensureLayout(for: container)
        var lines = 0
        var widest: CGFloat = 0
        var glyph = 0
        while glyph < manager.numberOfGlyphs {
            var range = NSRange()
            let rect = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            widest = max(widest, rect.width)
            lines += 1
            glyph = max(glyph + 1, NSMaxRange(range))
        }
        return (lines, widest)
    }
}

/// 头部「选中的内容」单行摘要（纯函数）：加引号、折叠空白、空选区兜底、tooltip 限长。
final class FollowUpSelectionPreviewTests: XCTestCase {
    func testHeadlineQuotesSelection() {
        XCTAssertEqual(FollowUpSelectionPreview.headline("hello world"), "「hello world」")
    }

    /// 换行 / 制表 / 连续空格折叠成单个空格：头部永远只有一行
    func testHeadlineCollapsesWhitespace() {
        XCTAssertEqual(
            FollowUpSelectionPreview.headline("第一行\n第二行\t内容   多余"),
            "「第一行 第二行 内容 多余」"
        )
    }

    func testEmptySelectionFallsBack() {
        XCTAssertEqual(FollowUpSelectionPreview.headline("   \n\t "), "（未选中内容）")
    }

    /// 超长选区也只产出一行（截断交给 label），面板高度不随选区长度变化
    func testLongSelectionStaysSingleLine() {
        let long = String(repeating: "很长", count: 500)
        let headline = FollowUpSelectionPreview.headline(long)
        XCTAssertFalse(headline.contains("\n"))
        XCTAssertTrue(headline.hasPrefix("「"))
        XCTAssertTrue(headline.hasSuffix("」"))
    }

    func testTooltipKeepsFullTextUntilLimit() {
        let exact = String(repeating: "字", count: 600)
        XCTAssertEqual(FollowUpSelectionPreview.tooltip(exact), exact)
        let over = String(repeating: "字", count: 601)
        XCTAssertEqual(FollowUpSelectionPreview.tooltip(over), exact + "…")
    }
}

/// 对话气泡尺寸（纯函数）：短句单行、长句折行、超宽夹到比例上限、空文本仍占一行高。
/// 气泡是手写 frame 排版，尺寸算错就会「文字被气泡裁掉 / 气泡横穿整个对话区」。
final class ChatBubbleMetricsTests: XCTestCase {
    private let maxWidth: CGFloat = 400

    /// 短句：文字区宽度要比 NSString 裸测量宽（覆盖 NSTextField 的折行阈值），高度 = 一行 + 上下内边距
    func testShortTextStaysSingleLine() {
        let text = "为什么？"
        let bareWidth = ceil((text as NSString).size(withAttributes: [.font: ChatBubbleMetrics.font]).width)
        let size = ChatBubbleMetrics.size(for: text, maxWidth: maxWidth)
        XCTAssertGreaterThan(
            size.width - ChatBubbleMetrics.padding.width * 2,
            bareWidth,
            "文字区宽度必须覆盖 NSTextField 的实际单行需求，否则最后几个字会折行后被高度裁掉"
        )
        let lineHeight = ceil(ChatBubbleMetrics.font.ascender - ChatBubbleMetrics.font.descender)
        XCTAssertEqual(size.height, lineHeight + ChatBubbleMetrics.padding.height * 2, accuracy: 0.01)
    }

    /// 回归：中文长句曾因气泡宽度恰好等于 NSString 裸测量而折行，末尾两个字被整行裁掉
    func testBubbleWidthFitsRealSingleLineMeasurement() {
        let text = "这个开发工具怎么样，有什么功能值得使用"
        let size = ChatBubbleMetrics.size(for: text, maxWidth: 408)
        let textWidth = size.width - ChatBubbleMetrics.padding.width * 2
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = ChatBubbleMetrics.font
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        let bounds = NSRect(x: 0, y: 0, width: textWidth, height: 10_000)
        let measured = label.cell!.cellSize(forBounds: bounds)
        let lineHeight = ceil(ChatBubbleMetrics.font.ascender - ChatBubbleMetrics.font.descender)
        XCTAssertEqual(measured.height, lineHeight, accuracy: 0.01, "气泡文字区应容纳整句单行")
        XCTAssertGreaterThanOrEqual(size.height, measured.height + ChatBubbleMetrics.padding.height * 2)
    }

    /// 长句：宽度夹到比例上限，高度随折行增长
    func testLongTextWrapsAtRatioLimit() {
        let text = String(repeating: "多轮追问的上下文也要回传给模型。", count: 20)
        let size = ChatBubbleMetrics.size(for: text, maxWidth: maxWidth)
        XCTAssertEqual(size.width, floor(maxWidth * ChatBubbleMetrics.maxWidthRatio), accuracy: 0.01)
        let singleLine = ChatBubbleMetrics.size(for: "短句", maxWidth: maxWidth).height
        XCTAssertGreaterThan(size.height, singleLine, "折行后应比单行高")
    }

    /// 空文本：仍按一行高 + 内边距给尺寸，不允许出现 0 高气泡
    func testEmptyTextKeepsOneLineHeight() {
        let size = ChatBubbleMetrics.size(for: "", maxWidth: maxWidth)
        let lineHeight = ceil(ChatBubbleMetrics.font.ascender - ChatBubbleMetrics.font.descender)
        XCTAssertEqual(size.height, lineHeight + ChatBubbleMetrics.padding.height * 2, accuracy: 0.01)
        XCTAssertEqual(size.width, ChatBubbleMetrics.padding.width * 2, accuracy: 0.01, "空文本只占内边距宽度")
    }
}

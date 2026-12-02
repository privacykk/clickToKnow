import AppKit
import XCTest

@testable import ClickToKnow

/// 对话记录区的滚动跟随策略（纯 AppKit 几何，不显示任何窗口）：
/// 流式增量只在用户停在底部时自动跟随，新提问总是滚到底，轮次之间间距加大。
@MainActor
final class ChatTranscriptScrollTests: XCTestCase {
    private var transcript: ChatTranscriptView!
    private var clipView: NSClipView!

    override func setUp() {
        super.setUp()
        transcript = ChatTranscriptView(frame: NSRect(
            x: 0, y: 0,
            width: FollowUpPanelMetrics.contentWidth,
            height: FollowUpPanelMetrics.transcriptHeight
        ))
        clipView = (transcript.subviews.first { $0 is NSScrollView } as? NSScrollView)?.contentView
        XCTAssertNotNil(clipView, "对话区内部应是滚动区")
    }

    /// 足够超出可视高度的长回答
    private func longAnswer(lines: Int) -> String {
        (1...lines).map { "第 \($0) 行：Trae 是一款 AI 原生 IDE，支持 Artifacts 核查。" }
            .joined(separator: "\n\n")
    }

    /// 可视区距文档底部的距离（0 即滚到底）
    private var distanceToBottom: CGFloat {
        clipView.documentView!.frame.height - clipView.bounds.maxY
    }

    func test_streamingFollowsOnlyWhileUserStaysAtBottom() {
        transcript.appendQuestion("有什么")
        let answer = transcript.beginAnswer()
        answer.render(markdown: longAnswer(lines: 40))
        transcript.scrollToBottom()
        XCTAssertTrue(transcript.sticksToBottom, "初始状态应处于跟随")
        XCTAssertLessThanOrEqual(abs(distanceToBottom), ChatTranscriptView.bottomTolerance, "长回答应滚到底")

        // 模拟用户往上翻看上一轮
        clipView.scroll(to: .zero)
        XCTAssertFalse(transcript.sticksToBottom, "离开底部后应停止跟随")
        answer.render(markdown: longAnswer(lines: 80))
        transcript.scrollToBottom()
        XCTAssertEqual(clipView.bounds.minY, 0, "用户翻看上方时，流式增量不该把视图拽回底部")

        // 翻回底部附近：恢复跟随
        transcript.scrollToBottom(force: true)
        XCTAssertTrue(transcript.sticksToBottom, "回到底部应恢复跟随")
        answer.render(markdown: longAnswer(lines: 120))
        transcript.scrollToBottom()
        XCTAssertLessThanOrEqual(abs(distanceToBottom), ChatTranscriptView.bottomTolerance, "恢复跟随后的增量应继续贴底")
    }

    func test_newQuestionAlwaysScrollsToBottom() {
        transcript.appendQuestion("有什么")
        let first = transcript.beginAnswer()
        first.render(markdown: longAnswer(lines: 40))
        transcript.scrollToBottom()
        clipView.scroll(to: .zero)
        XCTAssertFalse(transcript.sticksToBottom)

        transcript.appendQuestion("再展开讲讲")
        XCTAssertTrue(transcript.sticksToBottom, "新提问应重新贴底并恢复跟随")
        XCTAssertLessThanOrEqual(abs(distanceToBottom), ChatTranscriptView.bottomTolerance)
    }

    func test_turnSpacingSeparatesPreviousAnswerFromNextQuestion() {
        transcript.appendQuestion("有什么")
        let first = transcript.beginAnswer()
        first.render(markdown: longAnswer(lines: 3))
        transcript.appendQuestion("再展开讲讲")
        let second = transcript.beginAnswer()
        second.render(markdown: longAnswer(lines: 3))
        transcript.layoutSubtreeIfNeeded()

        let stack = first.superview as! NSStackView
        let views = stack.arrangedSubviews
        // 第二个问题气泡：它与上一轮回答之间应是加大的轮次间距
        let question = views.last { $0 is ChatQuestionRow }!
        // 轮次边界：上一轮回答 → 新问题用加大间距；问题 → 本轮回答仍是默认行内间距
        XCTAssertEqual(Self.verticalGap(from: first, to: question, in: stack), ChatTranscriptView.turnSpacing, accuracy: 0.5)
        XCTAssertEqual(Self.verticalGap(from: question, to: second, in: stack), stack.spacing, accuracy: 0.5)
    }

    /// 同一父视图内上下相邻两个视图之间的空白（按父视图坐标系方向计算）
    private static func verticalGap(from upper: NSView, to lower: NSView, in parent: NSView) -> CGFloat {
        parent.isFlipped ? lower.frame.minY - upper.frame.maxY : upper.frame.minY - lower.frame.maxY
    }
}

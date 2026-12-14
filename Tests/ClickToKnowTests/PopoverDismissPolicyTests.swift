import XCTest

@testable import ClickToKnow

/// 结果弹窗「点击外部是否关闭」的纯判定。
///
/// 回归点：查询加载 / 流式输出进行中时，用户点一下别的窗口（鼠标失焦）不应把弹窗关掉——
/// 那会把正在生成的长文本翻译打断并取消请求。判定抽成 `ResultPopover.shouldDismiss`
/// 后不必真的创建 NSPanel 即可覆盖。
@MainActor
final class PopoverDismissPolicyTests: XCTestCase {
    private func decide(
        isPinned: Bool = false,
        isReceivingOutput: Bool = false,
        companionHoldsOpen: Bool = false,
        clickedWindowNumber: Int = 99,
        panelWindowNumber: Int = 1,
        companionWindowNumbers: [Int] = []
    ) -> Bool {
        ResultPopover.shouldDismiss(
            isPinned: isPinned,
            isReceivingOutput: isReceivingOutput,
            companionHoldsOpen: companionHoldsOpen,
            clickedWindowNumber: clickedWindowNumber,
            panelWindowNumber: panelWindowNumber,
            companionWindowNumbers: companionWindowNumbers
        )
    }

    /// 空闲态点外部：关闭
    func testOutsideClickClosesWhenIdle() {
        XCTAssertTrue(decide())
    }

    /// 点在弹窗自身或伴随的追问面板上都不算「点外部」
    func testClickOnPanelOrCompanionDoesNotClose() {
        XCTAssertFalse(decide(clickedWindowNumber: 1, panelWindowNumber: 1))
        XCTAssertFalse(decide(clickedWindowNumber: 7, companionWindowNumbers: [7]))
    }

    /// 核心回归：输出进行中（加载或流式）点外部不关闭
    func testOutputInProgressBlocksOutsideClick() {
        XCTAssertFalse(decide(isReceivingOutput: true))
        XCTAssertFalse(decide(isReceivingOutput: true, clickedWindowNumber: 5))
    }

    /// 输出结束后（结果落地）恢复「点外部即关」
    func testAfterOutputFinishesOutsideClickClosesAgain() {
        XCTAssertFalse(decide(isReceivingOutput: true))
        XCTAssertTrue(decide(isReceivingOutput: false))
    }

    /// 钉住 / 追问面板常驻的既有豁免不被新判定破坏
    func testPinnedAndCompanionHoldStillBlockOutsideClick() {
        XCTAssertFalse(decide(isPinned: true))
        XCTAssertFalse(decide(companionHoldsOpen: true))
    }

    /// 三个豁免条件任一成立都不关（组合场景：流式输出 + 追问常驻）
    func testAnyBlockingConditionIsEnough() {
        XCTAssertFalse(decide(isPinned: true, isReceivingOutput: true, companionHoldsOpen: true))
    }
}
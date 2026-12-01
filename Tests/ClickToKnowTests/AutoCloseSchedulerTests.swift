import XCTest

@testable import ClickToKnow

/// 自动关闭倒计时（评审问题 7）：悬停必须真的冻结倒计时，
/// 而流式内容更新不得把冻结覆盖掉。
@MainActor
final class AutoCloseSchedulerTests: XCTestCase {
    /// 记录延时任务；`cancel` 只清掉未触发项
    private final class FakeTimer: AutoCloseTimer {
        private(set) var scheduled: [(delay: TimeInterval, work: () -> Void)] = []
        private(set) var cancelCount = 0
        private(set) var firedCount = 0

        func cancel() {
            cancelCount += 1
            scheduled.removeAll()
        }

        func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
            scheduled.append((delay, work))
        }

        /// 触发最早挂起的任务（模拟倒计时到点）
        func fire() {
            guard !scheduled.isEmpty else { return }
            let next = scheduled.removeFirst()
            firedCount += 1
            next.work()
        }
    }

    private var timer: FakeTimer!
    private var scheduler: AutoCloseScheduler!
    private var fired = false

    override func setUp() {
        super.setUp()
        timer = FakeTimer()
        scheduler = AutoCloseScheduler(timer: timer, duration: 15)
        fired = false
        scheduler.onFire = { [unowned self] in self.fired = true }
    }

    /// 正常倒计时：到点触发关闭
    func test_firesWhenTimerExpires() {
        scheduler.restart(duration: 15)
        XCTAssertEqual(timer.scheduled.count, 1)
        XCTAssertEqual(timer.scheduled.first?.delay, 15)
        timer.fire()
        XCTAssertTrue(fired)
    }

    /// 悬停冻结：进入悬停后不得存在未触发的倒计时
    func test_hoverCancelsCountdown() {
        scheduler.restart(duration: 15)
        scheduler.hoverChanged(true)
        XCTAssertTrue(scheduler.isHovering)
        XCTAssertTrue(timer.scheduled.isEmpty, "悬停期间不应有未触发的倒计时")
    }

    /// 核心回归：悬停期间内容更新（restart）不得重新排定倒计时。
    /// 旧实现在每个流式增量都 show() → 重排定时器，于是悬停冻结被逐帧覆盖。
    func test_restartWhileHoveringDoesNotArm() {
        scheduler.restart(duration: 25)
        scheduler.hoverChanged(true)
        for _ in 0..<10 {
            scheduler.restart(duration: 25) // 模拟 10 个流式增量
        }
        XCTAssertTrue(timer.scheduled.isEmpty, "悬停中的内容更新不得恢复倒计时")
        XCTAssertTrue(scheduler.isHovering)
    }

    /// 移开鼠标后重新计时，且沿用最新时限
    func test_unhoverResumesWithLatestDuration() {
        scheduler.restart(duration: 15)
        scheduler.hoverChanged(true)
        scheduler.restart(duration: 25) // 悬停期间换成了更长的时限
        scheduler.hoverChanged(false)
        XCTAssertFalse(scheduler.isHovering)
        XCTAssertEqual(timer.scheduled.count, 1)
        XCTAssertEqual(timer.scheduled.first?.delay, 25)
    }

    /// 重复进入/离开不重复排定（mouseEntered 可能多次触发）
    func test_repeatedHoverEventsAreIdempotent() {
        scheduler.restart(duration: 15)
        scheduler.hoverChanged(true)
        scheduler.hoverChanged(true)
        XCTAssertTrue(timer.scheduled.isEmpty)

        scheduler.hoverChanged(false)
        scheduler.hoverChanged(false)
        XCTAssertEqual(timer.scheduled.count, 1, "离开只应排一次")
    }

    /// 关闭弹窗后清理计时，不得再触发 onFire
    func test_invalidateStopsFiring() {
        scheduler.restart(duration: 15)
        scheduler.invalidate()
        XCTAssertTrue(timer.scheduled.isEmpty)
        timer.fire() // 没东西可触发
        XCTAssertFalse(fired)
    }

    /// 加载态不限时：不排自动关闭，结果落地后才按阅读时限计时。
    /// 回归点：旧实现给加载态排了 25s 兜底，慢速流式查询会被提前关掉并取消请求。
    func test_indefiniteRestartArmsNothingUntilResultLands() {
        scheduler.restart(duration: nil)
        XCTAssertTrue(timer.scheduled.isEmpty, "加载态不得排自动关闭")
        XCTAssertNil(scheduler.duration)

        scheduler.hoverChanged(true)
        scheduler.hoverChanged(false)
        XCTAssertTrue(timer.scheduled.isEmpty, "不限时展示移开鼠标后也不应开始计时")

        scheduler.restart(duration: 15)
        XCTAssertEqual(timer.scheduled.count, 1)
        XCTAssertEqual(timer.scheduled.first?.delay, 15)
        timer.fire()
        XCTAssertTrue(fired)
    }

    func test_pinSurvivesMouseExitAndUnpinRestartsCountdown() {
        scheduler.restart(duration: 15)
        scheduler.setPinned(true)
        scheduler.hoverChanged(true)
        scheduler.hoverChanged(false)
        XCTAssertTrue(timer.scheduled.isEmpty)
        scheduler.setPinned(false)
        XCTAssertEqual(timer.scheduled.first?.delay, 15)
        scheduler.invalidate()
        scheduler.hoverChanged(true)
        scheduler.hoverChanged(false)
        XCTAssertTrue(timer.scheduled.isEmpty)
    }

    /// 追问面板打开期间（被伴随窗口按住）：鼠标不在释义弹窗上，倒计时不得把释义连同追问一起关掉；
    /// 面板关闭后按最新时限重新计时。重复 setHeld(true) 不产生额外排定。
    func test_holdPreventsArmingAndReleaseResumes() {
        scheduler.restart(duration: 15)
        scheduler.setHeld(true)
        scheduler.setHeld(true) // 重复打开请求是幂等的
        XCTAssertTrue(scheduler.isHeld)
        XCTAssertTrue(timer.scheduled.isEmpty, "按住期间不应排定倒计时")

        // 追问流式回答期间鼠标进出释义弹窗、释义内容也可能刷新：都不得恢复倒计时
        scheduler.hoverChanged(true)
        scheduler.hoverChanged(false)
        scheduler.restart(duration: 25)
        XCTAssertTrue(timer.scheduled.isEmpty, "按住中的内容更新不得恢复倒计时")

        scheduler.setHeld(false)
        XCTAssertFalse(scheduler.isHeld)
        XCTAssertEqual(timer.scheduled.count, 1, "松手只应排一次")
        XCTAssertEqual(timer.scheduled.first?.delay, 25, "沿用最新时限")
        timer.fire()
        XCTAssertTrue(fired)
    }

    /// 按住期间关闭弹窗：isHeld 必须随 invalidate 复位，否则下次展示的释义永远不会自动关闭
    func test_invalidateResetsHold() {
        scheduler.restart(duration: 15)
        scheduler.setHeld(true)
        scheduler.invalidate()
        XCTAssertFalse(scheduler.isHeld)

        scheduler.restart(duration: 15)
        XCTAssertEqual(timer.scheduled.count, 1, "重新展示后倒计时应正常排定")
    }

    /// 悬停与按住叠加：鼠标同时停在释义弹窗上时，两者任一解除都不能单独恢复倒计时
    func test_holdAndHoverReleaseIndependently() {
        scheduler.restart(duration: 15)
        scheduler.setHeld(true)
        scheduler.hoverChanged(true)

        scheduler.hoverChanged(false) // 鼠标移开，但追问面板还开着
        XCTAssertTrue(timer.scheduled.isEmpty, "仍在按住，不得排定")

        scheduler.setHeld(false) // 追问面板关闭
        XCTAssertEqual(timer.scheduled.count, 1)
    }
}

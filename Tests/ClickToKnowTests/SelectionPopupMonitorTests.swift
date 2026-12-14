import AppKit
import XCTest

@testable import ClickToKnow

/// 划词触发引擎（`SelectionPopupMonitor`）状态机单测，对应规格 T7 与 R2 全集。
///
/// 全部经注入的假 Environment / 假 AX 读取器 / 假延时调度器驱动：不安装真实全局鼠标监听、
/// 不查真实辅助功能授权、不读真实前台应用、不碰剪贴板与网络，因此用例完全确定、可重复。
/// 时间维度同样不依赖真实时钟——延迟任务由 `FakeScheduler` 收纳后手动「推进」。
@MainActor
final class SelectionPopupMonitorTests: XCTestCase {
    // MARK: - 测试替身

    /// 记录型延时调度器：把 (延迟, 工作) 收起来，由用例显式推进，
    /// 这样「防抖期间不触发 / 延迟到期才触发」都能在不等待真实时间的前提下断言。
    private final class FakeScheduler: DelayScheduling {
        private(set) var pending: [(delay: TimeInterval, work: () -> Void)] = []

        /// 已排队任务的延迟值（用于断言触发延迟恒为 `SelectionPopupMonitor.triggerDelay`）
        var delays: [TimeInterval] { pending.map { $0.delay } }

        func schedule(after delay: TimeInterval, _ work: @escaping () -> Void) {
            pending.append((delay, work))
        }

        /// 依次执行当前所有到期任务并清空：模拟「时间推进到所有延迟都已到期」。
        /// 先整体摘出再执行，避免任务内部再次排程时被同一次推进重复执行。
        func runPending() {
            let due = pending
            pending.removeAll()
            for item in due { item.work() }
        }
    }

    /// 假 AX 读取器：`results` 按调用顺序逐次消费，`onRead` 用来模拟「读取期间用户切走应用 /
    /// 进入安全输入态」这类必须在展示前复核的副作用。
    private final class FakeReader: SelectionReading {
        var results: [AXSelectionReader.Result?] = []
        private(set) var readCount = 0
        var onRead: (() -> Void)?

        func read() async -> AXSelectionReader.Result? {
            readCount += 1
            onRead?()
            return results.isEmpty ? nil : results.removeFirst()
        }
    }

    // MARK: - 夹具

    /// 鼠标按下起点（屏幕坐标；与 `environment.mouseLocation()` 各自独立，后者由用例单独设置）
    private let pressPoint = NSPoint(x: 100, y: 200)

    private var reader: FakeReader!
    private var scheduler: FakeScheduler!
    /// 触发回调收到的四元组（文本 / 选区矩形 / 前后文 / 抬起点）
    private var triggers: [(text: String, rect: NSRect?, context: String?, point: NSPoint)] = []

    // 可变环境：默认「一切正常且允许触发」，每个用例只改自己关心的那一项。
    // 用可变属性而不是闭包常量，才能表达「读取期间状态变了」这种时序。
    private var accessibilityTrusted = true
    private var secureInput = false
    private var frontmostPID: pid_t? = 4242
    private var frontmostBundleID: String? = "com.example.editor"
    private var blacklist: Set<String> = ["com.1password.1password"]
    private var mouseLocation = NSPoint(x: 640, y: 480)
    private var popupEnabled = true
    private var minLength = 2
    private var ownBundleID: String? = "com.example.clicktoknow"

    // 假事件源记录：安装次数 / 移除次数 / 当前安装的 handler（可直接投喂 MouseSequenceEvent）
    private var installCount = 0
    private var removalCount = 0
    private var installedHandler: ((MouseSequenceEvent) -> Void)?

    override func setUp() {
        super.setUp()
        reader = FakeReader()
        scheduler = FakeScheduler()
        triggers = []
        accessibilityTrusted = true
        secureInput = false
        frontmostPID = 4242
        frontmostBundleID = "com.example.editor"
        blacklist = ["com.1password.1password"]
        mouseLocation = NSPoint(x: 640, y: 480)
        popupEnabled = true
        minLength = 2
        ownBundleID = "com.example.clicktoknow"
        installCount = 0
        removalCount = 0
        installedHandler = nil
    }

    // MARK: - 构造

    /// 假环境：`Environment.live` 的每一项都换成测试可控实现。
    /// **`installMouseMonitor` 必须覆盖**——它来自 `.live` 时是 NSEvent 全局监听，
    /// 单测里装上就会把测试进程挂到系统级事件流上（必须避免）。
    private func makeEnvironment() -> SelectionPopupMonitor.Environment {
        var environment = SelectionPopupMonitor.Environment.live
        environment.isAccessibilityTrusted = { [unowned self] in self.accessibilityTrusted }
        environment.isSecureInputEnabled = { [unowned self] in self.secureInput }
        environment.frontmostBundleID = { [unowned self] in self.frontmostBundleID }
        environment.frontmostPID = { [unowned self] in self.frontmostPID }
        environment.blacklistedBundleIDs = { [unowned self] in self.blacklist }
        environment.mouseLocation = { [unowned self] in self.mouseLocation }
        environment.isEnabled = { [unowned self] in self.popupEnabled }
        environment.minLength = { [unowned self] in self.minLength }
        environment.ownBundleID = { [unowned self] in self.ownBundleID }
        environment.installMouseMonitor = { [unowned self] handler in
            self.installCount += 1
            self.installedHandler = handler
            // 移除句柄只记录次数：生产实现里的 MonitorRemoval 自身幂等，
            // 重复移除不该发生（`stop()` 用 removeMouseMonitor 判空来保证）
            return { [unowned self] in
                self.removalCount += 1
                self.installedHandler = nil
            }
        }
        return environment
    }

    /// 每个用例独立构造 monitor，避免触发代际 / 暂停态互相串味
    private func makeMonitor() -> SelectionPopupMonitor {
        let monitor = SelectionPopupMonitor(
            environment: makeEnvironment(),
            reader: reader,
            scheduler: scheduler
        )
        monitor.onTrigger = { [unowned self] text, rect, context, point in
            self.triggers.append((text, rect, context, point))
        }
        return monitor
    }

    // MARK: - 动作辅助

    /// 让出主 actor，等内部 `Task { await reader.read() }` 收尾。
    /// `beginTrigger` 用 Task 异步收口 AX 读取，假读取器虽然在主 actor 上同步返回，
    /// 但 Task 体本身要等当前同步片结束后才会被调度；测试里没有其它并发工作，
    /// 固定次数 yield 即可确定地跑到 `finish(...)`（比 sleep 快且不引入真实时间依赖）。
    private func drainMainActor() async {
        for _ in 0..<32 { await Task.yield() }
    }

    /// 推进所有到期延迟任务，并把异步读取的收口跑完
    private func advanceAndDrain() async {
        scheduler.runPending()
        await drainMainActor()
    }

    /// 走一次完整的合格序列：按下 → 拖拽 ≥ 阈值 → 抬起（clickCount = 1）
    private func performDragSelect(
        on monitor: SelectionPopupMonitor,
        from start: NSPoint? = nil,
        delta: CGFloat = 10
    ) {
        let start = start ?? pressPoint
        let end = NSPoint(x: start.x + delta, y: start.y)
        monitor.mouseDown(at: start, clickCount: 1)
        monitor.mouseDragged(to: end)
        monitor.mouseUp(at: end, clickCount: 1)
    }

    // MARK: - 1. 单击不触发（R2.1）

    /// 普通单击（无位移、clickCount = 1）：既不排延迟任务也不读 AX，
    /// 这是「点按钮 / 点空白处绝不弹窗」的最基本保证。
    func testSingleClickDoesNotScheduleOrTrigger() async {
        let monitor = makeMonitor()
        monitor.start()

        monitor.mouseDown(at: pressPoint, clickCount: 1)
        monitor.mouseUp(at: pressPoint, clickCount: 1)

        XCTAssertTrue(scheduler.pending.isEmpty, "单击不应排任何防抖延迟任务")
        await drainMainActor()
        XCTAssertTrue(triggers.isEmpty, "单击不得触发划词弹窗")
        XCTAssertEqual(reader.readCount, 0, "单击连 AX 都不该读")
    }

    /// 只有 down/up、clickCount = 1 且无位移：与单击同形态，仍不触发
    /// （规格把「双击选词」单列为合格条件，单击在任何形态下都不合格）。
    func testSingleClickWithOnlyDownAndUpDoesNotTrigger() async {
        let monitor = makeMonitor()
        monitor.start()

        monitor.mouseDown(at: pressPoint, clickCount: 1)
        monitor.mouseUp(at: NSPoint(x: pressPoint.x + 1, y: pressPoint.y + 1), clickCount: 1)

        XCTAssertTrue(scheduler.pending.isEmpty, "1pt 抖动视同单击，不应排延迟任务")
    }

    // MARK: - 2. 拖拽触发（R2.1）

    /// 拖拽 ≥ 5pt 抬起：排一个 0.2s 防抖任务；推进后回调拿到原文、选区矩形、前后文，
    /// 且抬起点是 `environment.mouseLocation()` 的值（弹窗无选区矩形时以它为锚）。
    func testDragSelectionTriggersWithTextRectContextAndMouseUpPoint() async {
        let rect = NSRect(x: 120, y: 210, width: 88, height: 20)
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: rect, context: "kubectl 是一个命令行工具")]
        mouseLocation = NSPoint(x: 208, y: 208)
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)

        XCTAssertEqual(scheduler.pending.count, 1, "合格序列应排恰好一个防抖任务")
        XCTAssertEqual(scheduler.delays.first, SelectionPopupMonitor.triggerDelay, "防抖延迟应为 0.2s")
        XCTAssertEqual(SelectionPopupMonitor.triggerDelay, 0.2, "规格固定 200ms，常量被改动即需同步验收")
        XCTAssertTrue(triggers.isEmpty, "防抖延迟未推进前绝不能触发")

        await advanceAndDrain()

        XCTAssertEqual(triggers.count, 1)
        XCTAssertEqual(triggers.first?.text, "Kubernetes")
        XCTAssertEqual(triggers.first?.rect, rect, "选区矩形应原样交给弹窗定位")
        XCTAssertEqual(triggers.first?.context, "kubectl 是一个命令行工具")
        XCTAssertEqual(triggers.first?.point, mouseLocation, "抬起点取自 environment.mouseLocation()")
    }

    // MARK: - 3. 阈值边界（R2.1：位移 ≥ 5pt）

    /// 位移 4pt < 5pt：不够格，不排延迟任务
    func testDragBelowThresholdDoesNotTrigger() async {
        let monitor = makeMonitor()
        monitor.start()
        let end = NSPoint(x: pressPoint.x + 4, y: pressPoint.y)
        monitor.mouseDown(at: pressPoint, clickCount: 1)
        monitor.mouseDragged(to: end)
        monitor.mouseUp(at: end, clickCount: 1)

        XCTAssertTrue(scheduler.pending.isEmpty, "4pt 位移未达 5pt 阈值")
        await drainMainActor()
        XCTAssertTrue(triggers.isEmpty)
    }

    /// 位移恰好 5pt：达到阈值（判定是 >=），应触发
    func testDragAtThresholdTriggers() async {
        reader.results = [AXSelectionReader.Result(text: "helm", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()
        let end = NSPoint(x: pressPoint.x + 5, y: pressPoint.y)
        monitor.mouseDown(at: pressPoint, clickCount: 1)
        monitor.mouseDragged(to: end)
        monitor.mouseUp(at: end, clickCount: 1)

        XCTAssertEqual(scheduler.pending.count, 1, "位移恰好 5pt 判定为拖选")
        await advanceAndDrain()
        XCTAssertEqual(triggers.count, 1)
    }

    /// 极快甩选：只有 down/up 两个事件、没有中间的 dragged，凭抬起点位移也识别为拖选
    /// （真实事件流里快速拖动可能丢掉 dragged 事件，不能因此漏触发）。
    func testFastSwipeWithoutDragEventTriggers() async {
        reader.results = [AXSelectionReader.Result(text: "swift", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()
        let end = NSPoint(x: pressPoint.x + 40, y: pressPoint.y + 30)
        monitor.mouseDown(at: pressPoint, clickCount: 1)
        monitor.mouseUp(at: end, clickCount: 1)

        XCTAssertEqual(scheduler.pending.count, 1, "只有 down/up 也不能漏掉甩选")
        await advanceAndDrain()
        XCTAssertEqual(triggers.count, 1)
        XCTAssertEqual(triggers.first?.text, "swift")
    }

    // MARK: - 4. 双击触发（R2.1：clickCount ≥ 2）

    /// up 的 clickCount == 2 且无位移：双击选词，应触发
    func testDoubleClickTriggers() async {
        reader.results = [AXSelectionReader.Result(text: "word", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()
        // 双击的第二次按下 clickCount = 2，抬起同样是 2（AppKit 事件口径）
        monitor.mouseDown(at: pressPoint, clickCount: 2)
        monitor.mouseUp(at: pressPoint, clickCount: 2)

        XCTAssertEqual(scheduler.pending.count, 1, "双击选词是合格序列")
        await advanceAndDrain()
        XCTAssertEqual(triggers.count, 1)
        XCTAssertEqual(triggers.first?.text, "word")
    }

    // MARK: - 5. 防抖作废旧触发（R2.5）

    /// 第一序列合格后延迟未推进，紧接着完成第二序列：两次推进只能用最后一次的文本，
    /// 且只触发一次（代际校验，与快捷键主路径 readToken 同语义）。
    func testNewSequenceInvalidatesEarlierPendingTrigger() async {
        // 只备一份结果：旧序列在延迟到期时就被代际校验丢掉（不读 AX），
        // 只有最新序列会真正读一次，这里准备的文本即「第二次」的文本。
        reader.results = [AXSelectionReader.Result(text: "第二次", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        XCTAssertEqual(scheduler.pending.count, 1)
        // 第二次序列：时间上还在前一次的防抖窗口内
        performDragSelect(on: monitor, from: NSPoint(x: 300, y: 300))
        XCTAssertEqual(scheduler.pending.count, 2, "两次合格序列各排一个任务")

        await advanceAndDrain()

        XCTAssertEqual(triggers.count, 1, "旧序列必须被新序列作废，只能弹一次")
        XCTAssertEqual(triggers.first?.text, "第二次", "生效的应是最新一次序列的文本")
        XCTAssertEqual(reader.readCount, 1, "作废的旧触发连 AX 都不该读")
    }

    // MARK: - 6. 最小字数（R2.4 / R1.5）

    /// 少于最小字数：静默不触发（AX 已读取，靠字数过滤，不打扰用户）
    func testTextShorterThanMinLengthDoesNotTrigger() async {
        minLength = 3
        reader.results = [AXSelectionReader.Result(text: "ab", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertEqual(reader.readCount, 1, "字数判定在 AX 读取之后，因此确实读了一次")
        XCTAssertTrue(triggers.isEmpty, "2 字符 < 最小字数 3，不得弹窗")
    }

    /// 恰好等于最小字数：应触发（判定是 >=）
    func testTextAtMinLengthTriggers() async {
        minLength = 3
        reader.results = [AXSelectionReader.Result(text: "abc", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertEqual(triggers.count, 1, "3 字符 == 最小字数 3，应触发")
    }

    /// 空串：静默不触发
    func testEmptySelectionDoesNotTrigger() async {
        reader.results = [AXSelectionReader.Result(text: "", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "空文本不得弹窗")
    }

    /// 纯空白（空格 + 换行 + tab）：去空白后为空，静默不触发
    func testWhitespaceOnlySelectionDoesNotTrigger() async {
        reader.results = [AXSelectionReader.Result(text: " \n\t  ", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "纯空白文本按空文本处理")
    }

    /// 最小字数实时读取：两次触发之间改小，下一次立刻生效（R1.5 要求无需重启）。
    /// 这里用同一个 monitor 连续三次触发，正是为了证明配置没有在 init 时被缓存。
    func testMinLengthChangeTakesEffectOnNextTrigger() async {
        minLength = 2
        reader.results = [
            AXSelectionReader.Result(text: "ab", rect: nil, context: nil),
            AXSelectionReader.Result(text: "ab", rect: nil, context: nil),
            AXSelectionReader.Result(text: "hello", rect: nil, context: nil),
        ]
        let monitor = makeMonitor()
        monitor.start()

        // 第一次：minLength = 2，2 字符合格
        performDragSelect(on: monitor)
        await advanceAndDrain()
        XCTAssertEqual(triggers.count, 1, "最小字数 2 时 2 字符应触发")

        // 调大到 4：同样 2 字符立刻不再合格
        minLength = 4
        performDragSelect(on: monitor)
        await advanceAndDrain()
        XCTAssertEqual(triggers.count, 1, "最小字数调大后下一次触发立即生效")

        // 调到 5：5 字符合格
        minLength = 5
        performDragSelect(on: monitor)
        await advanceAndDrain()
        XCTAssertEqual(triggers.count, 2, "5 字符满足新的最小字数 5")
        XCTAssertEqual(triggers.last?.text, "hello")
    }

    // MARK: - 7. 五重抑制 + 本应用自身（R2.2）

    /// 开关关闭：即使事件序列合格，前置检查第一项就退出，且不读 AX
    func testDisabledSwitchSuppressesTrigger() async {
        popupEnabled = false
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        XCTAssertEqual(scheduler.pending.count, 1, "开关值在延迟到期时才判定，任务仍会先排上")
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "开关关闭时不得弹窗")
        XCTAssertEqual(reader.readCount, 0, "抑制路径不得读 AX")
    }

    /// 暂停取词：事件进来直接忽略，不排任务、不读 AX（R1.7：与快捷键同一生效口径）
    func testPausedStateSuppressesTrigger() async {
        let monitor = makeMonitor()
        monitor.start()
        monitor.setPaused(true)
        XCTAssertTrue(monitor.isPaused)

        performDragSelect(on: monitor)

        XCTAssertTrue(scheduler.pending.isEmpty, "暂停期间按下事件被丢弃，不排防抖任务")
        await drainMainActor()
        XCTAssertTrue(triggers.isEmpty)
        XCTAssertEqual(reader.readCount, 0)
    }

    /// 未授予辅助功能权限：AX 必然读不到，静默跳过（R1.4 不在每次划选取提示）
    func testUntrustedAccessibilitySuppressesTrigger() async {
        accessibilityTrusted = false
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "未授权时不得弹窗")
        XCTAssertEqual(reader.readCount, 0, "未授权不该发起 AX 读取")
    }

    /// 安全输入态（密码框等）：读都不读
    func testSecureInputSuppressesTrigger() async {
        secureInput = true
        reader.results = [AXSelectionReader.Result(text: "password", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "安全输入态绝不弹窗")
        XCTAssertEqual(reader.readCount, 0)
    }

    /// 黑名单应用（密码管理器等）：连 AX 都不读
    func testBlacklistedAppSuppressesTrigger() async {
        frontmostBundleID = "com.1password.1password"
        reader.results = [AXSelectionReader.Result(text: "secret", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "黑名单应用永不抓取")
        XCTAssertEqual(reader.readCount, 0)
    }

    /// 本应用自身（设置窗口 / 历史窗口）：用户在自己界面里划词不弹窗
    func testOwnAppSuppressesTrigger() async {
        frontmostBundleID = ownBundleID
        reader.results = [AXSelectionReader.Result(text: "配置项", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "本应用自身窗口里划词不得弹窗")
        XCTAssertEqual(reader.readCount, 0)
    }

    // MARK: - 8. AX 失败静默（R2.3）

    /// AX 读取返回 nil（不支持 AX / 超时 / 失败）：静默不弹窗
    func testNilSelectionDoesNotTrigger() async {
        reader.results = [nil]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertEqual(reader.readCount, 1)
        XCTAssertTrue(triggers.isEmpty, "AX 读不到选区时静默放弃，不弹错误提示")
    }

    // MARK: - 9. 展示前复核（R2.6）

    /// 读取期间前台应用 pid 变化：展示前复核拦截
    func testFrontmostPIDChangeDuringReadCancelsTrigger() async {
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        // 模拟「AX 读取耗时的几百毫秒里用户切到了另一个应用」
        reader.onRead = { [unowned self] in self.frontmostPID = 9999 }
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "读取期间切换前台应用，复核必须放弃本次触发")
    }

    /// 读取期间前台 bundleID 变化（pid 不变，例如同进程换了窗口语义）：同样拦截
    func testBundleIDChangeDuringReadCancelsTrigger() async {
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        reader.onRead = { [unowned self] in self.frontmostBundleID = "com.example.other" }
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "bundleID 变化同样算切换前台应用")
    }

    /// 读取期间前台切到黑名单应用：复核拦截（即使预检查时它还不在黑名单）
    func testBlacklistSwitchDuringReadCancelsTrigger() async {
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        reader.onRead = { [unowned self] in self.frontmostBundleID = "com.1password.1password" }
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "读取期间切进黑名单应用，复核必须放弃")
    }

    /// 读取期间进入安全输入态：复核拦截（读取开始后才点进密码框）
    func testSecureInputDuringReadCancelsTrigger() async {
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        reader.onRead = { [unowned self] in self.secureInput = true }
        monitor.start()

        performDragSelect(on: monitor)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "读取期间进入安全输入态，复核必须放弃")
    }

    // MARK: - 10. 生命周期（T7 #9 / R1.3）

    /// `stop()` 之后事件不再响应：不排延迟任务、不触发。
    /// 同时验证 `stop()` 幂等：重复调用只移除一次监听。
    func testEventsIgnoredAfterStop() async {
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()
        XCTAssertTrue(monitor.isMonitoring)

        monitor.stop()
        XCTAssertFalse(monitor.isMonitoring)
        monitor.stop()
        XCTAssertEqual(removalCount, 1, "stop() 幂等：重复调用不得重复移除监听")

        // 停止后迟到的事件必须被丢弃（真实监听移除后也可能有在途回调）
        performDragSelect(on: monitor)
        XCTAssertTrue(scheduler.pending.isEmpty, "停止后按下事件不启动新序列")
        await drainMainActor()
        XCTAssertTrue(triggers.isEmpty)
        XCTAssertEqual(reader.readCount, 0)
    }

    /// `start()` 幂等：重复调用不叠加监听；事件源回调能正确路由到状态机
    func testStartIsIdempotentAndRoutesEvents() async {
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()
        monitor.start()
        XCTAssertEqual(installCount, 1, "start() 幂等：重复调用不叠加监听")

        // 经假事件源（而非直接调状态机）走一遍序列，覆盖 handle(event) 的分发
        let handler = installedHandler
        XCTAssertNotNil(handler, "start() 必须把事件处理器交给事件源")
        handler?(.down(point: pressPoint, clickCount: 1))
        handler?(.dragged(point: NSPoint(x: pressPoint.x + 12, y: pressPoint.y)))
        handler?(.up(point: NSPoint(x: pressPoint.x + 12, y: pressPoint.y), clickCount: 1))

        await advanceAndDrain()
        XCTAssertEqual(triggers.count, 1, "事件源投喂的合格序列应触发")
    }

    // MARK: - 11. 暂停作废已排队触发（R1.7 / R6.2）

    /// 合格序列已排队、延迟未推进时暂停：延迟到期也必须作废，
    /// 否则「暂停即静默」会漏出一次弹窗。
    func testPauseInvalidatesQueuedTrigger() async {
        reader.results = [AXSelectionReader.Result(text: "Kubernetes", rect: nil, context: nil)]
        let monitor = makeMonitor()
        monitor.start()

        performDragSelect(on: monitor)
        XCTAssertEqual(scheduler.pending.count, 1, "暂停前已排上防抖任务")

        monitor.setPaused(true)
        await advanceAndDrain()

        XCTAssertTrue(triggers.isEmpty, "暂停必须作废已排队的触发")
        XCTAssertEqual(reader.readCount, 0)

        // 恢复后应立即可用（R1.7）
        monitor.setPaused(false)
        performDragSelect(on: monitor)
        await advanceAndDrain()
        XCTAssertEqual(triggers.count, 1, "恢复后新的合格序列正常触发")
    }
}
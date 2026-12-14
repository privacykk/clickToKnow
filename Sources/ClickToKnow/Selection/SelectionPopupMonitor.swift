import AppKit
import Carbon.HIToolbox

// 本文件是「划词弹窗」的触发引擎：只做「鼠标划选序列识别 → 防抖 → AX 直读 → 隐私抑制 → 交回调」，
// 不展示任何 UI、不发起查询（弹窗由 SelectionPopupPanel 负责，编排由 AppDelegate 负责）。
//
// **永不触碰剪贴板**：自动路径只用 AX 直读选区，不模拟 ⌘C，因此天然规避了快捷键主路径
// 曾经修复过的整类竞态——剪贴板快照/恢复窗口被第二次查询当成用户原始内容、用户手动复制
// 被误当成选词、恢复延迟导致内容串味等。本文件不 import 任何剪贴板能力，
// 也不调用 ClipboardManager / NSPasteboard；即使 AX 读不到选区也只静默放弃（R2.3）。
//
// 只监听鼠标三事件（down/dragged/up），**不监听键盘**：键盘选区（Shift+方向键、⌘A 等）
// 因而不可能触发划词弹窗（R2.7），键盘流用户继续走全局快捷键主路径。
//
// 监听生命周期由开关严格对应（开 = 装、关 = 拆，见 AppDelegate），本类内部再做一层幂等保护：
// 重复 `start()` 不叠加监听，重复 `stop()` 不重复移除。

/// 一次鼠标事件序列里的单个事件（屏幕坐标，AppKit 左下原点）
enum MouseSequenceEvent {
    /// 左键按下（`clickCount` 为 1 表示单击，2 表示双击的第二次按下）
    case down(point: NSPoint, clickCount: Int)
    /// 左键拖拽中
    case dragged(point: NSPoint)
    /// 左键抬起（`clickCount` ≥ 2 表示这是一次双击/多击选词的收尾）
    case up(point: NSPoint, clickCount: Int)
}

extension MouseSequenceEvent {
    /// 从 AppKit 事件映射：只认本引擎关心的三种类型，其余返回 nil。
    /// 坐标取 `NSEvent.mouseLocation`（屏幕坐标）而不是 `locationInWindow`：全局监听拿到的
    /// 事件不属于本进程任何窗口，`locationInWindow` 的口径在多屏 / 缩放场景下并不可靠。
    init?(event: NSEvent) {
        let point = NSEvent.mouseLocation
        switch event.type {
        case .leftMouseDown:
            self = .down(point: point, clickCount: event.clickCount)
        case .leftMouseDragged:
            self = .dragged(point: point)
        case .leftMouseUp:
            self = .up(point: point, clickCount: event.clickCount)
        default:
            return nil
        }
    }
}

/// 鼠标序列事件源：单测注入手动事件序列，不安装真实全局监听
/// （真实监听需要辅助功能授权，还会把测试进程挂到系统级事件流上）。
protocol MouseSequenceMonitoring {
    /// 安装监听并返回**幂等**的移除句柄：重复调用句柄不得抛错、也不得误删别的监听
    func install(handler: @escaping (MouseSequenceEvent) -> Void) -> () -> Void
}

extension MouseSequenceMonitoring {
    /// 适配成 `Environment` 需要的注入闭包（生产 / 单测两种事件源都只需换这一处）
    var installer: (@escaping (MouseSequenceEvent) -> Void) -> () -> Void {
        { handler in self.install(handler: handler) }
    }
}

/// 生产实现：NSEvent 全局鼠标监听。
/// 全局监收听不到本进程窗口内的事件（那由本地监听负责），这正好是我们要的口径——
/// 划词总是发生在别的应用里，本应用自身还会被前置检查按 bundleID 额外拦掉。
struct GlobalMouseSequenceMonitor: MouseSequenceMonitoring {
    func install(handler: @escaping (MouseSequenceEvent) -> Void) -> () -> Void {
        let token = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { event in
            // 全局监听的回调发生在主线程（AppKit 事件分发），状态机只记几个标记，
            // 既不跳队列也不加锁：跳队列反而会让 down/dragged/up 的先后顺序变得不确定。
            guard let sequence = MouseSequenceEvent(event: event) else { return }
            handler(sequence)
        }
        let removal = MonitorRemoval(token: token)
        return { removal.remove() }
    }
}

/// 幂等移除句柄：`stop()` 会被多条路径重复调用（关开关、暂停、退出应用），
/// 同一个 token 反复 removeMonitor 没有意义，也可能误伤别的监听。
private final class MonitorRemoval {
    private var token: Any?

    init(token: Any?) {
        self.token = token
    }

    func remove() {
        guard let token else { return }
        self.token = nil
        NSEvent.removeMonitor(token)
    }
}

/// 划词触发引擎：识别「按下 → 拖拽 ≥ 5pt → 抬起」或「抬起时 clickCount ≥ 2（双击选词）」的
/// 鼠标序列，防抖 200ms 后用 AX 直读前台应用选区，把「文本 + 选区矩形 + 前后文 + 鼠标抬起点」
/// 交给 `onTrigger`。单击、打字、拖窗口都不会触发。
///
/// 职责边界：不展示 UI、不发起查询、不读写剪贴板。任何抑制 / 失败路径都**静默**处理
/// （只写 debug 日志且不含选中文本），从不弹错误提示（R1.4 / R2.2 / R2.3：自动路径不打扰用户）。
@MainActor
final class SelectionPopupMonitor {
    /// mouse-up 后的防抖延迟：给目标应用一点时间把选区落定，同时把连续划词合并成最后一次
    static let triggerDelay: TimeInterval = 0.2
    /// 判定「拖拽」的最小位移（点）。小于它且 clickCount = 1 的序列一律视为普通点击
    static let dragThreshold: CGFloat = 5

    /// 触发回调：选中文本、选区矩形（可为 nil）、前后文（可为 nil）、鼠标抬起点（屏幕坐标，
    /// 无选区矩形时作为弹窗定位锚）。回调在主 actor 上同步调用。
    var onTrigger: ((String, NSRect?, String?, NSPoint) -> Void)?

    /// 系统依赖注入点：单测替换后不触碰真实授权、安全输入态、前台应用与全局监听。
    /// 刻意自包含（不引用 `SelectionMonitor.Environment`）：两条取词路径的环境各自演进，
    /// 共用一份会让「改快捷键主路径」牵动划词触发（规格要求 SelectionMonitor.swift 零改动）。
    struct Environment {
        /// 是否已授予辅助功能权限（未授权时 AX 读不到任何东西，直接静默放弃）
        var isAccessibilityTrusted: () -> Bool
        /// 是否处于安全输入态（密码框等）：此时绝不读取、绝不弹窗
        var isSecureInputEnabled: () -> Bool
        /// 前台应用 bundleID（读选区以及黑名单 / 本应用判定都用它）
        var frontmostBundleID: () -> String?
        /// 前台应用 pid：读取耗时期间用它复核「应用是否已切换」
        var frontmostPID: () -> pid_t?
        /// 生效黑名单（内置 + 用户自定义；密码 / 密钥管理类应用永不抓取）
        var blacklistedBundleIDs: () -> Set<String>
        /// 当前鼠标位置（屏幕坐标）：合格序列抬起时记录为弹窗定位锚
        var mouseLocation: () -> NSPoint
        /// 划词弹窗开关（每次判定实时读取，不缓存）
        var isEnabled: () -> Bool
        /// 最小字数（已收敛到 1…20；每次判定实时读取，拖滑杆立刻生效）
        var minLength: () -> Int
        /// 本应用 bundleID：划词发生在本应用自己的窗口里时一律忽略
        var ownBundleID: () -> String?
        /// 安装鼠标监听并返回移除句柄（生产实现 = NSEvent 全局监听；单测注入手动事件序列）
        var installMouseMonitor: (@escaping (MouseSequenceEvent) -> Void) -> () -> Void

        /// 生产实现：除事件源外全部来自系统 API 与 `AppConfig`
        static let live = Environment(
            isAccessibilityTrusted: { AXIsProcessTrusted() },
            isSecureInputEnabled: { IsSecureEventInputEnabled() },
            frontmostBundleID: { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
            frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
            blacklistedBundleIDs: { AppConfig.shared.blacklistedBundleIDs },
            mouseLocation: { NSEvent.mouseLocation },
            isEnabled: { AppConfig.shared.selectionPopupEnabled },
            minLength: { AppConfig.shared.selectionPopupMinLength },
            ownBundleID: { Bundle.main.bundleIdentifier },
            installMouseMonitor: GlobalMouseSequenceMonitor().installer
        )
    }

    /// 一次触发的目标应用快照：AX 读取完成后用它复核「还是不是同一个应用」。
    /// pid 与 bundleID 都记，任一可得项变化都算切换（有些应用会换 pid 重开窗口）。
    private struct Target {
        let pid: pid_t?
        let bundleID: String?
    }

    private let environment: Environment
    private let reader: SelectionReading
    private let scheduler: DelayScheduling

    /// 已安装监听的移除句柄；nil = 当前没有监听（`start()` 幂等就靠它判定）
    private var removeMouseMonitor: (() -> Void)?

    /// 暂停态：暂停期间收到的事件直接忽略，且已排队的延迟触发作废（避免恢复后突然弹窗）
    private(set) var isPaused = false

    /// 触发代际：新的合格序列 / 暂停 / 停止都会让它自增，延迟到期与读取完成时各校验一次。
    /// 语义与快捷键主路径的 `readToken` 相同：AX IPC 无法真正中断，只能丢弃过期结果。
    private var triggerToken = 0

    /// 当前按下的位置（nil = 没有进行中的按下）
    private var pressPoint: NSPoint?
    /// 本次按下后是否已发生超过阈值的位移
    private var didDrag = false

    /// 当前是否已安装监听（仅供测试与状态观察）
    var isMonitoring: Bool { removeMouseMonitor != nil }

    /// reader / scheduler 缺省为生产实现；默认参数在非隔离上下文求值，无法直接构造主 actor 实例，
    /// 因此在 init 体内补默认值。
    init(
        environment: Environment = .live,
        reader: SelectionReading? = nil,
        scheduler: DelayScheduling? = nil
    ) {
        self.environment = environment
        self.reader = reader ?? AXSelectionReaderAdapter()
        self.scheduler = scheduler ?? MainQueueDelayScheduler()
    }

    // MARK: - 生命周期

    /// 开始监听（幂等：重复调用不会叠加监听）。
    /// 装/拆由开关驱动（AppDelegate 监听配置变更后调用）；开关值本身在触发时还会再判一次，
    /// 覆盖「延迟到期前开关被关掉」这种在途情况。
    func start() {
        guard removeMouseMonitor == nil else { return }
        resetSequence()
        removeMouseMonitor = environment.installMouseMonitor { [weak self] event in
            self?.handle(event)
        }
        Log.selection.debug("划词监听已安装（鼠标 down/drag/up）")
    }

    /// 停止监听（幂等）：移除监听、清空按下状态、作废在途延迟触发与在途 AX 读取
    func stop() {
        removeMouseMonitor?()
        removeMouseMonitor = nil
        resetSequence()
        invalidatePendingTrigger()
        Log.selection.debug("划词监听已移除")
    }

    /// 暂停 / 恢复划词触发。暂停保留监听（事件进来直接忽略），但要作废已排队的延迟触发：
    /// 否则暂停前那次划词会在暂停后 200ms 弹出来，与「暂停即静默」的语义冲突（R1.7 / R6.2）。
    func setPaused(_ paused: Bool) {
        guard paused != isPaused else { return }
        isPaused = paused
        resetSequence()
        if paused {
            invalidatePendingTrigger()
            Log.selection.debug("划词触发已暂停，在途触发已作废")
        } else {
            Log.selection.debug("划词触发已恢复")
        }
    }

    // MARK: - 状态机入口（internal：单测直接驱动，不依赖事件源）

    /// 左键按下：记录按下点并清空拖拽标记。
    /// 只在**监听期间**接受事件（与事件源的真实行为一致）：`stop()` 之后迟到的按下不启动新序列，
    /// 这是「停止后不再响应」的可测保证；单测直接驱动状态机前需先 `start()` 装上假事件源。
    func mouseDown(at point: NSPoint, clickCount: Int) {
        guard isMonitoring, !isPaused else { return }
        pressPoint = point
        didDrag = false
    }

    /// 左键拖拽中：累积位移，一旦超过阈值就锁定「这是一次拖选」
    func mouseDragged(to point: NSPoint) {
        guard !isPaused, let press = pressPoint else { return }
        if Self.distance(from: press, to: point) >= Self.dragThreshold {
            didDrag = true
        }
    }

    /// 左键抬起：判定序列是否合格（拖选过，或抬起时 clickCount ≥ 2 即双击选词）。
    /// 合格才记录抬起点、进入防抖延迟；单击（无拖拽、clickCount = 1）一律不触发。
    func mouseUp(at point: NSPoint, clickCount: Int) {
        guard let press = pressPoint else {
            // 没有对应的按下事件（监听是手势中途装上的）：不当作选词，忽略这次抬起
            return
        }
        pressPoint = nil
        // 补一次位移判定：极快的甩选可能只送出 down/up 两个事件，
        // 没有中间 dragged 事件也能凭抬起点识别出这是拖选
        let dragged = didDrag || Self.distance(from: press, to: point) >= Self.dragThreshold
        didDrag = false
        guard !isPaused else { return }
        guard dragged || clickCount >= 2 else {
            Log.selection.debug("划词序列不合格（未拖拽且非多击），忽略")
            return
        }

        let mouseUpPoint = environment.mouseLocation()
        triggerToken += 1
        let token = triggerToken
        Log.selection.debug(
            "划词序列合格（拖拽=\(dragged)，点击次数=\(clickCount)），\(Int(Self.triggerDelay * 1000))ms 后读取选区"
        )
        scheduler.schedule(after: Self.triggerDelay) { [weak self] in
            self?.beginTrigger(token: token, mouseUpPoint: mouseUpPoint)
        }
    }

    /// 事件源回调 → 状态机入口。监听已移除时直接丢弃：
    /// 全局监听器移除后仍可能有已派发的事件（或在途的回调）迟到，不能让它启动新序列。
    private func handle(_ event: MouseSequenceEvent) {
        guard isMonitoring else { return }
        switch event {
        case let .down(point, clickCount):
            mouseDown(at: point, clickCount: clickCount)
        case let .dragged(point):
            mouseDragged(to: point)
        case let .up(point, clickCount):
            mouseUp(at: point, clickCount: clickCount)
        }
    }

    // MARK: - 触发流程（防御检查 → AX 读取 → 展示前复核）

    /// 防抖延迟到期：先校验代际，再跑前置检查，最后才发起一次 AX 读取
    private func beginTrigger(token: Int, mouseUpPoint: NSPoint) {
        guard token == triggerToken else {
            Log.selection.debug("划词触发已被新的序列取代，丢弃本次延迟触发")
            return
        }
        guard let target = preflight() else { return }
        // AX 读取是 async（IPC 在后台线程，主线程不阻塞）；读取完成后在 finish 里统一收口
        Task { [weak self] in
            guard let self else { return }
            let selection = await self.reader.read()
            self.finish(token: token, target: target, mouseUpPoint: mouseUpPoint, selection: selection)
        }
    }

    /// 前置检查：任一条不满足就静默放弃，返回 nil；全部通过则返回本次目标应用快照。
    /// 顺序按「越早能判定越早退出」排：配置 → 暂停 → 授权 → 安全输入 → 黑名单 → 本应用自身。
    private func preflight() -> Target? {
        // 开关实时读：延迟期间用户可能刚关掉开关（监听还没拆或恰好同帧）
        guard environment.isEnabled() else {
            Log.selection.debug("划词弹窗开关已关闭，跳过本次触发")
            return nil
        }
        guard !isPaused else {
            Log.selection.debug("取词处于暂停状态，跳过本次划词触发")
            return nil
        }
        // 无辅助功能授权时 AX 读取必然失败：静默跳过，不在每次划选取提示（R1.4）
        guard environment.isAccessibilityTrusted() else {
            Log.selection.debug("未授予辅助功能权限，跳过划词触发")
            return nil
        }
        // 安全输入态（密码框聚焦等）：为保护隐私不读、不弹
        guard !environment.isSecureInputEnabled() else {
            Log.selection.debug("系统处于安全输入态，跳过划词触发")
            return nil
        }
        let bundleID = environment.frontmostBundleID()
        if let bundleID {
            if environment.blacklistedBundleIDs().contains(bundleID) {
                Log.selection.debug("前台应用 \(bundleID) 在黑名单中，跳过划词触发")
                return nil
            }
            // 本应用自身（设置窗口、历史窗口等）里划词不弹窗：那是用户在看我们自己的界面
            if bundleID == environment.ownBundleID() {
                Log.selection.debug("前台应用是 ClickToKnow 自身，跳过划词触发")
                return nil
            }
        }
        return Target(pid: environment.frontmostPID(), bundleID: bundleID)
    }

    /// AX 读取完成后收口：代际校验 → 展示前复核 → 最小字数 → 交付回调。
    private func finish(token: Int, target: Target, mouseUpPoint: NSPoint, selection: AXSelectionReader.Result?) {
        // 读取期间出现新序列 / 暂停 / 停止：AX IPC 无法中断，只能丢掉这次结果
        guard token == triggerToken else {
            Log.selection.debug("划词读取期间序列已被取代，丢弃本次结果")
            return
        }
        guard let selection else {
            // AX 失败 / 超时（400ms 预算）/ 应用不支持 AX：静默不弹窗，用户可退回快捷键路径
            Log.selection.debug("AX 未读到选区，静默跳过划词弹窗")
            return
        }
        // 展示前复核（语义对齐主路径 revalidate，代码独立实现）：
        // 读取可能耗时数百毫秒，期间用户完全可能切走应用、点进密码框，或把目标加进黑名单
        guard revalidate(target: target) else { return }
        let trimmed = selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            Log.selection.debug("选中文本为空，静默跳过划词弹窗")
            return
        }
        // 最小字数每次实时读配置（grapheme 口径，与 AppConfig 读侧收敛保持同一入口）
        let minLength = environment.minLength()
        guard trimmed.count >= minLength else {
            Log.selection.debug("选中 \(trimmed.count) 字符，少于最小字数 \(minLength)，静默跳过划词弹窗")
            return
        }
        // 日志口径：只记长度与是否有选区矩形，**永不记录选中文本原文**
        Log.selection.debug("划词触发：\(trimmed.count) 字符，选区矩形\(selection.rect == nil ? "不可得（用鼠标位置定位）" : "已获得")")
        onTrigger?(selection.text, selection.rect, selection.context, mouseUpPoint)
    }

    /// 展示前复核：仍未进入安全输入态、前台仍未切到别的应用（pid 与 bundleID 都比）、仍未落入黑名单。
    /// 与快捷键主路径的 `revalidate` 同语义但各自实现：两条路径共享口径，不共享代码（不改 SelectionMonitor）。
    private func revalidate(target: Target) -> Bool {
        if environment.isSecureInputEnabled() {
            Log.selection.debug("读取期间进入安全输入态，取消本次划词触发")
            return false
        }
        // 前台 bundleID 只取一次：黑名单判定与「是否切换」判定必须看同一个瞬间的值
        let currentBundleID = environment.frontmostBundleID()
        if let currentBundleID, environment.blacklistedBundleIDs().contains(currentBundleID) {
            Log.selection.debug("读取期间前台应用切到黑名单应用 \(currentBundleID)，取消本次划词触发")
            return false
        }
        if let pid = target.pid, environment.frontmostPID() != pid {
            Log.selection.debug("读取期间前台应用已切换（pid 变化），取消本次划词触发")
            return false
        }
        if let bundleID = target.bundleID, currentBundleID != bundleID {
            Log.selection.debug("读取期间前台应用已切换（bundleID 变化），取消本次划词触发")
            return false
        }
        return true
    }

    // MARK: - 内部工具

    /// 作废在途触发：延迟到期与 AX 读取完成时都会因代际不符而丢弃
    private func invalidatePendingTrigger() {
        triggerToken += 1
    }

    /// 清空按下状态（停止 / 暂停 / 新一轮开始时调用，避免残留的按下点影响后续判定）
    private func resetSequence() {
        pressPoint = nil
        didDrag = false
    }

    /// 两点距离（判定拖拽阈值用；不引入任何几何/数学依赖）
    private static func distance(from start: NSPoint, to end: NSPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        return (dx * dx + dy * dy).squareRoot()
    }
}
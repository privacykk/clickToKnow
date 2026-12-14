import AppKit

/// 划词弹窗里可执行的动作。
///
/// 用「动作数组」而不是布尔开关传给弹窗：需求里预留了未来追加「搜索 / AI 搜索」这类
/// 打开网页的动作位（见 requirements.md「参考图界定」），届时只加一个 case 并给出
/// 按钮文案与图标即可，弹窗排版与联动逻辑无需改结构。
enum SelectionPopupAction {
    case translate
    case explain

    /// 按钮文案（界面语言固定中文，与项目其它 UI 一致）
    var buttonTitle: String {
        switch self {
        case .translate: return "翻译"
        case .explain: return "释义"
        }
    }

    /// 按钮图标（SF Symbols）：翻译用地球（跨语言），释义用书（词义 / 解释）
    var symbolName: String {
        switch self {
        case .translate: return "globe"
        case .explain: return "book"
        }
    }

    /// 图标的无障碍描述：图标按钮给 VoiceOver 一个明确的读法
    var accessibilityDescription: String {
        switch self {
        case .translate: return "翻译选中的文字"
        case .explain: return "解释选中的文字"
        }
    }
}

/// 划词操作条：无边框、不抢焦点的胶囊形浮动面板，只放动作按钮，不展示任何结果。
///
/// 与 `ResultPopover` 的分工：结果弹窗负责全部结果展示；本面板只是「触发入口」的一次性 UI，
/// 点击任一按钮后立刻收起，再由 AppDelegate 走既有查询链路（缓存 / 历史 / 追问语义不变）。
///
/// 设计要点与「为什么」：
/// - **纯 AppKit 手排布局 + 固定高度**：无边框窗口用 `systemLayoutSizeFitting` 测高有已知陷阱
///   （`NSStackView` 不支持，必须先给足高度再两次 `layoutSubtreeIfNeeded()` 才量得准，见 AGENTS.md）。
///   操作条只有一行按钮，高度固定 34pt、宽度按按钮数累加，既没有测量歧义，也不会引入
///   `NSHostingView`（SwiftUI 托管在无边框窗口里同样要处理首帧尺寸与测高，收益为零）。
/// - **不抢 key window、不激活本应用**：窗口子类把 `canBecomeKey` / `canBecomeMain` 锁成 false。
///   划词是「路过顺手点一下」的交互，一旦激活本应用就会把用户正在用的窗口挤到后面；
///   按钮自身实现 `acceptsFirstMouse` 保证窗口不是 key 时首次点击也立刻生效。
/// - **面板实例常驻复用**：`close()` 只 `orderOut` 不释放窗口，连续划词不重建窗口与按钮；
///   窗口对象由 AppDelegate 持有，生命周期与 App 一致。
@MainActor
final class SelectionPopupPanel: NSObject {
    /// 无操作自动关闭时长（秒）：操作条没有内容可读，停留过久只会变成遮挡
    static let autoCloseInterval: TimeInterval = 10

    /// 点击动作按钮：**先回调、再关闭**（顺序是契约，见 `handleButtonClick`）
    var onAction: ((SelectionPopupAction) -> Void)?
    /// 面板因任何原因关闭时回调一次（点击外部 / 按键 / 超时 / 切换应用 / 外部主动关闭）
    var onClose: (() -> Void)?

    /// 面板当前是否可见（`close()` 之后为 false）
    var isVisible: Bool { panel.isVisible }

    /// 面板窗口：胶囊容器直接作为 contentView，按钮是容器子视图
    private let panel: SelectionPopupWindow
    /// 胶囊容器：只负责「圆角 = 高度一半」的裁剪（材质背景与按钮都在里面，裁一层就够）
    private let container = NSView()
    /// 半透明材质背景：系统 popover 质感，亮暗外观自适应
    private let backdrop = NSVisualEffectView()
    /// 当前按钮行（每次 show 按 action 数组重建，见「替换语义」）
    private var buttons: [SelectionPopupButton] = []
    /// 点击弹窗外部的监听兜底（左键 + 右键按下）
    private var dismissMonitor: Any?
    /// 任意按键关闭的全局监听（含 Esc / ⌘C）
    private var keyMonitor: Any?
    /// 10 秒无操作定时器（close 时取消，show 时重排）
    private var autoCloseItem: DispatchWorkItem?
    /// 自动关闭代际号：取消后旧任务的 block 仍可能被派发执行，靠代际号兜底（见 `scheduleAutoClose`）
    private var autoCloseGeneration = 0
    /// 面板是否处于「已展示」状态：`close()` 的幂等判据。
    /// 刻意不直接用 `panel.isVisible`——窗口可见性可能被系统改掉（例如随前台应用隐藏），
    /// 那时监听器还在，却再也走不到移除分支，等于泄漏一套全局监听。
    private var isShowing = false
    /// 是否已登记前台应用切换观察者（登记与移除都幂等）
    private var isObservingWorkspace = false

    /// 组装面板与胶囊容器（不在初始化时展示、不启动 NSApplication）
    override init() {
        panel = SelectionPopupWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: SelectionPopupMetrics.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        // 面板配置与 ResultPopover 对齐：浮动层级、透明背景、自带阴影、失活不隐藏
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .ignoresCycle]
        panel.animationBehavior = .utilityWindow
        // 窗口对象常驻复用：只 orderOut，绝不让 AppKit 在关闭时释放它
        panel.isReleasedWhenClosed = false
        // 操作条不跟手拖动：位置每次 show 由选区重算，允许拖动会和重算互相打架
        panel.isMovableByWindowBackground = false

        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.autoresizingMask = [.width, .height]
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.frame = container.bounds
        backdrop.autoresizingMask = [.width, .height]
        container.addSubview(backdrop)
        panel.contentView = container
    }

    deinit {
        // 正常路径由 close() 注销；这里只兜底对象被释放时不留悬空观察者
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// 展示（或替换）操作条。
    ///
    /// 重复调用是**替换语义**：同一窗口实例，改按钮集合与位置，不叠加第二个窗口，
    /// 也不重建关闭全集（监听器安装本身幂等，已有就原样保留）。空数组表示没有可执行动作，
    /// 按替换语义直接收起，而不是留一个空胶囊。
    ///
    /// - Parameters:
    ///   - actions: 动作按钮集合（顺序即展示顺序：翻译在前）
    ///   - selectionRect: 选区矩形（屏幕坐标，AppKit 左下原点；AX 取不到时为 nil）
    ///   - fallbackAnchor: 无选区矩形时的定位锚点（鼠标抬起点，屏幕坐标）
    func show(actions: [SelectionPopupAction], selectionRect: NSRect?, fallbackAnchor: NSPoint) {
        guard !actions.isEmpty else {
            close()
            return
        }
        let size = rebuild(actions)
        layout(in: size)
        panel.setFrame(
            SelectionPopupPlacement.frame(size: size, selectionRect: selectionRect, anchor: fallbackAnchor),
            display: true
        )
        isShowing = true
        installCloseMonitors()
        // 每次 show 都重排「无操作 10 秒」：新一次划词就是新的无操作窗口
        scheduleAutoClose()
        // 同一实例，重复调用只是把已有窗口提到前面，不会出现两个操作条
        panel.orderFront(nil)
    }

    /// 关闭操作条（幂等）：拆掉关闭全集里的全部监听与定时器，并回调一次 `onClose`。
    ///
    /// 用「是否已展示」的自家状态做幂等判据：按钮回调里 AppDelegate 可能已经先关过一次
    /// （查询入口的 `close()` 兜底），重复调用既不再移除监听，也不会重复回调 `onClose`。
    func close() {
        guard isShowing else { return }
        isShowing = false
        removeCloseMonitors()
        cancelAutoClose()
        panel.orderOut(nil)
        onClose?()
    }

    // MARK: - 按钮行

    /// 按动作数组重建按钮行，返回胶囊尺寸（宽度按按钮数累加，高度固定）
    private func rebuild(_ actions: [SelectionPopupAction]) -> NSSize {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = actions.map { action in
            let button = SelectionPopupButton(action: action)
            button.target = self
            button.action = #selector(handleButtonClick(_:))
            container.addSubview(button)
            return button
        }
        let totalButtonWidth = buttons.reduce(0) { $0 + $1.preferredWidth }
        let totalSpacing = SelectionPopupMetrics.buttonSpacing * CGFloat(max(buttons.count - 1, 0))
        let width = SelectionPopupMetrics.outerInset * 2 + totalButtonWidth + totalSpacing
        return NSSize(width: ceil(width), height: SelectionPopupMetrics.height)
    }

    /// 按胶囊尺寸排按钮：左起逐个摆放，垂直居中于胶囊内部（纯手算，不用 Auto Layout）
    private func layout(in size: NSSize) {
        // 胶囊：圆角恒为高度一半，这是「胶囊」与「圆角矩形」的唯一区别
        container.layer?.cornerRadius = size.height / 2
        let buttonHeight = size.height - SelectionPopupMetrics.outerInset * 2
        var x = SelectionPopupMetrics.outerInset
        for button in buttons {
            button.frame = NSRect(
                x: x,
                y: SelectionPopupMetrics.outerInset,
                width: button.preferredWidth,
                height: buttonHeight
            )
            x += button.preferredWidth + SelectionPopupMetrics.buttonSpacing
        }
    }

    /// 按钮点击：**先回调、再关闭**，顺序固定。
    /// 回调里 AppDelegate 会立刻发起查询并在结果弹窗展示；若先关闭再回调，
    /// 外部 `onClose` 的清理逻辑（作废查询会话）可能与新查询的初始化互相覆盖。
    @objc private func handleButtonClick(_ sender: SelectionPopupButton) {
        let action = sender.actionKind
        onAction?(action)
        close()
    }

    // MARK: - 关闭全集

    /// 安装关闭全集（幂等）：点击外部 / 任意按键 / 超时 / 前台应用切换 / 外部主动 close。
    /// 重复 show 只补齐缺失的监听，不重复登记（否则同一次点击会触发多次 close）。
    private func installCloseMonitors() {
        if dismissMonitor == nil {
            dismissMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                guard let self else { return }
                // 全局监视器只收到「派发给其它应用」的事件，正常情况下点不到弹窗自身；
                // 这里再按窗口矩形兜底一次，将来若改用局部监视器也不会误关自己。
                guard !self.panel.frame.contains(NSEvent.mouseLocation) else { return }
                self.close()
            }
        }
        if keyMonitor == nil {
            keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
                // 任意键（含 Esc / ⌘C）都收起：面板是 nonactivating 的，原应用保持焦点，
                // 键盘事件根本不投递给本进程，只有全局监视器能感知到「用户开始打字了」。
                // 全局监视器不能消费事件，按键照常送达原应用（不影响用户输入）。
                self?.close()
            }
        }
        if !isObservingWorkspace {
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(workspaceDidActivate(_:)),
                name: NSWorkspace.didActivateApplicationNotification,
                object: nil
            )
            isObservingWorkspace = true
        }
    }

    /// 移除关闭全集（close 与 deinit 共用；全部操作幂等）
    private func removeCloseMonitors() {
        if let dismissMonitor {
            NSEvent.removeMonitor(dismissMonitor)
            self.dismissMonitor = nil
        }
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if isObservingWorkspace {
            NSWorkspace.shared.notificationCenter.removeObserver(
                self, name: NSWorkspace.didActivateApplicationNotification, object: nil
            )
            isObservingWorkspace = false
        }
    }

    /// 前台应用切换：用户已经切走，操作条描述的是「上一个应用里的选中内容」，立刻收起
    @objc private func workspaceDidActivate(_ notification: Notification) {
        close()
    }

    /// 排定「无操作 10 秒」自动关闭：每次 show 重排，close 取消。
    ///
    /// 用一次性 `DispatchWorkItem` 而不是 `Timer`：只延时一次，不需要挂在 RunLoop mode 上。
    /// 取消后旧任务的 block 仍可能已被派发执行，因此再加代际号校验——否则重新 show
    /// 之后，上一次的 10 秒任务会把新弹窗提前关掉（也是「show 可重置倒计时」的实现方式）。
    private func scheduleAutoClose() {
        cancelAutoClose()
        autoCloseGeneration &+= 1
        let generation = autoCloseGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.autoCloseGeneration == generation else { return }
            self.close()
        }
        autoCloseItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.autoCloseInterval, execute: item)
    }

    /// 取消自动关闭（同时推进代际号，让已派发的旧 block 失效）
    private func cancelAutoClose() {
        autoCloseGeneration &+= 1
        autoCloseItem?.cancel()
        autoCloseItem = nil
    }
}

// MARK: - 视觉常量

/// 操作条视觉常量：高度固定、宽度按按钮数累加。
/// 字号与间距全部取 `CTKFont` / `CTKSpacing` 既有档位，不新造数值。
private enum SelectionPopupMetrics {
    /// 胶囊固定高度：32–36pt 之间取中值，放得下一行 14pt 文字又不显笨重
    static let height: CGFloat = 34
    /// 胶囊内边距：按钮行与胶囊边缘的留白（也决定两端弧线的留白）
    static let outerInset: CGFloat = CTKSpacing.s
    /// 按钮之间的间距
    static let buttonSpacing: CGFloat = CTKSpacing.s
    /// 按钮内左右留白
    static let buttonPadding: CGFloat = CTKSpacing.m
    /// 图标与文字的间距（NSButton 自身还有一份最小间距，这里按此累加宽度、留少量余量即可）
    static let iconTextSpacing: CGFloat = CTKSpacing.s
}

// MARK: - 定位

/// 操作条定位算法（纯函数、无状态）：优先选区上方居中，上方放不下翻到下方，
/// 最后整体钳制到锚点所在屏幕的可见区域内（多屏各自钳制）。
///
/// 全部使用屏幕坐标（AppKit 左下原点），与 `AXSelectionReader` 返回的选区矩形同一坐标系。
@MainActor
private enum SelectionPopupPlacement {
    /// 操作条与选区 / 锚点的垂直间距（上下翻转都是 8pt）
    static let gap: CGFloat = 8

    /// 计算面板 frame。
    /// - Parameters:
    ///   - size: 面板尺寸
    ///   - selectionRect: 选区矩形（nil = AX 拿不到选区，改用鼠标抬起点定位）
    ///   - anchor: 无选区矩形时的锚点（鼠标抬起点，屏幕坐标）
    static func frame(size: NSSize, selectionRect: NSRect?, anchor: NSPoint) -> NSRect {
        // 无选区矩形时把锚点当作零尺寸矩形：上下翻转与水平居中逻辑无需分叉，一套算法两种输入
        let reference = selectionRect ?? NSRect(origin: anchor, size: .zero)
        // 用矩形中心 / 锚点找所在屏：多显示器下各自钳制，不会拿另一块屏的坐标当越界
        let visible = visibleFrame(containing: NSPoint(x: reference.midX, y: reference.midY))

        let above = reference.maxY + gap
        let below = reference.minY - gap - size.height
        let originY: CGFloat
        if above + size.height <= visible.maxY {
            // 上方放得下就用上方：操作条不遮住选区本身，也不挡鼠标抬起点
            originY = above
        } else if below >= visible.minY {
            // 选区贴近屏幕顶部（或屏幕太矮）：翻到选区下方
            originY = below
        } else {
            // 上下都放不下（选区几乎占满可见高度）：先按上方算，最后统一钳制到可见范围内
            originY = above
        }

        // 水平居中于选区 / 锚点后整体钳制：左右贴边时仍保持完整可见
        let x = max(visible.minX, min(reference.midX - size.width / 2, visible.maxX - size.width))
        let y = max(visible.minY, min(originY, visible.maxY - size.height))
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }

    /// 包含某点的屏幕可视区域（多屏按坐标找）；找不到时退回主屏，再无则给一个保守默认值
    private static func visibleFrame(containing point: NSPoint) -> NSRect {
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) {
            return screen.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    }
}

// MARK: - 私有视图

/// 操作条面板：显式锁死「不抢 key window / 不抢 main window」。
///
/// 默认 NSPanel 在点击时会尝试成为 key；划词操作条只是「顺手点一下」的 UI，
/// 抢 key 会让用户正在输入的窗口失焦。锁死后按钮点击由 NSButton 自行处理，
/// 不需要窗口成为 key（按钮重写 `acceptsFirstMouse` 保证首次点击即生效）。
private final class SelectionPopupWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 操作条按钮：图标 + 文案，悬停自绘浅底。
///
/// 为什么不直接复用 `ResultPopover` 的 `QuietActionButton`：那是 `ResultPopover.swift`
/// 里的 private 类型，复用必然要改那个文件（提级为 internal 或把组件搬出来），
/// 而本次特性的边界表把 `ResultPopover.swift` 列为零改动文件（见 tasks.md「全程零改动清单」）。
/// 这里独立实现一份，视觉与交互对齐：同样的 `quaternaryLabelColor` 悬停浅底 + 小圆角，
/// 同样的 tracking area 方案（`.activeAlways` 保证应用不在前台也响应悬停）。
private final class SelectionPopupButton: NSButton {
    /// 点击后回传给面板的动作
    let actionKind: SelectionPopupAction

    /// 按钮自然宽度：左右留白 + 图标 + 图标文字间距 + 文字宽度（胶囊总宽由此累加）
    let preferredWidth: CGFloat

    /// 悬停浅底圆角：按钮内的小圆角（胶囊本身的大圆角由容器裁剪）
    private static let hoverRadius: CGFloat = CTKRadius.small

    /// 鼠标是否停在按钮上（只影响自绘底色，不改变点击行为）
    private var isHovering = false
    /// 悬停跟踪区（每次 updateTrackingAreas 重建）
    private var hoverArea: NSTrackingArea?

    /// 按钮不参与窗口背景拖动（面板本身不可拖，这里只是防御性声明）
    override var mouseDownCanMoveWindow: Bool { false }

    init(action: SelectionPopupAction) {
        actionKind = action
        let font = CTKFont.nsFont(CTKFont.body)
        let title = action.buttonTitle
        // 图标与文字同档字号；SF Symbols 用 pointSize 配置后宽度可直接量出来参与排版
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: CTKFont.body, weight: .regular)
        let icon = NSImage(
            systemSymbolName: action.symbolName,
            accessibilityDescription: action.accessibilityDescription
        )?.withSymbolConfiguration(symbolConfig)
        icon?.isTemplate = true
        let titleWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        let iconWidth = ceil(icon?.size.width ?? 0)
        preferredWidth = SelectionPopupMetrics.buttonPadding * 2 + iconWidth
            + (icon == nil ? 0 : SelectionPopupMetrics.iconTextSpacing) + titleWidth

        super.init(frame: .zero)

        isBordered = false
        bezelStyle = .regularSquare
        focusRingType = .none
        imagePosition = .imageLeading
        imageHugsTitle = true
        image = icon
        // 模板图标随明暗外观取标签色，与文字同色
        contentTintColor = .labelColor
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: font,
            .foregroundColor: NSColor.labelColor,
        ])
        toolTip = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 面板是 nonactivating 的、按钮所在窗口通常不是 key：首次点击也直接执行动作，
    /// 而不是先「点一下激活窗口」再点第二下才生效。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea {
            removeTrackingArea(hoverArea)
        }
        // .activeAlways：本应用不在前台时也要响应悬停（操作条几乎总是在别人家的窗口上）
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        setHovering(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovering(false)
    }

    /// 先垫悬停浅底，再交给 NSButton 画图标与文字（顺序反了底色会盖住内容）
    override func draw(_ dirtyRect: NSRect) {
        if isHovering {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(
                roundedRect: bounds, xRadius: Self.hoverRadius, yRadius: Self.hoverRadius
            ).fill()
        }
        super.draw(dirtyRect)
    }

    private func setHovering(_ hovering: Bool) {
        guard isHovering != hovering else { return }
        isHovering = hovering
        needsDisplay = true
    }
}

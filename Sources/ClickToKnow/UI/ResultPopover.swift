import AppKit
import AVFoundation
import NaturalLanguage

/// 就地悬浮展示释义的无边框面板：不抢焦点、浮于其它窗口之上、点击外部/超时自动关闭，
/// 鼠标悬停期间暂停倒计时（避免长内容读到一半被打断）。
/// 拖动：顶部有握把区（拖动即移动窗口），卡片内边距的空白同样可拖；
/// 用户拖动过之后，流式内容继续增长只改高度、不再把窗口拉回选区锚点。
@MainActor
final class ResultPopover: NSObject {
    /// 无边框不抢焦点的浮动面板
    private let panel: NSPanel
    /// 圆角容器（同时承担悬停检测与背景拖动）
    private let container: HoverDetectingView
    /// 半透明材质背景：系统 popover 质感，亮暗外观自适应（容器 layer 只留圆角与描边）
    private let backdrop = NSVisualEffectView()
    /// 词条标题行：词条文字；来源徽标另由 `sourceBadge` 自绘在行尾。无结果时（查询中/失败提示）隐藏
    private let headerLabel = NSTextField(labelWithString: "")
    /// 来源徽标胶囊（LLM / 系统词典）：与词条同一行、靠右，跟随 headerLabel 显隐
    private let sourceBadge = SourceBadgeView()
    /// 正文与动作条之间的分隔线
    private let separator = NSBox()
    private let scrollView: NSScrollView
    /// 释义内容承载（Markdown 渲染结果直接设置）
    private let textView: NSTextView
    /// 查询中的占位行（转圈 + 「查询中…」），固定高度；显示时顶替正文参与测高
    private let loadingView = LoadingIndicatorView()
    /// 顶部拖动握把（唯一稳定可见的移动入口）
    private let dragHandle = PopoverDragHandle()
    private let toolbar = NonDraggableStackView()
    /// 动作条按钮：悬停时自绘圆角底色（无边框 NSButton 默认没有任何悬停反馈）
    private let copyButton = QuietActionButton(title: "复制释义", target: nil, action: nil)
    private let speakButton = QuietActionButton(title: "发音", target: nil, action: nil)
    private let pinButton = QuietActionButton(title: "钉住", target: nil, action: nil)
    private let favoriteButton = QuietActionButton(title: "收藏", target: nil, action: nil)
    private let retryButton = QuietActionButton(title: "重新查询", target: nil, action: nil)
    /// 「提问」：对当前释义的选中文本追问，打开伴随的 FollowUpPanel（开关关闭或走词典时隐藏）
    private let askButton = QuietActionButton(title: "提问", target: nil, action: nil)
    private let closeButton = QuietActionButton(title: "关闭", target: nil, action: nil)
    private let speech = AVSpeechSynthesizer()
    private var result: Interpretation?
    private var retry: (() -> Void)?
    private var toggleFavorite: (() -> Bool?)?
    /// 「已复制」反馈的恢复任务：复制后延迟还原图标，关闭弹窗 / 再次 show 时取消以免覆盖新状态
    private var copyFeedbackRestore: DispatchWorkItem?
    /// 点击外部关闭的全局监视器
    private var dismissMonitor: Any?
    /// Esc 关闭的本地监视器（事件投递给本进程时生效）
    private var keyMonitor: Any?
    /// Esc 关闭的全局监视器（原应用保持焦点时唯一能收到 Esc 的途径）
    private var globalKeyMonitor: Any?
    /// 自动关闭状态机（悬停冻结 / 移开重排，唯一排定入口）
    private let autoClose = AutoCloseScheduler()
    /// 最近一次展示的锚点：内容更新时沿用它重新定位，弹窗不会因流式内容增多而跳走
    private var lastAnchor: NSPoint = .zero
    /// 用户拖动后的左上角（屏幕坐标）。非 nil 时内容更新沿用这个位置，只按新高度向下生长
    private var pinnedTopLeft: NSPoint?
    /// 正在按内容重排窗口（区分「程序化 setFrame」与「用户拖动」，避免把自己的布局当成手动位置）
    private var isProgrammaticMove = false
    /// 输出进行中（查询加载 / 流式增量）：此时点外部**不关闭**，避免长文本翻译写到一半被误触打断。
    /// 结果落地（`show`）或显式关闭（关闭按钮 / Esc / 自动倒计时）后解除；
    /// 只在用户主动取消时关闭，不在「换个窗口看一眼」时丢掉正在生成的内容。
    private var isReceivingOutput = false

    /// 弹窗关闭时回调（点击外部 / 超时 / Esc）：AppDelegate 借此取消仍在进行的 LLM 请求，避免白烧 token
    var onClose: (() -> Void)?

    /// 「提问」按钮点击：AppDelegate 负责装配追问输入并打开 FollowUpPanel
    var onAsk: (() -> Void)?
    /// 伴随窗口（追问面板）的 windowNumber：点它不算「点击外部」，Esc 也由它优先处理
    var companionWindowNumbers: () -> [Int] = { [] }
    var escapeHandledByCompanion: () -> Bool = { false }
    /// 追问面板「常驻」期间：点外部不关本弹窗。
    /// 常驻的语义是「保留整个阅读现场」——释义与对话一起留在屏幕上，
    /// 只让追问面板单方面忽略外部点击会让两边状态不一致，因此本弹窗同样不关。
    var companionHoldsOpen: () -> Bool = { false }
    /// 释义内容区在屏幕上的位置：追问面板据此贴在旁边
    var frame: NSRect { panel.frame }
    var isVisible: Bool { panel.isVisible }
    var windowNumber: Int { panel.windowNumber }

    // 尺寸约束：内容超出最大高度转为滚动
    private static let maxWidth: CGFloat = 560
    private static let maxContentHeight: CGFloat = 500
    private static let padding: CGFloat = 16
    /// 顶部握把区高度与它与正文的间距（拖动入口，视觉上是一条居中的握把）
    private static let handleHeight: CGFloat = 14
    private static let handleSpacing: CGFloat = 6
    /// 词条标题行高度与它和正文的间距（仅有结果时占据）
    private static let headerHeight: CGFloat = 20
    private static let headerSpacing: CGFloat = 6
    /// 词条文字与来源徽标之间的最小间距（徽标靠右，词条只占剩余宽度）
    private static let headerBadgeSpacing: CGFloat = 8
    /// 动作条高度、它与正文的间距，以及分隔线在动作条上方的抬升量（落在间隙里，不额外占高度）
    private static let toolbarHeight: CGFloat = 24
    private static let toolbarSpacing: CGFloat = 8
    private static let toolbarSeparatorInset: CGFloat = 3
    /// 动作条按钮之间的间距
    private static let toolbarButtonSpacing: CGFloat = 8
    /// 查询中占位行的固定高度（转圈 + 一行 12pt 文案）
    private static let loadingHeight: CGFloat = 40
    /// 「已复制」反馈停留时长，到期后复制按钮恢复默认图标
    private static let copyFeedbackDuration = CTKDuration.copiedFeedback

    /// 组装面板、滚动视图、文本视图与悬停容器
    override init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.maxWidth, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating // kCGModalPanelWindowLevel，勿再升高以免盖住系统模态
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .ignoresCycle]
        panel.animationBehavior = .utilityWindow
        // 卡片空白处按住即可拖动：无边框面板走 AppKit 的 background 拖动
        panel.isMovableByWindowBackground = true

        scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        // 关键：手动用 containerSize 控制换行宽度，而不是被 textView.frame 覆盖
        textView.textContainer?.widthTracksTextView = false

        scrollView.documentView = textView

        container = HoverDetectingView()
        super.init()
        container.wantsLayer = true
        container.layer?.cornerRadius = CTKRadius.card
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 0.5
        // 材质背景垫在最底层，随容器尺寸伸缩；圆角由容器 masksToBounds 裁出
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.frame = container.bounds
        backdrop.autoresizingMask = [.width, .height]
        container.addSubview(backdrop)
        applyAppearance()
        // 本类不是 NSView，没法自己 override viewDidChangeEffectiveAppearance；
        // 改挂到容器视图上，由它把系统外观变化回调回来（不新增 NotificationCenter 观察者，与 deinit 不冲突）
        container.onAppearanceChange = { [weak self] in
            self?.applyAppearance()
        }
        container.onHover = { [weak self] hovering in
            self?.hoverChanged(hovering)
        }
        headerLabel.font = PopoverHeader.termFont
        headerLabel.lineBreakMode = .byTruncatingTail
        headerLabel.maximumNumberOfLines = 1
        headerLabel.isHidden = true
        container.addSubview(headerLabel)
        sourceBadge.isHidden = true
        container.addSubview(sourceBadge)
        separator.boxType = .separator
        container.addSubview(separator)
        container.addSubview(scrollView)
        loadingView.isHidden = true
        container.addSubview(loadingView)
        configureToolbar()
        container.addSubview(toolbar)
        dragHandle.toolTip = "按住拖动可移动弹窗"
        dragHandle.onDragRequest = { [weak self] event in
            self?.dragPanel(with: event)
        }
        container.addSubview(dragHandle)
        panel.contentView = container
        autoClose.onFire = { [weak self] in
            self?.close()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(panelDidMove(_:)),
            name: NSWindow.didMoveNotification, object: panel
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// 跟随系统亮暗外观：背景交给材质视图自适应，这里只刷新描边快照与握把重绘。
    /// 只在「上屏时」与「系统有效外观变化时」调用：流式增量每个 delta 都会重跑 layout，
    /// 以前把外观应用挂在 layout 里，等于每个增量都白重设一次 layer 颜色与握把重绘。
    private func applyAppearance() {
        // 动态色解析成 CGColor 后不再跟随外观，必须在目标视图的有效外观上下文里取，
        // 否则在外观变化回调里拿到的可能还是旧值。
        container.effectiveAppearance.performAsCurrentDrawingAppearance {
            container.layer?.backgroundColor = NSColor.clear.cgColor
            container.layer?.borderColor = NSColor.separatorColor.cgColor
        }
        // 握把用动态颜色自绘，外观变化后需要重绘（弹窗不重建，只有这里能触发）
        dragHandle.needsDisplay = true
    }

    /// 首次展示（或切换到一条新内容）：定尺寸定位 → 装监视器 → 排倒计时 → 上屏。
    /// 流式增量请走 `updateContent`，否则每帧重装监视器与重排倒计时会把悬停暂停覆盖掉。
    func show(
        _ attributed: NSAttributedString, at mouse: NSPoint, autoCloseAfter: TimeInterval? = 15,
        result: Interpretation? = nil, retry: (() -> Void)? = nil, toggleFavorite: (() -> Bool?)? = nil,
        isFavorite: Bool = false, askEnabled: Bool = false
    ) {
        // 结果或失败提示落地：输出结束，恢复「点外部即关」的默认行为
        isReceivingOutput = false
        self.result = result
        self.retry = retry
        self.toggleFavorite = toggleFavorite
        cancelCopyFeedbackRestore()
        restoreCopyButton()
        // 词条标题行：有结果才显示（查询中/失败提示没有可展示的词条）；徽标跟随词条显隐
        if let result {
            headerLabel.stringValue = result.term
            sourceBadge.source = result.source
            sourceBadge.isHidden = false
            headerLabel.isHidden = false
        } else {
            sourceBadge.isHidden = true
            headerLabel.isHidden = true
        }
        copyButton.isHidden = result == nil
        speakButton.isHidden = result == nil
        pinButton.isHidden = result == nil
        retryButton.isHidden = retry == nil
        favoriteButton.isHidden = toggleFavorite == nil
        // 初始态必须与点击后的态同一套口径：复用一条已收藏的历史时，
        // 按钮要直接显示「取消收藏」，否则用户以为没收藏、点下去却把收藏取消了
        styleFavoriteButton(isFavorite)
        // 提问入口：设置开关 + 本次查询走 LLM 才显示；加载态/失败提示没有释义可追问
        askButton.isHidden = !askEnabled || result == nil
        speech.stopSpeaking(at: .immediate)
        autoClose.setPinned(false)
        styleAction(pinButton, symbol: "pin", title: "钉住")
        lastAnchor = mouse
        // 注意：这里刻意不重置 pinnedTopLeft —— 同一次查询的流式收尾/失败提示也走 show，
        // 若在此清零，用户拖动过的弹窗会在结果落地那一刻被拽回选区。新查询由调用方
        // 先调 resetPlacement()（见 AppDelegate.handleSelectedText）。
        // 上屏前对齐一次外观：弹窗可能隔了很久才重新展示，期间系统亮暗已切换
        applyAppearance()
        layout(attributed, at: mouse)
        addDismissMonitor()
        addKeyMonitor()
        autoClose.restart(duration: autoCloseAfter)
        panel.orderFront(nil)
        autoClose.hoverChanged(panel.frame.contains(NSEvent.mouseLocation))
    }

    /// 新一次查询开始：忘记用户拖动过的位置，重新贴回选区锚点。
    /// 与 show() 分开是因为「同一次查询的结果/失败提示」也会走 show，那时必须保留用户的拖动。
    func resetPlacement() {
        pinnedTopLeft = nil
    }

    /// 伴随窗口打开/关闭期间按住自动关闭：追问面板打开时鼠标不在本弹窗上，
    /// 不按住的话阅读倒计时会把释义连同追问一起关掉。松手后重新计时，钉住态不受影响。
    func holdOpen(_ hold: Bool) {
        autoClose.setHeld(hold)
    }

    @objc private func askFollowUp() { onAsk?() }

    /// 查询中的占位态：在正文位置显示转圈 + 「查询中…」，动作条只留关闭按钮。
    /// 不排自动关闭（时间上限交给网络层），后续任何 `show(...)` 都会隐藏占位并恢复正文。
    /// 加载期间不展示词条与徽标：此时还不知道会不会拿到结果。
    func showLoading(at mouse: NSPoint) {
        result = nil
        retry = nil
        toggleFavorite = nil
        // 与 show(...) 对齐：点发音后立刻划新词，朗读不能贯穿加载期
        speech.stopSpeaking(at: .immediate)
        cancelCopyFeedbackRestore()
        restoreCopyButton()
        sourceBadge.isHidden = true
        headerLabel.isHidden = true
        copyButton.isHidden = true
        speakButton.isHidden = true
        pinButton.isHidden = true
        retryButton.isHidden = true
        favoriteButton.isHidden = true
        askButton.isHidden = true
        autoClose.setPinned(false)
        styleAction(pinButton, symbol: "pin", title: "钉住")
        // 加载态即进入「输出中」：点外部不关，直到结果 / 失败提示落地
        isReceivingOutput = true
        lastAnchor = mouse
        applyAppearance()
        layoutLoading(at: mouse)
        addDismissMonitor()
        addKeyMonitor()
        autoClose.restart(duration: nil)
        panel.orderFront(nil)
    }

    /// 仅更新内容：沿用首次展示的锚点重排尺寸，不碰监视器、不重排倒计时。
    /// 增量可能非常密集（每个 SSE delta 一次），这里刻意保持最小动作。
    func updateContent(_ attributed: NSAttributedString) {
        guard panel.isVisible else { return }
        layout(attributed, at: lastAnchor)
    }

    /// 按固定宽度测高、定位并 clamp 进可视区（show 与 updateContent 共用）。
    /// 只做几何：外观由 `applyAppearance()` 在上屏与系统外观变化时处理，
    /// 流式增量每个 delta 都会走到这里，不能再夹带重绘。
    private func layout(_ attributed: NSAttributedString, at mouse: NSPoint) {
        let pad = Self.padding
        let textWidth = Self.maxWidth - pad * 2

        // 按固定宽度排版，测得完整文本高度
        textView.textContainer?.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        textView.textStorage?.setAttributedString(attributed)
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        let used = textView.layoutManager!.usedRect(for: textView.textContainer!)

        let fullTextHeight = max(ceil(used.height) + 2, Self.loadingHeight)
        let visibleHeight = min(fullTextHeight, Self.maxContentHeight)

        // textView = 完整内容尺寸（超出可视区由 scrollView 滚动）
        textView.frame = NSRect(x: 0, y: 0, width: textWidth, height: fullTextHeight)

        // 正文占位：恢复正文视图，隐藏查询中占位行
        loadingView.isHidden = true
        loadingView.stopAnimating()
        scrollView.isHidden = false
        placeContent(visibleHeight: visibleHeight, at: mouse)
    }

    /// 查询中占位行的布局：占位行是固定高度的非文本视图，不参与文字测高，直接按固定高度落位。
    /// 同样只做几何，不碰外观。
    private func layoutLoading(at mouse: NSPoint) {
        scrollView.isHidden = true
        loadingView.isHidden = false
        loadingView.startAnimating()
        placeContent(visibleHeight: Self.loadingHeight, at: mouse)
    }

    /// 把动作条 / 正文区 / 分隔线 / 标题行 / 握把按同一套度量落位，并按内容高度重设面板尺寸与位置
    private func placeContent(visibleHeight: CGFloat, at mouse: NSPoint) {
        let pad = Self.padding
        let textWidth = Self.maxWidth - pad * 2
        let toolbarHeight = Self.toolbarHeight
        let toolbarSpacing = Self.toolbarSpacing

        // scrollView 与占位行共用同一块正文区域，谁可见谁生效
        toolbar.frame = NSRect(x: pad, y: pad, width: textWidth, height: toolbarHeight)
        let scrollY = pad + toolbarHeight + toolbarSpacing
        let contentFrame = NSRect(x: pad, y: scrollY, width: textWidth, height: visibleHeight)
        scrollView.frame = contentFrame
        loadingView.frame = contentFrame
        // 分隔线落在动作条与正文的间隙里，不额外占高度
        separator.frame = NSRect(
            x: pad, y: pad + toolbarHeight + Self.toolbarSeparatorInset, width: textWidth, height: 1
        )

        // 词条标题行：位于正文之上、握把之下；隐藏时不占高度（布局与旧版一致）
        let headerHeight = headerLabel.isHidden ? 0 : Self.headerHeight
        let headerSpacing = headerLabel.isHidden ? 0 : Self.headerSpacing
        let headerY = scrollY + visibleHeight + headerSpacing
        // 来源徽标靠右，词条文字只占剩余宽度（超长时尾部省略，不与徽标重叠）
        let badgeWidth = sourceBadge.isHidden ? 0 : sourceBadge.intrinsicWidth
        let badgeGap: CGFloat = badgeWidth == 0 ? 0 : Self.headerBadgeSpacing
        headerLabel.frame = NSRect(
            x: pad, y: headerY, width: max(textWidth - badgeWidth - badgeGap, 0), height: headerHeight
        )
        sourceBadge.frame = NSRect(
            x: pad + textWidth - badgeWidth, y: headerY, width: badgeWidth, height: Self.headerHeight
        )

        // 顶部握把：位于标题行之上，拖动即移动窗口（内容区不抢鼠标，文本仍可选中）
        let handleY = headerY + headerHeight + Self.handleSpacing
        dragHandle.frame = NSRect(x: pad, y: handleY, width: textWidth, height: Self.handleHeight)

        let width = textWidth + pad * 2
        let height = visibleHeight + pad * 2 + toolbarHeight + toolbarSpacing
            + headerHeight + headerSpacing + Self.handleHeight + Self.handleSpacing

        // 定位：未拖动时贴选区锚点；拖动过之后沿用用户给的左上角，只向下生长。
        // 拖动过以后按「窗口实际所在屏」clamp（多显示器下不会被打回锚点所在的屏）。
        let referenceScreen = (pinnedTopLeft != nil ? panel.screen : nil) ?? Self.screen(for: mouse)
        let visible = referenceScreen?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = PopoverPlacement.origin(
            size: NSSize(width: width, height: height),
            anchor: mouse,
            pinnedTopLeft: pinnedTopLeft,
            screen: visible
        )
        setPanelFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)))
        // 不把 clamp 结果写回 pinnedTopLeft：用户的左上角是「意图」，越界由每帧 clamp 兜住。
        // 写回会让贴底/贴边时每增长一行就把顶边往上顶一段（弹窗顺着流式内容一路向上爬）。
    }

    /// 按内容重排窗口：标记为程序化移动，避免 didMove 把这次布局当成用户拖动
    private func setPanelFrame(_ frame: NSRect) {
        isProgrammaticMove = true
        panel.setFrame(frame, display: true)
        isProgrammaticMove = false
    }

    /// 握把拖动：自己跑拖拽循环（无边框 + nonactivating 面板下不依赖窗口能否成为 key），
    /// 每 0.25s 醒一次，鼠标已松开却没收到 up 事件时也能安全退出，不会卡死主线程。
    private func dragPanel(with event: NSEvent) {
        let startMouse = NSEvent.mouseLocation
        let startOrigin = panel.frame.origin
        let mask: NSEvent.EventTypeMask = [.leftMouseDragged, .leftMouseUp]
        let deadline = Date().addingTimeInterval(30)

        while Date() < deadline {
            let next = NSApp.nextEvent(
                matching: mask, until: Date().addingTimeInterval(0.25),
                inMode: .eventTracking, dequeue: true
            )
            guard let next else {
                // 超时：没有新事件时确认鼠标是否已经松开（拖到别的应用上松开就收不到 up）
                if NSEvent.pressedMouseButtons == 0 { break }
                continue
            }
            if next.type == .leftMouseUp { break }
            let current = PopoverDrag.origin(
                startOrigin: startOrigin, startMouse: startMouse, currentMouse: NSEvent.mouseLocation
            )
            isProgrammaticMove = true
            panel.setFrameOrigin(current)
            isProgrammaticMove = false
        }
        // 只是点了一下握把（没拖动）就保持原来的贴锚点行为，别顺手把它变成「手动位置」
        guard panel.frame.origin != startOrigin else { return }
        pinnedTopLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
    }

    /// 窗口被移动（用户拖动）：记下左上角，后续内容增长只向下长，不再被锚点拽回去
    @objc private func panelDidMove(_ notification: Notification) {
        guard !isProgrammaticMove else { return }
        pinnedTopLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
    }

    /// 关闭弹窗：清理监视器与倒计时并通知 onClose（幂等）
    func close() {
        isReceivingOutput = false
        removeDismissMonitor()
        removeKeyMonitor()
        autoClose.invalidate()
        cancelCopyFeedbackRestore()
        loadingView.stopAnimating()
        result = nil
        retry = nil
        toggleFavorite = nil
        pinnedTopLeft = nil
        speech.stopSpeaking(at: .immediate)
        panel.orderOut(nil)
        onClose?()
    }

    private func configureToolbar() {
        toolbar.orientation = .horizontal
        toolbar.spacing = Self.toolbarButtonSpacing
        toolbar.detachesHiddenViews = true
        let spacer = NonDraggableSpacer()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions: [(QuietActionButton, Selector)] = [
            (copyButton, #selector(copyResult)), (speakButton, #selector(speakTerm)),
            (pinButton, #selector(togglePin)), (favoriteButton, #selector(favoriteResult)),
            (askButton, #selector(askFollowUp)), (retryButton, #selector(retryQuery)),
            (closeButton, #selector(closeFromButton))
        ]
        for (button, action) in actions {
            if button === closeButton { toolbar.addArrangedSubview(spacer) }
            button.target = self
            button.action = action
            button.controlSize = .small
            // 安静动作条：无边框 + 符号图标 + 次要色文字，按下才有高亮，视觉重量让给正文
            button.isBordered = false
            button.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            toolbar.addArrangedSubview(button)
        }
        // 每个按钮都给提示：图标按钮只靠符号不够自解释，悬停反馈由 QuietActionButton 自绘
        styleAction(copyButton, symbol: "doc.on.doc", title: "复制释义")
        copyButton.toolTip = "复制释义到剪贴板"
        styleAction(speakButton, symbol: "speaker.wave.2", title: "发音")
        speakButton.toolTip = "朗读词条发音"
        styleAction(pinButton, symbol: "pin", title: "钉住")
        pinButton.toolTip = "钉住弹窗，不再自动关闭"
        styleAction(favoriteButton, symbol: "star", title: "收藏")
        favoriteButton.toolTip = "收藏到生词本"
        styleAction(askButton, symbol: "bubble.left.and.text.bubble.right", title: "提问")
        askButton.toolTip = "对选中的内容继续提问"
        styleAction(retryButton, symbol: "arrow.clockwise", title: "重新查询")
        retryButton.toolTip = "重新发起查询"
        styleAction(closeButton, symbol: "xmark", title: "")
        closeButton.toolTip = "关闭"
    }

    /// 动作按钮统一样式：符号 + 文字（title 为空则纯图标）；active 用强调色标记钉住 / 已复制态。
    /// `activeColor` 允许调用方覆盖 active 色：收藏按钮传黄色，与历史窗口的黄色星标统一心智；
    /// 其余按钮不传，沿用 `controlAccentColor`。
    private func styleAction(
        _ button: NSButton, symbol: String, title: String, active: Bool = false,
        activeColor: NSColor = .controlAccentColor
    ) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title.isEmpty ? nil : title)
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        let color: NSColor = active ? activeColor : .secondaryLabelColor
        button.contentTintColor = color
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: CTKFont.nsFont(CTKFont.secondary),
            .foregroundColor: color,
        ])
    }

    @objc private func copyResult() {
        guard let result else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setString(result.content, forType: .string) {
            cancelCopyFeedbackRestore()
            styleAction(copyButton, symbol: "checkmark", title: "已复制", active: true)
            // 反馈 1.5s 后自动还原图标；弹窗已关闭或再次 show 时由 cancelCopyFeedbackRestore 作废
            let restore = DispatchWorkItem { [weak self] in self?.restoreCopyButton() }
            copyFeedbackRestore = restore
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.copyFeedbackDuration, execute: restore)
        }
    }

    /// 取消尚未执行的「已复制」恢复任务（面板关闭 / 新内容展示时调用，避免旧任务覆盖新状态）
    private func cancelCopyFeedbackRestore() {
        copyFeedbackRestore?.cancel()
        copyFeedbackRestore = nil
    }

    /// 把复制按钮恢复为默认图标与文案
    private func restoreCopyButton() {
        styleAction(copyButton, symbol: "doc.on.doc", title: "复制释义")
    }

    @objc private func speakTerm() {
        guard let result else { return }
        speech.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: result.term)
        if let language = NLLanguageRecognizer.dominantLanguage(for: result.term) {
            utterance.voice = AVSpeechSynthesisVoice(language: language.rawValue)
        }
        speech.speak(utterance)
    }

    @objc private func togglePin() {
        autoClose.setPinned(!autoClose.isPinned)
        let pinned = autoClose.isPinned
        styleAction(pinButton, symbol: pinned ? "pin.fill" : "pin", title: pinned ? "取消钉住" : "钉住", active: pinned)
    }

    @objc private func retryQuery() { retry?() }
    @objc private func closeFromButton() { close() }

    @objc private func favoriteResult() {
        guard let favorite = toggleFavorite?() else {
            favoriteButton.isHidden = true
            return
        }
        styleFavoriteButton(favorite)
    }

    /// 收藏按钮的两种态统一走这里：初始态（`show` 的 `isFavorite`）与点击后的态
    /// （`favoriteResult`）必须同一套 symbol / 文案 / 黄色选中色，否则两边会漂移。
    /// 收藏选中态用黄色：与历史窗口的 Color.yellow 星标同一套心智。
    private func styleFavoriteButton(_ favorite: Bool) {
        styleAction(
            favoriteButton, symbol: favorite ? "star.fill" : "star",
            title: favorite ? "取消收藏" : "收藏", active: favorite, activeColor: .systemYellow
        )
    }

    /// Esc 关闭。两条路径缺一不可：
    /// - 本地监视器：设置窗口等本进程窗口获得焦点时，能在事件分发前消费掉 Esc；
    /// - 全局监视器：弹窗是 nonactivating 的、原应用保持焦点，此时键事件根本不进本进程，
    ///   只有全局监视器能收到。全局监视器无法消费事件（macOS 不提供），
    ///   因此原应用仍会收到这次 Esc —— README 已按此说明。
    private func addKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.keyCode == 53 else { return event } // 53 = Esc
            // 追问面板可见时由它消费 Esc（只关追问，释义保留），这里不抢
            if self.escapeHandledByCompanion() { return event }
            self.close()
            return nil
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            // 与本地分支同口径：追问面板可见时由它消费 Esc（只关追问，释义保留），这里不抢。
            // 全局监视器只看到「原应用按了 Esc」，看不到追问面板是否为 key window；
            // 常驻模式下它不是 key window，若这里照关，close() → invalidateCurrentQuery
            // 会把追问面板连带关掉，两个窗口一起消失。
            guard let self, !self.escapeHandledByCompanion() else { return }
            self.close()
        }
    }

    /// 移除 Esc 监视器（本地 + 全局）
    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        if let monitor = globalKeyMonitor {
            NSEvent.removeMonitor(monitor)
            globalKeyMonitor = nil
        }
    }

    /// 悬停期间冻结自动关闭倒计时，移开后重新计时（状态由 AutoCloseScheduler 保存）
    private func hoverChanged(_ hovering: Bool) {
        autoClose.hoverChanged(hovering)
    }

    /// 点所在屏幕（多点时按坐标找所在屏）
    private static func screen(for point: NSPoint) -> NSScreen? {
        NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
    }

    /// 点击弹窗外任意位置即关闭（全局监视；点击弹窗自身与伴随的追问面板不触发）。
    /// 钉住态（pin）、输出进行中、「追问面板常驻」三种情况下都不关闭。
    private func addDismissMonitor() {
        removeDismissMonitor()
        dismissMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            guard let self else { return }
            let hit = NSWindow.windowNumber(
                at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0
            )
            guard Self.shouldDismiss(
                isPinned: self.autoClose.isPinned,
                isReceivingOutput: self.isReceivingOutput,
                companionHoldsOpen: self.companionHoldsOpen(),
                clickedWindowNumber: hit,
                panelWindowNumber: self.panel.windowNumber,
                companionWindowNumbers: self.companionWindowNumbers()
            ) else { return }
            self.close()
        }
    }

    /// 点击外部是否关闭的纯判定（单测直接覆盖，不必真的创建 NSPanel）：
    /// 钉住 / 输出中 / 伴随窗口常驻都不关；点在弹窗自身或伴随窗口上也不关。
    nonisolated static func shouldDismiss(
        isPinned: Bool,
        isReceivingOutput: Bool,
        companionHoldsOpen: Bool,
        clickedWindowNumber: Int,
        panelWindowNumber: Int,
        companionWindowNumbers: [Int]
    ) -> Bool {
        if isPinned || isReceivingOutput || companionHoldsOpen { return false }
        return clickedWindowNumber != panelWindowNumber
            && !companionWindowNumbers.contains(clickedWindowNumber)
    }

    /// 移除点击外部监视器
    private func removeDismissMonitor() {
        if let monitor = dismissMonitor {
            NSEvent.removeMonitor(monitor)
            dismissMonitor = nil
        }
    }
}

/// 工具栏容器：不参与窗口背景拖动，避免点按钮间隙时误拖整个弹窗
private final class NonDraggableStackView: NSStackView {
    override var mouseDownCanMoveWindow: Bool { false }
}

/// 工具栏里撑开按钮组的弹性空白：同样不参与窗口拖动
private final class NonDraggableSpacer: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
}

/// 无边框动作按钮 + 悬停反馈：鼠标进入时在自身范围绘一层 `quaternaryLabelColor` 圆角底
/// （半径 4），移开即消失；目标 / 动作 / 图标沿用 NSButton 原有机制。
/// 面板是 nonactivating 的，跟踪区用 `.activeAlways` 保证应用不在前台时也响应悬停。
private final class QuietActionButton: NSButton {
    /// 悬停底色圆角半径
    private static let hoverCornerRadius: CGFloat = 4
    /// 鼠标是否停留在按钮上
    private var isHovering = false
    private var hoverArea: NSTrackingArea?

    /// 按钮自己处理点击，不交给窗口背景拖动
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = hoverArea {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // 先垫底色再交给 NSButton 画图标与文字，否则会盖住内容
        if isHovering {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(
                roundedRect: bounds, xRadius: Self.hoverCornerRadius, yRadius: Self.hoverCornerRadius
            ).fill()
        }
        super.draw(dirtyRect)
    }
}

/// 来源徽标胶囊：`quaternaryLabelColor` 底 + 11pt 次要色文字，宽度按文字实测（由 PopoverHeader 提供）
private final class SourceBadgeView: NSView {
    /// 当前来源；文字与宽度随之变化（需在 layout 之前设置，调用方据此取 intrinsicWidth）
    var source: Interpretation.Source = .llm {
        didSet {
            guard source != oldValue else { return }
            needsDisplay = true
        }
    }

    /// 按当前来源的文字实测得到的胶囊宽度（含左右内边距）
    var intrinsicWidth: CGFloat { PopoverHeader.badgeSize(for: source).width }

    override func draw(_ dirtyRect: NSRect) {
        let size = PopoverHeader.badgeSize(for: source)
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(
            roundedRect: NSRect(origin: .zero, size: NSSize(width: size.width, height: bounds.height)),
            xRadius: bounds.height / 2, yRadius: bounds.height / 2
        ).fill()
        let text = NSAttributedString(string: PopoverHeader.badgeText(for: source), attributes: [
            .font: PopoverHeader.badgeFont,
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        let textSize = text.size()
        // 垂直居中：NSTextField 风格的基线微调，让 11pt 文字在胶囊里视觉居中
        let origin = NSPoint(
            x: (bounds.width - textSize.width) / 2,
            y: (bounds.height - textSize.height) / 2
        )
        text.draw(at: origin)
    }
}

/// 查询中占位行：小号转圈 + 12pt 次要色「查询中…」左对齐；高度固定（见 ResultPopover.loadingHeight）
private final class LoadingIndicatorView: NSView {
    /// 转圈与文字的间距
    private static let gap: CGFloat = 8
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "查询中…")

    /// 文字区域不参与窗口拖动；占位行没有交互，空白处照旧可拖
    override var mouseDownCanMoveWindow: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        label.font = CTKFont.nsFont(CTKFont.secondary)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        addSubview(spinner)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override func layout() {
        super.layout()
        // 转圈贴左垂直居中，文字紧随其后占满剩余宽度
        let spinnerSize = spinner.intrinsicContentSize
        spinner.frame = NSRect(
            x: 0, y: (bounds.height - spinnerSize.height) / 2,
            width: spinnerSize.width, height: spinnerSize.height
        )
        label.frame = NSRect(
            x: spinnerSize.width + Self.gap, y: 0,
            width: max(bounds.width - spinnerSize.width - Self.gap, 0), height: bounds.height
        )
    }

    /// 展示时开转，正文恢复 / 面板关闭时停转，避免隐藏视图仍在跑动画
    func startAnimating() { spinner.startAnimation(nil) }
    func stopAnimating() { spinner.stopAnimation(nil) }
}

/// 能感知鼠标进出的容器视图（用于悬停暂停倒计时，同时承担背景拖动）
private final class HoverDetectingView: NSView {
    /// 进/出回调（true = 进入）
    var onHover: ((Bool) -> Void)?
    /// 有效外观（亮/暗）变化回调：容器视图只能自己感知到外观变化，
    /// ResultPopover 不是 NSView，由它把回调转发给外部重新取色
    var onAppearanceChange: (() -> Void)?
    private var trackingArea: NSTrackingArea?

    /// 空白处按住即可拖动窗口（正文由 NSTextView 自己处理，保留文本选择）
    override var mouseDownCanMoveWindow: Bool { true }

    /// 系统亮暗外观变化：容器在窗口里，必然先于/同时于握把收到通知
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    /// bounds 变化时重建跟踪区，保证悬停检测覆盖最新可视范围
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area = trackingArea {
            removeTrackingArea(area)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(false)
    }
}

/// 顶部握把：唯一的、看得见的移动入口。按下后由 ResultPopover 跑拖拽循环移动面板；
/// 自绘三条短横线（随亮暗外观自动取色），不参与正文布局。
private final class PopoverDragHandle: NSView {
    /// 按下时请求拖动（ResultPopover 负责跟随鼠标移动窗口并记录新位置）
    var onDragRequest: ((NSEvent) -> Void)?

    /// 自己接管按下事件：不交给 AppKit 的 background 拖动，拖动过程与位置记账都走 dragPanel
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        onDragRequest?(event)
    }

    override func draw(_ dirtyRect: NSRect) {
        let barWidth: CGFloat = 22
        let barHeight: CGFloat = 1.5
        let gap: CGFloat = 2.5
        let total = barHeight * 3 + gap * 2
        var y = bounds.midY - total / 2
        NSColor.tertiaryLabelColor.setFill()
        for _ in 0..<3 {
            let rect = NSRect(x: bounds.midX - barWidth / 2, y: y, width: barWidth, height: barHeight)
            NSBezierPath(roundedRect: rect, xRadius: barHeight / 2, yRadius: barHeight / 2).fill()
            y += barHeight + gap
        }
    }
}

/// 词条标题行的度量与文案（纯函数，单测覆盖）：词条半粗体，来源徽标为 11pt 小字胶囊，
/// 让弹窗一眼能看出「查的是哪个词、结果来自哪里」。胶囊由 SourceBadgeView 自绘。
enum PopoverHeader {
    /// 词条字号（半粗体）
    static let termFontSize: CGFloat = 15
    /// 徽标字号
    static let badgeFontSize: CGFloat = 11
    /// 徽标左右内边距
    static let badgeHorizontalPadding: CGFloat = 8

    static var termFont: NSFont { NSFont.systemFont(ofSize: termFontSize, weight: .semibold) }
    static var badgeFont: NSFont { NSFont.systemFont(ofSize: badgeFontSize) }

    /// 徽标文案：LLM 直接标注，系统词典兜底单独区分，避免把词典释义误当模型输出
    static func badgeText(for source: Interpretation.Source) -> String {
        switch source {
        case .llm: return "LLM"
        case .systemDictionary: return "系统词典"
        }
    }

    /// 胶囊尺寸：宽度 = 文字实测宽度 + 左右内边距；高度由调用方按标题行高度给定，这里只返回宽度
    static func badgeSize(for source: Interpretation.Source) -> NSSize {
        let text = NSAttributedString(string: badgeText(for: source), attributes: [.font: badgeFont])
        let textSize = text.size()
        return NSSize(width: ceil(textSize.width) + badgeHorizontalPadding * 2, height: ceil(textSize.height))
    }
}

/// 拖动位移计算（纯函数，单测覆盖）：按下时的窗口原点 + 鼠标位移（屏幕坐标，天然支持多显示器）
enum PopoverDrag {
    static func origin(startOrigin: NSPoint, startMouse: NSPoint, currentMouse: NSPoint) -> NSPoint {
        NSPoint(
            x: startOrigin.x + currentMouse.x - startMouse.x,
            y: startOrigin.y + currentMouse.y - startMouse.y
        )
    }
}

/// 弹窗定位算法（纯函数，单测覆盖）：默认贴鼠标锚点，用户拖动过之后固定左上角，
/// 两种情况最后都整体 clamp 进屏幕可视区，保证不会只露出一角。
enum PopoverPlacement {
    /// 锚点与窗口的间距（默认放在鼠标右下方，放不下翻到上方）
    static let anchorGap: CGFloat = 16
    /// 窗口与屏幕可视区边缘的最小留白
    static let screenInset: CGFloat = 8

    static func origin(
        size: NSSize, anchor: NSPoint, pinnedTopLeft: NSPoint?, screen: NSRect
    ) -> NSPoint {
        var x: CGFloat
        var y: CGFloat
        if let pinnedTopLeft {
            // 用户拖动过：左上角不动，高度变化时向下生长（流式内容变长不会盖住选区）
            x = pinnedTopLeft.x
            y = pinnedTopLeft.y - size.height
        } else {
            x = anchor.x + anchorGap
            y = anchor.y - size.height - anchorGap
            if y < screen.minY { y = anchor.y + anchorGap }
        }
        // 右/上越界时回退留白；左/下越界时贴边（窗口比屏幕还大时优先保证左上角可见）
        x = min(x, screen.maxX - size.width - screenInset)
        y = min(y, screen.maxY - size.height - screenInset)
        x = max(x, screen.minX + screenInset)
        y = max(y, screen.minY + screenInset)
        return NSPoint(x: x, y: y)
    }
}

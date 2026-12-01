import AppKit

/// 对选中内容提问的伴随面板：从释义弹窗的「提问」按钮打开，与释义弹窗并存。
///
/// 与 ResultPopover 的根本差别是焦点模型：输入框必须拿到键盘焦点。这里用 nonactivating 面板
/// （与 Spotlight 同机制）在不激活本应用的前提下成为 key window，原应用仍在前台，
/// 关闭后无需把焦点还回去，也不会打断用户正在操作的窗口。
///
/// 请求由本面板自管（关闭即 cancel），不走 QuerySession 代际——它是对已有释义的追问，
/// 不与释义查询竞争同一个弹窗；但释义弹窗关闭时 AppDelegate 会一并关闭本面板。
@MainActor
final class FollowUpPanel: NSObject {
    /// 一次追问所需的全部输入：选中文本、上下文、展示信息与请求执行者
    struct Input {
        let selectedText: String
        let context: String?
        let modelName: String
        let shortcuts: [FollowUpShortcut]
        let streams: Bool
        let asker: any FollowUpAsking
    }

    /// 追问成功：AppDelegate 据此落历史（问题 + 回答）
    var onAnswered: ((String, Interpretation) -> Void)?
    /// 不算「点击外部」的其它本应用窗口（释义弹窗）；点它不应关掉追问面板
    var companionWindowNumbers: () -> [Int] = { [] }
    /// 关闭面板时的回调（AppDelegate 借此恢复释义弹窗的自动关闭）
    var onClose: (() -> Void)?
    /// 「常驻」开关的实时读取入口：开启后点击面板外部不关闭本面板。
    /// 用闭包而不是快照布尔值，设置页切换后无需重开面板即可生效。
    var pinsOnOutsideClick: () -> Bool = { false }

    private let panel: KeyablePanel
    /// 根视图：卡片空白处按住即可拖动窗口（子视图各自决定是否接管点击）
    private let root = PanelRootView()
    private let stack = DraggableStackView()
    private let titleLabel = NSTextField(labelWithString: "对选中内容提问")
    private let closeButton = IconButton(symbol: "xmark", accessibilityDescription: "关闭")
    private let subtitleLabel = NSTextField(labelWithString: "")
    /// 输入区（自绘圆角描边 + 内嵌 NSTextView）；问题正文在 inputBox.textView 里
    private let inputBox = InputBox()
    private let chipFlow = ChipFlowView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let scrollView = NSScrollView()
    private let textView = NSTextView()
    private let sendButton = PrimaryButton(title: "发送")
    /// 输入区固定高度（buildViews 里创建）
    private var inputHeightConstraint: NSLayoutConstraint!
    /// 结果区高度：按内容测得，上限 maxResultHeight
    private var resultHeight: NSLayoutConstraint!

    private var input: Input?
    private var requestTask: Task<Void, Never>?
    /// 请求代际：再次发送时递增，旧请求的增量/结果一律丢弃
    private var requestGeneration = 0
    private var isSending = false
    /// Esc 关闭的本地监视器（面板是 key window 时键事件进本进程）
    private var keyMonitor: Any?
    /// 点击外部关闭的全局监视器
    private var dismissMonitor: Any?
    /// 用户拖动后的左上角（屏幕坐标）。非 nil 时内容增高只向下长，标题不会跟着往上跑
    private var pinnedTopLeft: NSPoint?
    /// 拖动开始时的窗口原点（判断「只是点了一下」还是真的移动过）
    private var dragStartOrigin: NSPoint?
    /// 正在按内容重排窗口（区分程序化移动与用户拖动）
    private var isProgrammaticMove = false

    override init() {
        panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: FollowUpPanelMetrics.width, height: 200),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.transient, .ignoresCycle]
        panel.animationBehavior = .utilityWindow
        panel.isReleasedWhenClosed = false
        // 卡片空白处按住即可拖动（标题区另有显式拖动，见 HeaderView）
        panel.isMovableByWindowBackground = true
        buildViews()
        panel.contentView = root
        NotificationCenter.default.addObserver(
            self, selector: #selector(panelDidMove(_:)),
            name: NSWindow.didMoveNotification, object: panel
        )
    }

    /// 窗口被拖动（用户操作）：记下左上角。程序化重排（resizePanel）由标志位挡掉
    @objc private func panelDidMove(_ notification: Notification) {
        guard !isProgrammaticMove else { return }
        pinnedTopLeft = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
    }

    // MARK: - 视图组装

    private func buildViews() {
        // 材质背景只负责外观：不参与事件命中，点击穿透到根视图（拖动窗口）
        let backdrop = PassthroughVisualEffectView()
        backdrop.material = .popover
        backdrop.blendingMode = .behindWindow
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 12
        backdrop.layer?.masksToBounds = true
        backdrop.layer?.borderWidth = 0.5
        backdrop.layer?.borderColor = NSColor.separatorColor.cgColor
        backdrop.translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        // 所有行撑满宽度：标题/输入框/快捷词/结果区都按面板宽度布局
        stack.alignment = .width
        // 同组元素（标题与模型名、输入框与快捷词）要紧凑，组之间才留白；
        // 统一大 spacing 会把每一行都推开，面板整体虚高
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.alignment = .left
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.target = self
        closeButton.action = #selector(closeFromButton)
        closeButton.toolTip = "关闭"

        // 模型名是次要信息：贴标题下方 2pt，左对齐，字号小于标题
        subtitleLabel.font = .systemFont(ofSize: 12)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.alignment = .left
        subtitleLabel.lineBreakMode = .byTruncatingTail

        // 头部（标题 / 模型名 / 关闭）同时是拖动把手：显式约束而不是嵌套 NSStackView，
        // 后者在纵向栈里会把标题拉伸成看起来居中、模型名漂到右边（实机截图问题）
        let header = HeaderView()
        // 无边框面板没有标题栏，给个可发现的提示（指针在头部会变抓手）
        header.toolTip = "按住可拖动面板"
        header.onDragBegan = { [weak self] in
            self?.dragStartOrigin = self?.panel.frame.origin
        }
        header.onDragEnded = { [weak self] in
            guard let self, let start = self.dragStartOrigin,
                  self.panel.frame.origin != start else { return }
            self.pinnedTopLeft = NSPoint(x: self.panel.frame.minX, y: self.panel.frame.maxY)
        }
        for view in [titleLabel, closeButton, subtitleLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
        }
        NSLayoutConstraint.activate([
            closeButton.topAnchor.constraint(equalTo: header.topAnchor),
            closeButton.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),
            titleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: closeButton.leadingAnchor, constant: -8
            ),
            subtitleLabel.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: 2),
            subtitleLabel.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])

        inputBox.textView.delegate = self
        inputHeightConstraint = inputBox.heightAnchor.constraint(
            equalToConstant: FollowUpPanelMetrics.inputHeight
        )

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isHidden = true

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        let contentWidth = FollowUpPanelMetrics.contentWidth
        textView.textContainer?.containerSize = NSSize(width: contentWidth, height: .greatestFiniteMagnitude)
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // 叠加式滚动条：不占正文宽度，否则测高用的宽度与实际换行宽度差一条滚动条，会多出空白
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.documentView = textView
        scrollView.isHidden = true
        resultHeight = scrollView.heightAnchor.constraint(equalToConstant: 0)

        sendButton.target = self
        sendButton.action = #selector(sendFromButton)
        sendButton.toolTip = "⏎ 发送，⇧⏎ 换行"
        let footer = NSStackView(views: [NonDraggableSpacer(), sendButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.views[0].setContentHuggingPriority(.defaultLow, for: .horizontal)

        for view in [header, inputBox, chipFlow, statusLabel, scrollView, footer] {
            stack.addArrangedSubview(view)
        }
        // 分层间距：头部→输入框→快捷词逐级收紧，状态与结果区前留白
        stack.setCustomSpacing(10, after: header)
        stack.setCustomSpacing(10, after: inputBox)
        stack.setCustomSpacing(8, after: chipFlow)
        stack.setCustomSpacing(8, after: statusLabel)
        stack.setCustomSpacing(12, after: scrollView)

        root.addSubview(backdrop)
        root.addSubview(stack)
        // 栈只约束顶边与左右，高度完全由内容决定（resizePanel 据此回填窗口高度）
        NSLayoutConstraint.activate([
            backdrop.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: root.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            stack.leadingAnchor.constraint(
                equalTo: root.leadingAnchor, constant: FollowUpPanelMetrics.inset
            ),
            stack.trailingAnchor.constraint(
                equalTo: root.trailingAnchor, constant: -FollowUpPanelMetrics.inset
            ),
            stack.topAnchor.constraint(
                equalTo: root.topAnchor, constant: FollowUpPanelMetrics.topInset
            ),
            inputHeightConstraint,
            resultHeight,
        ])
    }

    // MARK: - 展示与关闭

    /// 打开面板：装配快捷词、定位到释义弹窗旁、拿键盘焦点。已打开时按新输入重置
    func show(_ input: Input, beside anchorFrame: NSRect) {
        closeRequest()
        self.input = input
        let inputTextView = inputBox.textView
        inputTextView.string = ""
        // 清空后要重绘一次，占位文字才会回来（直接改 string 不触发 didChangeText）
        inputTextView.needsDisplay = true
        // 上一轮的问题不该出现在撤销栈里（⌘Z 会填回已发送的内容）
        inputTextView.undoManager?.removeAllActions()
        subtitleLabel.stringValue = input.modelName
        rebuildChips(input.shortcuts)
        renderResult(nil)
        setStatus(nil)
        updateSendButton()
        // 新一轮追问重新贴回释义弹窗旁，不继承上一次拖动的位置
        pinnedTopLeft = nil
        resizePanel()
        let screen = Self.screen(containing: anchorFrame)
        let origin = FollowUpPlacement.origin(
            size: panel.frame.size, anchor: anchorFrame, screen: screen.visibleFrame
        )
        withoutRecordingMove { panel.setFrameOrigin(origin) }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(inputTextView)
        addKeyMonitor()
        addDismissMonitor()
    }

    var isVisible: Bool { panel.isVisible }
    /// 面板窗口号（释义弹窗的「点击外部」监视据此豁免本面板）
    var windowNumber: Int { panel.windowNumber }

    /// 关闭：取消在途请求、拆监视器；幂等。onClose 由 AppDelegate 监听以恢复释义弹窗倒计时
    func close() {
        guard panel.isVisible else { return }
        closeRequest()
        removeKeyMonitor()
        removeDismissMonitor()
        panel.orderOut(nil)
        onClose?()
    }

    @objc private func closeFromButton() { close() }

    /// 取消在途追问请求并让旧代际失效（关闭 / 重新打开 / 再次发送共用）
    private func closeRequest() {
        requestTask?.cancel()
        requestTask = nil
        requestGeneration += 1
        isSending = false
    }

    // MARK: - 布局

    /// 按内容重算高度：先给足高度让栈按内容自然排版，再量栈高回填窗口
    private func resizePanel() {
        root.frame = NSRect(x: 0, y: 0, width: FollowUpPanelMetrics.width, height: 2000)
        // 两轮布局：快捷词容器在 layout 里才按宽度写回高度约束，第一轮量到的是旧值
        root.layoutSubtreeIfNeeded()
        root.layoutSubtreeIfNeeded()
        let contentHeight = ceil(stack.frame.height)
        withoutRecordingMove {
            panel.setContentSize(NSSize(
                width: FollowUpPanelMetrics.width,
                height: contentHeight + FollowUpPanelMetrics.topInset + FollowUpPanelMetrics.bottomInset
            ))
            // 用户拖动过：钉住顶边，内容往下长（否则每来一段流式回答，标题就往上爬一截）
            if let topLeft = pinnedTopLeft {
                panel.setFrameOrigin(NSPoint(x: topLeft.x, y: topLeft.y - panel.frame.height))
            }
        }
        root.frame = NSRect(origin: .zero, size: panel.contentRect(forFrameRect: panel.frame).size)
    }

    /// 程序化改窗口位置/尺寸：标记后执行，didMove 不会把它记成「用户拖动」
    private func withoutRecordingMove(_ body: () -> Void) {
        isProgrammaticMove = true
        body()
        isProgrammaticMove = false
    }

    /// 锚点所在屏幕（多点时按坐标找所在屏）
    private static func screen(containing frame: NSRect) -> NSScreen {
        let point = NSPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main ?? NSScreen()
    }

    // MARK: - 快捷提示词

    /// 按配置重建快捷按钮（点按把提示词填入输入框，可再编辑后发送）
    private func rebuildChips(_ shortcuts: [FollowUpShortcut]) {
        chipFlow.removeAll()
        chipFlow.isHidden = shortcuts.isEmpty
        for shortcut in shortcuts {
            let chip = ChipControl(title: shortcut.title)
            chip.target = self
            chip.action = #selector(chipClicked(_:))
            chip.toolTip = shortcut.prompt
            chip.identifier = NSUserInterfaceItemIdentifier(shortcut.id.uuidString)
            chip.setAccessibilityLabel("快捷提示词：\(shortcut.title)")
            chipFlow.addChip(chip)
        }
    }

    @objc private func chipClicked(_ sender: NSControl) {
        guard let id = sender.identifier?.rawValue, let uuid = UUID(uuidString: id),
              let shortcut = input?.shortcuts.first(where: { $0.id == uuid }) else { return }
        let inputTextView = inputBox.textView
        inputTextView.string = shortcut.prompt
        inputTextView.needsDisplay = true
        updateSendButton()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(inputTextView)
        // 光标移到末尾：用户往往想在快捷词基础上补充一两句
        let end = NSRange(location: (shortcut.prompt as NSString).length, length: 0)
        inputTextView.setSelectedRange(end)
        inputTextView.scrollRangeToVisible(end)
    }

    // MARK: - 发送与渲染

    private var trimmedQuestion: String {
        inputBox.textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 发送按钮只在有输入且没有在途请求时可用
    private func updateSendButton() {
        sendButton.isEnabled = !trimmedQuestion.isEmpty && !isSending
    }

    @objc private func sendFromButton() { send() }

    private func send() {
        let question = trimmedQuestion
        guard !question.isEmpty, !isSending, let input else { return }
        closeRequest() // 再次发送：旧请求立即断连而非仅丢弃结果
        requestGeneration += 1
        let generation = requestGeneration
        isSending = true
        updateSendButton()
        renderResult(nil)
        setStatus("回答中…")

        let coalescer = StreamingCoalescer { [weak self] partial in
            self?.renderResult(partial)
        }
        requestTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result: Interpretation
                if input.streams, let streaming = input.asker as? any StreamingFollowUpAsking {
                    result = try await streaming.askStreaming(
                        question, about: input.selectedText, context: input.context
                    ) { [weak self] partial in
                        guard let self, self.requestGeneration == generation, !Task.isCancelled else { return }
                        coalescer.push(partial)
                    }
                    coalescer.flush()
                } else {
                    result = try await input.asker.ask(question, about: input.selectedText, context: input.context)
                }
                guard self.requestGeneration == generation else { return }
                self.renderResult(result.content)
                self.setStatus(nil)
                self.onAnswered?(question, result)
            } catch is CancellationError {
                // 面板已关闭或已被新问题取代：静默丢弃
            } catch {
                guard self.requestGeneration == generation else { return }
                // 日志只记类别：服务端正文可能回显选中文本，不写入日志系统
                if let interpretationError = error as? InterpretationError {
                    Log.llm.error("追问失败：\(interpretationError.logCategory)")
                } else {
                    Log.llm.error("追问失败：\(type(of: error))")
                }
                let message = (error as? InterpretationError)?.userMessage ?? error.localizedDescription
                self.setStatus("未能回答：\(message)", isError: true)
            }
            if self.requestGeneration == generation {
                self.isSending = false
                self.requestTask = nil
                self.updateSendButton()
            }
        }
    }

    /// 状态行：加载中 / 错误（红）；nil 即隐藏
    private func setStatus(_ text: String?, isError: Bool = false) {
        guard let text, !text.isEmpty else {
            statusLabel.isHidden = true
            resizePanel()
            return
        }
        statusLabel.stringValue = text
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        statusLabel.isHidden = false
        resizePanel()
    }

    /// 渲染回答（Markdown）：按宽度测高，超出上限转滚动；nil 即收起结果区
    private func renderResult(_ partial: String?) {
        guard let partial else {
            scrollView.isHidden = true
            resultHeight.constant = 0
            resizePanel()
            return
        }
        let textWidth = FollowUpPanelMetrics.contentWidth
        textView.textContainer?.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        textView.textStorage?.setAttributedString(MarkdownRenderer.render(partial))
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        let used = textView.layoutManager!.usedRect(for: textView.textContainer!)
        let fullHeight = max(ceil(used.height) + 2, 20)
        textView.frame = NSRect(x: 0, y: 0, width: textWidth, height: fullHeight)
        resultHeight.constant = min(fullHeight, FollowUpPanelMetrics.maxResultHeight)
        scrollView.isHidden = false
        resizePanel()
    }

    // MARK: - 输入框委托

    /// 输入内容变化：只调整发送按钮可用性（高度固定，不随行数增长）
    func textDidChange(_ notification: Notification) {
        updateSendButton()
    }

    /// ⏎ 发送、⇧⏎ 换行。输入法组合态（拼音尚未上屏）的 ⏎ 是「确认候选词」，
    /// 多数输入法会先消费掉，但并非都可靠——有 marked text 时一律不当发送处理。
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)),
           !NSEvent.modifierFlags.contains(.shift),
           !textView.hasMarkedText() {
            send()
            return true
        }
        return false
    }

    // MARK: - 事件监视

    /// Esc 关闭：面板是 key window 时键事件进本进程，本地监视器即可消费。
    /// 释义弹窗的 Esc 监视器看到本面板可见时不处理，Esc 只关追问面板。
    func handlesEscape() -> Bool { panel.isVisible }

    private func addKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel.isVisible else { return event }
            if event.keyCode == 53 { // 53 = Esc
                self.close()
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    /// 点击面板外任意位置即关闭；释义弹窗由 companionWindowNumbers 豁免。
    /// 「常驻」开关打开时不再关闭——用户要能一边读回答一边去别的应用里操作。
    private func addDismissMonitor() {
        removeDismissMonitor()
        dismissMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, !self.pinsOnOutsideClick() else { return }
            let loc = NSEvent.mouseLocation
            let hit = NSWindow.windowNumber(at: loc, belowWindowWithWindowNumber: 0)
            if hit != self.panel.windowNumber, !self.companionWindowNumbers().contains(hit) {
                self.close()
            }
        }
    }

    private func removeDismissMonitor() {
        if let monitor = dismissMonitor {
            NSEvent.removeMonitor(monitor)
            dismissMonitor = nil
        }
    }
}

/// 面板尺寸常量：resizePanel 的高度公式与各视图约束共用同一份数值，
/// 改一处漏一处就会出现「内容被裁 / 底部多出空白」（单测断言此处，防止悄悄漂移）。
enum FollowUpPanelMetrics {
    /// 面板宽度
    static let width: CGFloat = 460
    /// 内容区左右留白
    static let inset: CGFloat = 18
    /// 内容区顶部留白（resizePanel 求总高时与约束保持同值）
    static let topInset: CGFloat = 16
    /// 内容区底部留白
    static let bottomInset: CGFloat = 16
    /// 输入区固定高度：约三行，超出在框内滚动
    static let inputHeight: CGFloat = 72
    /// 结果区上限：超过转滚动，避免长回答把面板顶出屏幕
    static let maxResultHeight: CGFloat = 320
    /// 正文可用宽度（输入区与回答区都按它排版 / 测高）
    static var contentWidth: CGFloat { width - inset * 2 }
}

/// 快捷词换行布局（纯函数，单测覆盖）：按容器宽度逐行摆放，返回每个 chip 的 frame 与总高度。
///
/// 单个 chip 宽过容器时把宽度夹到容器宽（由 `ChipControl` 在绘制时截断文字），
/// 保证任何情况下都不会画到面板外面。
enum ChipFlowMetrics {
    static func layout(
        sizes: [NSSize], width: CGFloat, spacing: CGFloat
    ) -> (frames: [NSRect], height: CGFloat) {
        guard width > 0, !sizes.isEmpty else { return ([], 0) }
        let clamped = sizes.map { NSSize(width: min($0.width, width), height: $0.height) }

        // 先折行：换行判定用「当前行宽 + 间距 + 下一个 chip」是否超出容器
        var rows: [[NSSize]] = []
        var current: [NSSize] = []
        var currentWidth: CGFloat = 0
        for size in clamped {
            let needed = current.isEmpty ? size.width : currentWidth + spacing + size.width
            if !current.isEmpty, needed > width {
                rows.append(current)
                current = [size]
                currentWidth = size.width
            } else {
                current.append(size)
                currentWidth = needed
            }
        }
        rows.append(current)

        let rowHeights = rows.map { $0.map(\.height).max() ?? 0 }
        let height = rowHeights.reduce(0, +) + spacing * CGFloat(rows.count - 1)

        // 再从容器顶部往下排：AppKit 原点在左下，第一行贴顶
        var frames: [NSRect] = []
        var top = height
        for (index, row) in rows.enumerated() {
            top -= rowHeights[index]
            var x: CGFloat = 0
            for size in row {
                frames.append(NSRect(x: x, y: top, width: size.width, height: size.height))
                x += size.width + spacing
            }
            top -= spacing
        }
        return (frames, height)
    }
}

/// 面板定位算法（纯函数，单测覆盖）：优先贴在释义弹窗右侧顶对齐，放不下改到左侧，
/// 再放不下落到下方；三种情况最后整体 clamp 进屏幕可视区。
enum FollowUpPlacement {
    /// 面板与释义弹窗的间距、与屏幕边缘的留白
    static let gap: CGFloat = 12
    static let screenInset: CGFloat = 8

    static func origin(size: NSSize, anchor: NSRect, screen: NSRect) -> NSPoint {
        var x = anchor.maxX + gap
        var y = anchor.maxY - size.height
        if x + size.width > screen.maxX - screenInset {
            x = anchor.minX - gap - size.width
        }
        if x < screen.minX + screenInset {
            x = anchor.minX
            y = anchor.minY - gap - size.height
        }
        x = min(x, screen.maxX - size.width - screenInset)
        y = min(y, screen.maxY - size.height - screenInset)
        x = max(x, screen.minX + screenInset)
        y = max(y, screen.minY + screenInset)
        return NSPoint(x: x, y: y)
    }
}

/// 输入框委托：⏎ 发送、⇧⏎ 换行（实现在 FollowUpPanel 主体内）
extension FollowUpPanel: NSTextViewDelegate {}

/// 无边框 nonactivating 面板：默认 borderless 窗口不能成为 key，这里放开才能让输入框拿键盘焦点
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 横向栈里撑开按钮组的弹性空白
private final class NonDraggableSpacer: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 1, height: 1) }
}

/// 头部（标题 / 模型名 / 关闭）容器，同时是整个面板最容易抓到的拖动把手。
///
/// 面板是 borderless nonactivating 窗口，没有系统标题栏可拖；只在窗口背景上拖动时，
/// 用户会以为「面板固定在原地」。这里显式接管按下事件走 `performDrag`，
/// 保证只有文字和按钮的位置也能拖，且不依赖窗口背景拖动是否生效。
private final class HeaderView: NSView {
    /// 拖动开始 / 结束（面板据此区分「点了一下」与真的移动过）
    var onDragBegan: (() -> Void)?
    var onDragEnded: (() -> Void)?

    /// 自己接管按下，不交给 AppKit 的背景拖动
    override var mouseDownCanMoveWindow: Bool { false }

    /// 标题与模型名是 NSTextField（NSControl 子类），默认会把按下事件吞掉，
    /// 导致「按住标题拖不动」。除关闭按钮外一律由本视图接管，整条头部都能拖
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is NSButton ? hit : self
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        onDragBegan?()
        window?.performDrag(with: event)
        onDragEnded?()
    }
}

/// 面板根视图：卡片空白处按住即可拖动窗口。
///
/// 不依赖 `NSView.mouseDownCanMoveWindow` 的默认实现——它对非不透明视图不保证返回 true，
/// 而这里的根视图本身没有背景，默认值一旦是 false，用户就会觉得「这个面板根本拖不动」。
private final class PanelRootView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// 版式容器：行与行之间的空白也能拖动窗口。
/// 输入区、头部、按钮与 chip 各自接管自己的点击，不受这里影响。
private final class DraggableStackView: NSStackView {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// 材质背景只是外观层：命中测试返回 nil，点击穿透到根视图，避免它把背景拖动吃掉
private final class PassthroughVisualEffectView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// 动态系统色写进 CALayer 前必须按当前外观解析：CGColor 取出来之后就不再随亮暗切换变化
private extension NSColor {
    func resolvedCGColor(for appearance: NSAppearance) -> CGColor {
        var resolved = cgColor
        appearance.performAsCurrentDrawingAppearance { resolved = cgColor }
        return resolved
    }
}

/// 把「我拿到了 / 失去了键盘焦点」转成闭包回调，供外层容器切换描边。
///
/// 容器自己无法可靠判断焦点（`window.firstResponder` 在面板重开、窗口失活时并不同步），
/// 而 NSTextView 的 responder 切换是准确时序点，直接在这里上报。
///
/// 占位文字也在这里画：`placeholderAttributedString` 是 NSTextField 的 API，
/// NSTextView 没有等价属性，只能在空文本时自绘一层，位置与 `textContainerInset` 对齐。
private final class FocusReportingTextView: NSTextView {
    var onFocusChange: ((Bool) -> Void)?
    /// 空文本时绘制的占位文案（命名避开 NSTextView 自身的 `placeholder` 符号）
    var placeholderText: String? {
        didSet { needsDisplay = true }
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        onFocusChange?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        onFocusChange?(false)
        return true
    }

    override func didChangeText() {
        super.didChangeText()
        // 输入清空后要被重绘一次，占位文字才会重新出现
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, let placeholderText else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let insets = textContainerInset
        let rect = NSRect(
            x: insets.width,
            y: insets.height,
            width: max(bounds.width - insets.width * 2, 0),
            height: max(bounds.height - insets.height * 2, 0)
        )
        (placeholderText as NSString).draw(in: rect, withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor.placeholderTextColor,
            .paragraphStyle: paragraph,
        ])
    }
}

/// 输入区容器：圆角矩形描边 + 内嵌 NSTextView。
///
/// 为什么不用 NSTextField：`roundedBezel` 是为单行设计的，一拉高就画成左右大圆角的拉伸胶囊、
/// 右下带硬阴影，并沿用系统粗焦点环；关掉焦点环后连聚焦反馈也没有了。
/// 这里用容器 layer 自绘描边（聚焦时换强调色），内边距交给 `textContainerInset`。
private final class InputBox: NSView {
    /// 输入正文（面板读它取问题、写它填快捷词）
    let textView = FocusReportingTextView()
    private let scrollView = NSScrollView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true

        let width = FollowUpPanelMetrics.contentWidth
        textView.frame = NSRect(x: 0, y: 0, width: width, height: FollowUpPanelMetrics.inputHeight)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isRichText = false
        textView.importsGraphics = false
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 14)
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        textView.focusRingType = .none
        textView.isContinuousSpellCheckingEnabled = true
        textView.allowsUndo = true
        textView.placeholderText = "提问，或描述想要的修改…"
        textView.setAccessibilityLabel("提问内容")
        textView.onFocusChange = { [weak self] _ in self?.applyAppearance() }

        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // 叠加式滚动条：出现时不挤占正文宽度，避免换行位置在滚动条出现前后跳动
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = textView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 不参与窗口背景拖动：点输入区空白应聚焦输入框，而不是把整个面板拖走
    override var mouseDownCanMoveWindow: Bool { false }

    override func mouseDown(with event: NSEvent) {
        // 点在描边与文字之间的内边距上也要能把光标放进输入框
        window?.makeFirstResponder(textView)
    }

    /// 填充用 `controlBackgroundColor`：亮色下是一块干净的白底输入区，
    /// 暗色下比 popover 材质略亮，比叠在粗体色上的 quaternary 更稳定
    private func applyAppearance() {
        let focused = textView.window?.firstResponder === textView
        layer?.backgroundColor = NSColor.controlBackgroundColor.resolvedCGColor(for: effectiveAppearance)
        layer?.borderColor = (focused ? NSColor.controlAccentColor : NSColor.separatorColor)
            .resolvedCGColor(for: effectiveAppearance)
        layer?.borderWidth = focused ? 1.5 : 1
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }
}

/// 快捷词胶囊。
///
/// 为什么自绘：NSButton 的 rounded bezel 绘制矩形与 `intrinsicContentSize` 不一致——
/// 按 intrinsic 摆放时文字被截断（「解释这段…」），按钮外框又比可见胶囊宽（间距看着变大）。
/// 自绘后「文字宽 + 固定内边距」就是尺寸，布局与绘制用同一份数值，不会再错位。
private final class ChipControl: NSControl {
    /// 胶囊高度（也是圆角半径的两倍：两端半圆）
    static let height: CGFloat = 24
    /// 文字左右内边距
    private static let horizontalPadding: CGFloat = 12
    private static let font = NSFont.systemFont(ofSize: 12)

    private let text: String
    private var isPressed = false {
        didSet { needsDisplay = true }
    }
    private var isHovering = false {
        didSet { needsDisplay = true }
    }
    private var trackingArea: NSTrackingArea?

    init(title: String) {
        text = title
        super.init(frame: .zero)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(textWidth) + Self.horizontalPadding * 2, height: Self.height)
    }

    private var textWidth: CGFloat {
        (text as NSString).size(withAttributes: [.font: Self.font]).width
    }

    override func draw(_ dirtyRect: NSRect) {
        // 悬停 / 按下都加深一档，让可点击性在没有边框的胶囊上也看得见
        let fill = isPressed || isHovering ? NSColor.tertiaryLabelColor : NSColor.quaternaryLabelColor
        fill.setFill()
        NSBezierPath(
            roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5),
            xRadius: bounds.height / 2,
            yRadius: bounds.height / 2
        ).fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        // 正常情况宽度由文字决定，恰好够画；只有单个 chip 宽过容器（被 clamp）时才截断
        paragraph.lineBreakMode = bounds.width + 0.5 < intrinsicContentSize.width
            ? .byTruncatingTail : .byClipping
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.font,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]
        let lineHeight = ceil(Self.font.ascender - Self.font.descender)
        let textRect = NSRect(
            x: Self.horizontalPadding,
            y: (bounds.height - lineHeight) / 2,
            width: max(bounds.width - Self.horizontalPadding * 2, 0),
            height: lineHeight
        )
        (text as NSString).draw(in: textRect, withAttributes: attributes)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    // 自绘控件的按下反馈要自己管：按下高亮、拖出取消、在胶囊内松开才触发动作
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
    }

    override func mouseDragged(with event: NSEvent) {
        isPressed = bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            sendAction(action, to: target)
        }
    }
}

/// 快捷词的流式容器：按容器宽度自动换行，高度随行数变化（通过高度约束告知外层布局）
private final class ChipFlowView: NSView {
    private var chips: [ChipControl] = []
    private let spacing: CGFloat = 8
    private var heightConstraint: NSLayoutConstraint!

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        heightConstraint.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func addChip(_ chip: ChipControl) {
        chips.append(chip)
        chip.translatesAutoresizingMaskIntoConstraints = false
        addSubview(chip)
        needsLayout = true
    }

    /// 清空已有按钮（重新打开面板时按最新配置重建）
    func removeAll() {
        for chip in chips { chip.removeFromSuperview() }
        chips = []
        // 空列表时 layout 会提前返回，高度必须在这里收回 0，否则上一轮的空白行还占着位置
        heightConstraint.constant = 0
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, !chips.isEmpty else { return }
        // 高度约束与摆放共用同一份纯逻辑，避免两处换行算法漂移
        let metrics = ChipFlowMetrics.layout(
            sizes: chips.map(\.intrinsicContentSize), width: bounds.width, spacing: spacing
        )
        if abs(heightConstraint.constant - metrics.height) > 0.5 {
            heightConstraint.constant = metrics.height
        }
        for (chip, frame) in zip(chips, metrics.frames) {
            chip.frame = frame
        }
    }
}

/// 图标按钮（关闭 ×）：符号按钮默认没有悬停反馈，这里补一层 layer 圆底，
/// 并统一符号点径与着色，避免系统默认把 × 画成粗黑字符。
private final class IconButton: NSButton {
    private var trackingArea: NSTrackingArea?
    private var isHovering = false {
        didSet { applyHoverBackground() }
    }

    init(symbol: String, accessibilityDescription: String?) {
        super.init(frame: .zero)
        isBordered = false
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityDescription)
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        contentTintColor = .secondaryLabelColor
        setAccessibilityLabel(accessibilityDescription)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize { NSSize(width: 20, height: 20) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .pointingHand)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyHoverBackground()
    }

    private func applyHoverBackground() {
        guard isHovering else {
            layer?.backgroundColor = nil
            return
        }
        layer?.backgroundColor = NSColor.quaternaryLabelColor.resolvedCGColor(for: effectiveAppearance)
    }
}

/// 发送按钮（面板唯一主动作）。
///
/// 为什么不直接用 NSButton：着色 bezel（`bezelColor = .controlAccentColor`）在 Sonoma 风格下
/// 画成淡色底 + 深色字，`attributedTitle` 的白字不被采用，主次看不出来。
/// 自绘强调色实心圆角 + 白字，禁用态降为系统禁用色。
private final class PrimaryButton: NSButton {
    private static let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
    /// 文字左右内边距 / 上下内边距
    private static let horizontalPadding: CGFloat = 16
    private static let verticalPadding: CGFloat = 6
    private var isPressed = false {
        didSet { needsDisplay = true }
    }

    init(title: String) {
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        wantsLayer = true
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isEnabled: Bool {
        didSet { needsDisplay = true }
    }

    override var intrinsicContentSize: NSSize {
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: Self.font]).width)
        let lineHeight = ceil(Self.font.ascender - Self.font.descender)
        return NSSize(
            width: textWidth + Self.horizontalPadding * 2,
            height: lineHeight + Self.verticalPadding * 2
        )
    }

    /// 跟踪与 sendAction 仍交给 NSButton，只借它包住按下区间给自己加深底色
    override func mouseDown(with event: NSEvent) {
        isPressed = true
        super.mouseDown(with: event)
        isPressed = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let fill: NSColor
        if !isEnabled {
            fill = NSColor.quaternaryLabelColor
        } else if isPressed {
            fill = NSColor.controlAccentColor.withSystemEffect(.pressed)
        } else {
            fill = NSColor.controlAccentColor
        }
        fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.font,
            .foregroundColor: isEnabled ? NSColor.white : NSColor.disabledControlTextColor,
            .paragraphStyle: paragraph,
        ]
        let lineHeight = ceil(Self.font.ascender - Self.font.descender)
        let textRect = NSRect(
            x: Self.horizontalPadding,
            y: (bounds.height - lineHeight) / 2,
            width: max(bounds.width - Self.horizontalPadding * 2, 0),
            height: lineHeight
        )
        (title as NSString).draw(in: textRect, withAttributes: attributes)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isEnabled { addCursorRect(bounds, cursor: .pointingHand) }
    }
}

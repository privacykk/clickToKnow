import AppKit

/// 对选中内容提问的伴随面板：从释义弹窗的「提问」按钮打开，与释义弹窗并存。
///
/// 形态是一段**多轮对话**：上方是对话记录（问题气泡 + 回答正文，可滚动），下方是输入区；
/// 每次发送都会把已完成的往来回传给模型，后续提问能接着上文，而不是每轮从零开始。
///
/// 与 ResultPopover 的根本差别是焦点模型：输入框必须拿到键盘焦点。这里用 nonactivating 面板
/// （与 Spotlight 同机制）在不激活本应用的前提下成为 key window，原应用仍在前台，
/// 关闭后无需把焦点还回去，也不会打断用户正在操作的窗口。
///
/// 请求由本面板自管（关闭即 cancel），不走 QuerySession 代际——它是对已有释义的追问，
/// 不与释义查询竞争同一个弹窗。对话本身是独立的：释义弹窗关闭不会连带关掉这里
/// （素材随首次打开时的 Input 一起持有），只有新查询 / 配置变更才由 AppDelegate 收口关闭。
///
/// 文件分工：本文件只放控制器与尺寸常量；定位算法见 FollowUpPlacement.swift，
/// 自绘视图与容器见 FollowUpPanelViews.swift。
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
    /// 对话记录（问题气泡靠右、回答左对齐铺满，整体可滚动）
    private let transcript = ChatTranscriptView()
    private let sendButton = PrimaryButton(title: "发送")
    /// 输入区固定高度（buildViews 里创建）
    private var inputHeightConstraint: NSLayoutConstraint!
    /// 对话记录区高度：固定值，新回答在区内滚动而不是把窗口越撑越高
    private var transcriptHeightConstraint: NSLayoutConstraint!

    private var input: Input?
    /// 已完成的对话轮次（只含成功轮次），下一问连同它一起回传给模型
    private var history: [FollowUpTurn] = []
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
        backdrop.layer?.cornerRadius = CTKRadius.card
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

        titleLabel.font = .systemFont(ofSize: CTKFont.title, weight: .semibold)
        titleLabel.alignment = .left
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        closeButton.target = self
        closeButton.action = #selector(closeFromButton)
        closeButton.toolTip = "关闭"

        // 模型名是次要信息：贴标题下方 2pt，左对齐，字号小于标题
        subtitleLabel.font = .systemFont(ofSize: CTKFont.secondary)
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

        statusLabel.font = .systemFont(ofSize: CTKFont.secondary)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.isHidden = true

        // 对话区高度固定：问答都在区内滚动，窗口本身不随回答长度呼吸
        transcriptHeightConstraint = transcript.heightAnchor.constraint(
            equalToConstant: FollowUpPanelMetrics.transcriptHeight
        )

        sendButton.target = self
        sendButton.action = #selector(sendFromButton)
        sendButton.toolTip = "⏎ 发送，⇧⏎ 换行"
        let footer = NSStackView(views: [NonDraggableSpacer(), sendButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.views[0].setContentHuggingPriority(.defaultLow, for: .horizontal)

        // 自上而下：标题 → 对话记录 → 状态 → 快捷词 → 输入框 → 发送
        for view in [header, transcript, statusLabel, chipFlow, inputBox, footer] {
            stack.addArrangedSubview(view)
        }
        // 分层间距：头部→对话区→输入区逐级收紧
        stack.setCustomSpacing(10, after: header)
        stack.setCustomSpacing(8, after: transcript)
        stack.setCustomSpacing(8, after: statusLabel)
        stack.setCustomSpacing(6, after: chipFlow)
        stack.setCustomSpacing(8, after: inputBox)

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
            transcriptHeightConstraint,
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
        // 新一次查询：上一段对话与它的素材一起作废，从空对话重新开始
        history.removeAll()
        transcript.reset()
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
        // 本轮请求带上的历史：只取最近若干轮成功往来（轮数由设置项决定），失败轮次不进数组
        let turns = FollowUpPrompt.historyForRequest(
            history, limit: AppConfig.shared.followUpHistoryTurns
        )
        isSending = true
        updateSendButton()
        setStatus("回答中…")
        clearInput()

        // 先把提问与回答占位挂进对话记录，再开始流式输出：用户立刻能看到自己发了什么
        transcript.appendQuestion(question)
        let answerView = transcript.beginAnswer()

        let coalescer = StreamingCoalescer { [weak self] partial in
            guard let self, self.requestGeneration == generation else { return }
            answerView.render(markdown: partial)
            self.transcript.scrollToBottom()
        }
        requestTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result: Interpretation
                if input.streams, let streaming = input.asker as? any StreamingFollowUpAsking {
                    result = try await streaming.askStreaming(
                        question, about: input.selectedText, context: input.context,
                        history: turns
                    ) { [weak self] partial in
                        guard let self, self.requestGeneration == generation, !Task.isCancelled else { return }
                        coalescer.push(partial)
                    }
                    coalescer.flush()
                } else {
                    result = try await input.asker.ask(
                        question, about: input.selectedText, context: input.context, history: turns
                    )
                }
                guard self.requestGeneration == generation else { return }
                answerView.render(markdown: result.content)
                // 成功轮次才进对话历史：失败的回答不能当作上文回传给模型
                self.history.append(FollowUpTurn(question: question, answer: result.content))
                self.transcript.scrollToBottom()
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
                answerView.renderError(message)
                self.transcript.scrollToBottom()
                self.setStatus("未能回答：\(message)", isError: true)
            }
            if self.requestGeneration == generation {
                self.isSending = false
                self.requestTask = nil
                self.updateSendButton()
            }
        }
    }

    /// 发送后清空输入区（问题已经以气泡形式留在对话里；失败可从气泡原文重发）
    private func clearInput() {
        let textView = inputBox.textView
        textView.string = ""
        textView.needsDisplay = true
        textView.undoManager?.removeAllActions()
        updateSendButton()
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
    /// 对话记录区高度：固定高度 + 内部滚动，问答再长也不会把窗口顶出屏幕
    static let transcriptHeight: CGFloat = 300
    /// 正文可用宽度（输入区与对话区都按它排版 / 测高）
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

/// 输入框委托：⏎ 发送、⇧⏎ 换行（实现在 FollowUpPanel 主体内）
extension FollowUpPanel: NSTextViewDelegate {}

/// 无边框 nonactivating 面板：默认 borderless 窗口不能成为 key，这里放开才能让输入框拿键盘焦点
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 横向栈里撑开按钮组的弹性空白。
/// 留在本文件而非 FollowUpPanelViews.swift：ResultPopover.swift 已有同名文件私有类型，
/// 提为 internal 会与之重名冲突。
private final class NonDraggableSpacer: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 1, height: 1) }
}

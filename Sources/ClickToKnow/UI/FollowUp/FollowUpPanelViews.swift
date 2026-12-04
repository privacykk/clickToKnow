import AppKit

// 追问面板的视图层：自绘控件与容器都在这里，FollowUpPanel.swift 只保留控制器
// （窗口装配、请求生命周期、事件监视）。类型保持模块内可见，供控制器直接构造。
// 例外：NonDraggableSpacer 仍留在控制器文件里——ResultPopover.swift 已有一个同名的
// 文件私有类型，同名 internal 声明会与之冲突（invalid redeclaration）。

/// 头部（标题 / 模型名 / 关闭）容器，同时是整个面板最容易抓到的拖动把手。
///
/// 面板是 borderless nonactivating 窗口，没有系统标题栏可拖；只在窗口背景上拖动时，
/// 用户会以为「面板固定在原地」。这里显式接管按下事件走 `performDrag`，
/// 保证只有文字和按钮的位置也能拖，且不依赖窗口背景拖动是否生效。
final class HeaderView: NSView {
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
final class PanelRootView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// 版式容器：行与行之间的空白也能拖动窗口。
/// 输入区、头部、按钮与 chip 各自接管自己的点击，不受这里影响。
final class DraggableStackView: NSStackView {
    override var mouseDownCanMoveWindow: Bool { true }
}

/// 材质背景只是外观层：命中测试返回 nil，点击穿透到根视图，避免它把背景拖动吃掉
final class PassthroughVisualEffectView: NSVisualEffectView {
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

/// 面板分区表面：自绘底色 / 描边 / 指定圆角 / 单边分隔线，内部带一个纵向内容栈。
///
/// 追问面板原先整块都是同一种 popover 材质，标题栏、对话区、输入区三段分不开
/// （实机截图：色块全一样，看不出层次）。这里把每一段做成有自己底色的分区：
/// 贴面板边缘的分区只圆贴边的那两个角（与面板外框同半径），段与段之间用 1pt 分隔线切开，
/// 对话区再单独套一层卡片底色。分区自带宽高内边距，所以主栈可以贴满面板宽度。
final class PanelSectionView: NSView {
    /// 分隔线贴哪条边（标题栏在底边、输入区在顶边，避免相邻两段各画一条叠成 2pt）
    enum Separator {
        case none
        case top
        case bottom
    }

    /// 分区内部的内容栈（纵向）：行与行之间的空白同样可以拖动窗口
    let stack = DraggableStackView()

    private let fillColor: NSColor
    private let borderColor: NSColor?
    private let separator: Separator
    private var separatorLine: NSView?

    init(
        fill: NSColor,
        border: NSColor? = nil,
        cornerRadius: CGFloat = 0,
        maskedCorners: CACornerMask = [],
        separator: Separator = .none,
        insets: NSEdgeInsets
    ) {
        fillColor = fill
        borderColor = border
        self.separator = separator
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.maskedCorners = maskedCorners
        layer?.borderWidth = border == nil ? 0 : 0.5

        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 8
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
        ])

        if separator != .none {
            let line = NSView()
            line.translatesAutoresizingMaskIntoConstraints = false
            line.wantsLayer = true
            addSubview(line)
            let edge = separator == .top ? line.topAnchor : line.bottomAnchor
            NSLayoutConstraint.activate([
                line.leadingAnchor.constraint(equalTo: leadingAnchor),
                line.trailingAnchor.constraint(equalTo: trailingAnchor),
                edge.constraint(equalTo: separator == .top ? topAnchor : bottomAnchor),
                line.heightAnchor.constraint(equalToConstant: 1),
            ])
            separatorLine = line
        }
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 往分区里加一行。
    ///
    /// 行的宽度用**显式必需约束**钉满内容栈：只靠 `NSStackView.alignment = .width` 时，
    /// 多个「自身没有固有宽度」的行（输入框、快捷词容器、按钮行）组合在一起会被求解器放弃拉伸，
    /// 整个分区塌成内容的最小宽度（实机探针：输入区塌到 103pt，输入框只剩 67pt）。
    func addRow(_ view: NSView) {
        stack.addArrangedSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
    }

    /// 分区底色也是拖动把手：按住标题栏 / 输入区的空白处能拖走面板
    override var mouseDownCanMoveWindow: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        layer?.backgroundColor = fillColor.resolvedCGColor(for: effectiveAppearance)
        layer?.borderColor = borderColor?.resolvedCGColor(for: effectiveAppearance)
        separatorLine?.layer?.backgroundColor = NSColor.separatorColor
            .resolvedCGColor(for: effectiveAppearance)
    }
}

/// 把「我拿到了 / 失去了键盘焦点」转成闭包回调，供外层容器切换描边。
///
/// 容器自己无法可靠判断焦点（`window.firstResponder` 在面板重开、窗口失活时并不同步），
/// 而 NSTextView 的 responder 切换是准确时序点，直接在这里上报。
///
/// 占位文字也在这里画：`placeholderAttributedString` 是 NSTextField 的 API，
/// NSTextView 没有等价属性，只能在空文本时自绘一层，位置与 `textContainerInset` 对齐。
final class FocusReportingTextView: NSTextView {
    var onFocusChange: ((Bool) -> Void)?
    /// 文本变化后的回调：容器借此把排版宽度 / 高度重新钉回自身尺寸
    var onTextChanged: (() -> Void)?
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
        onTextChanged?()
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
            .font: font ?? NSFont.systemFont(ofSize: CTKFont.body),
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
///
/// 换行宽度由本容器独占：`autoresizingMask` 与 `widthTracksTextView` 全部关掉，
/// 文本视图宽度与文本容器宽度都在 `syncTextGeometry()` 里按 `bounds` 回填。
/// 交给 AppKit 联动时，一旦文本视图被撑宽（autoresizing 按 margin 记账，父视图宽度变化会把
/// 文档视图一起放大），排版宽度就停在错误值上：整行不换行、文字在输入框右边缘被裁掉。
final class InputBox: NSView {
    /// 输入正文（面板读它取问题、写它填快捷词）
    let textView = FocusReportingTextView()
    private let scrollView = NSScrollView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = CTKRadius.control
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
        textView.font = .systemFont(ofSize: CTKFont.body)
        textView.textContainerInset = NSSize(width: 10, height: 8)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        // 宽度只认 bounds：这两项交给 AppKit 就会按父视图的宽度变化记账，把文档视图撑宽
        textView.autoresizingMask = []
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: max(width - textView.textContainerInset.width * 2, 1),
            height: .greatestFiniteMagnitude
        )
        textView.focusRingType = .none
        textView.isContinuousSpellCheckingEnabled = true
        textView.allowsUndo = true
        textView.placeholderText = "输入要追问的问题…"
        textView.setAccessibilityLabel("提问内容")
        textView.onFocusChange = { [weak self] _ in self?.applyAppearance() }
        textView.onTextChanged = { [weak self] in self?.syncTextGeometry(keepCaretVisible: true) }

        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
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

    override func layout() {
        super.layout()
        syncTextGeometry(keepCaretVisible: false)
    }

    /// 把排版宽度钉回容器自身宽度，文本视图高度跟随内容（超出部分在框内滚动）。
    /// 宽度被动过就整段排版失效重算，否则旧行宽的折行结果还留在屏幕上。
    func syncTextGeometry(keepCaretVisible: Bool) {
        let width = bounds.width
        guard width > 0, let container = textView.textContainer,
              let manager = textView.layoutManager else { return }
        let inset = textView.textContainerInset
        let containerWidth = max(width - inset.width * 2, 1)
        var widthChanged = false

        if abs(textView.frame.width - width) > 0.5 {
            textView.setFrameSize(NSSize(width: width, height: textView.frame.height))
            widthChanged = true
        }
        if abs(container.containerSize.width - containerWidth) > 0.5 {
            container.containerSize = NSSize(width: containerWidth, height: .greatestFiniteMagnitude)
            widthChanged = true
        }
        if widthChanged, let storage = textView.textStorage, storage.length > 0 {
            manager.invalidateLayout(
                forCharacterRange: NSRange(location: 0, length: storage.length),
                actualCharacterRange: nil
            )
        }

        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        let height = max(ceil(used.height) + inset.height * 2, bounds.height)
        if abs(textView.frame.height - height) > 0.5 {
            textView.setFrameSize(NSSize(width: textView.frame.width, height: height))
        }
        if widthChanged || keepCaretVisible {
            // 宽度被拉回后插入点可能落到可视区外，重新滚进来
            textView.scrollRangeToVisible(textView.selectedRange())
        }
    }

    /// 程序化写入文本（打开时清空 / 点快捷词填充 / 发送后清空）。
    /// 直接改 `string` 不触发 `didChangeText`，排版几何不会自己回填，这里补一次同步
    func setText(_ text: String) {
        textView.string = text
        // 占位文字要重绘一次才回来（直接改 string 不触发重绘）
        textView.needsDisplay = true
        syncTextGeometry(keepCaretVisible: true)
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
final class ChipControl: NSControl {
    /// 胶囊高度（也是圆角半径的两倍：两端半圆）
    static let height: CGFloat = 24
    /// 文字左右内边距
    private static let horizontalPadding: CGFloat = 12
    private static let font = NSFont.systemFont(ofSize: CTKFont.secondary)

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
final class ChipFlowView: NSView {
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
final class IconButton: NSButton {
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
/// 自绘强调色实心圆角 + 强调色上的标准文字色，禁用态降为系统禁用色。
final class PrimaryButton: NSButton {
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
        NSBezierPath(roundedRect: bounds, xRadius: CTKRadius.control, yRadius: CTKRadius.control).fill()

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Self.font,
            .foregroundColor: isEnabled ? NSColor.alternateSelectedControlTextColor : NSColor.disabledControlTextColor,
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

// MARK: - 多轮对话

/// 对话记录容器：问题气泡靠右、回答左对齐铺满，整体放进滚动区；
/// 新提问总是滚到底，流式增量只在用户仍停在底部时才自动跟随——
/// 用户往上翻看上一轮时不会被每帧增量拽回底部。
///
/// 滚动区用「文档视图与 clipView 同宽 + 栈撑高」的 Auto Layout 写法：
/// 文档视图高度由内容决定，而不是被固定成可视高度（否则底部内容永远滚不出来）。
final class ChatTranscriptView: NSView {
    private let scrollView = NSScrollView()
    private let document = FlippedDocumentView()
    private let stack = NSStackView()
    /// 空对话时的提示：告诉用户这里可以连续追问，而不是一块空白
    private let hintLabel = NSTextField(wrappingLabelWithString: "对选中的内容提问，可连续追问；回答会保留在对话里。")
    /// 用户是否停在底部附近（判定阈值见 `bottomTolerance`）：流式增量据此决定是否自动跟随
    private(set) var sticksToBottom = true

    /// 距底部的容差：滚动条取整 / 弹性回弹的几像素抖动不该让跟随中断
    static let bottomTolerance: CGFloat = 24
    /// 上一轮回答与下一个问题之间的间距（比行内间距大得多，轮次边界一眼可辨）
    static let turnSpacing: CGFloat = 28

    /// 回答正文宽度：比对话区略窄，避免换行宽度正好卡在滚动条 / 圆角边缘
    private static var answerTextWidth: CGFloat { FollowUpPanelMetrics.contentWidth - 6 }
    /// 问题气泡可用宽度（再乘 `ChatBubbleMetrics.maxWidthRatio`）
    private static var questionMaxWidth: CGFloat { FollowUpPanelMetrics.contentWidth - 12 }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        scrollView.hasVerticalScroller = true
        // 滚动条常显（半透明叠加）：长回答默认只露出一截，常显滚动条才看得出"下面还有"
        scrollView.autohidesScrollers = false
        // 叠加式滚动条：出现时不挤占正文宽度，表格/长回答的换行位置不会跳动
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        document.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scrollView.documentView = document
        addSubview(scrollView)

        hintLabel.font = .systemFont(ofSize: CTKFont.secondary)
        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.alignment = .left
        stack.addArrangedSubview(hintLabel)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),

            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -2),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -2),
        ])

        // 监听滚动位置：用户往上翻时中断自动跟随，翻回底部附近时恢复
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clipBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// 滚轮交给滚动区；空白处不参与窗口拖动（标题区仍是拖动把手）
    override var mouseDownCanMoveWindow: Bool { false }

    /// 清空整段对话（新一次查询 / 重新打开面板）
    func reset() {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        hintLabel.isHidden = false
        stack.addArrangedSubview(hintLabel)
        needsLayout = true
        scrollToTop()
        // scrollToTop 会在旧内容还在时触发滚动监听、把跟随判成「已离开底部」，这里显式复位
        sticksToBottom = true
    }

    /// 追加一条用户提问（问题气泡靠右）：无论用户之前翻到哪里，新提问总是滚到底
    func appendQuestion(_ text: String) {
        hintLabel.isHidden = true
        // 上一轮回答与新问题之间留出更大的间距，轮次边界一眼可辨
        if let previous = stack.arrangedSubviews.last, previous !== hintLabel {
            stack.setCustomSpacing(Self.turnSpacing, after: previous)
        }
        stack.addArrangedSubview(ChatQuestionRow(text: text, maxWidth: Self.questionMaxWidth))
        needsLayout = true
        scrollToBottom(force: true)
    }

    /// 为最新的提问创建回答块：先挂一个空块，后续增量/结果都渲染到它上面
    func beginAnswer() -> ChatAnswerView {
        let answer = ChatAnswerView(textWidth: Self.answerTextWidth)
        stack.addArrangedSubview(answer)
        needsLayout = true
        scrollToBottom(force: true)
        return answer
    }

    /// 滚到底部：内容比可视区矮时停在顶部，流式增量每帧调用也不会越界。
    /// 默认只在用户仍停在底部时跟随（翻看上一轮时不被拽回）；`force` 用于新提问等必须到底的场景。
    func scrollToBottom(force: Bool = false) {
        guard force || sticksToBottom else { return }
        layoutSubtreeIfNeeded()
        document.layoutSubtreeIfNeeded()
        let clipView = scrollView.contentView
        let y = max(0, document.frame.height - clipView.bounds.height)
        clipView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(clipView)
    }

    /// 当前可视区距文档底部的距离（内容不足一屏时为负）
    private var distanceToBottom: CGFloat {
        document.frame.height - scrollView.contentView.bounds.maxY
    }

    /// 滚动位置变化：按几何位置重判是否停在底部，而不是在滚轮事件里猜「用户意图」
    @objc private func clipBoundsDidChange() {
        sticksToBottom = distanceToBottom <= Self.bottomTolerance
    }

    private func scrollToTop() {
        layoutSubtreeIfNeeded()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}

/// 翻转坐标的滚动文档视图：对话从顶部往下排，滚动位置 0 即顶部
private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// 问题气泡行：气泡贴右，左侧留出空白形成「我说的话」的视觉方向
final class ChatQuestionRow: NSView {
    init(text: String, maxWidth: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let bubble = ChatBubbleView(text: text, maxWidth: maxWidth)
        bubble.translatesAutoresizingMaskIntoConstraints = false
        addSubview(bubble)
        NSLayoutConstraint.activate([
            bubble.topAnchor.constraint(equalTo: topAnchor),
            bubble.bottomAnchor.constraint(equalTo: bottomAnchor),
            bubble.trailingAnchor.constraint(equalTo: trailingAnchor),
            bubble.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
            bubble.widthAnchor.constraint(equalToConstant: bubble.size.width),
            bubble.heightAnchor.constraint(equalToConstant: bubble.size.height),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// 强调色浅底圆角气泡：文字按实测尺寸定宽换行（不依赖 Auto Layout 的换行测高，
/// 避免长问题被压成一行或高度少一行）。
final class ChatBubbleView: NSView {
    /// 气泡尺寸（构造时算好，行内约束直接使用）
    let size: NSSize
    private let label: NSTextField

    init(text: String, maxWidth: CGFloat) {
        size = ChatBubbleMetrics.size(for: text, maxWidth: maxWidth)
        label = NSTextField(wrappingLabelWithString: text)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = ChatBubbleMetrics.cornerRadius
        layer?.masksToBounds = true
        label.font = ChatBubbleMetrics.font
        label.textColor = .labelColor
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.preferredMaxLayoutWidth = size.width - ChatBubbleMetrics.padding.width * 2
        label.frame = NSRect(
            x: ChatBubbleMetrics.padding.width,
            y: ChatBubbleMetrics.padding.height,
            width: size.width - ChatBubbleMetrics.padding.width * 2,
            height: size.height - ChatBubbleMetrics.padding.height * 2
        )
        addSubview(label)
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16)
            .resolvedCGColor(for: effectiveAppearance)
    }
}

/// 回答块：Markdown 渲染进只读 NSTextView，高度按排版结果回填。
/// 与结果弹窗同一套测高方式（固定容器宽 → usedRect → 回填高度约束），
/// 这样表格 / 列表 / 代码块在流式增量里也不会被裁掉最后一行。
final class ChatAnswerView: NSView {
    private let textView = NSTextView()
    private var heightConstraint: NSLayoutConstraint!
    private let textWidth: CGFloat

    init(textWidth: CGFloat) {
        self.textWidth = textWidth
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        // 手动用 containerSize 控制换行宽度，避免被 textView.frame 覆盖
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        addSubview(textView)

        heightConstraint = heightAnchor.constraint(equalToConstant: 1)
        heightConstraint.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        textView.frame = NSRect(x: 0, y: 0, width: textWidth, height: bounds.height)
    }

    /// 渲染 Markdown 回答（流式增量与最终结果共用）
    func render(markdown: String) {
        set(MarkdownRenderer.render(markdown))
    }

    /// 失败时的回答位置直接显示错误文案（问题气泡留在对话里，便于对照重发）
    func renderError(_ message: String) {
        set(NSAttributedString(string: message, attributes: [
            .font: NSFont.systemFont(ofSize: CTKFont.secondary),
            .foregroundColor: NSColor.systemRed,
        ]))
    }

    private func set(_ attributed: NSAttributedString) {
        textView.textContainer?.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        textView.textStorage?.setAttributedString(attributed)
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
        let used = textView.layoutManager!.usedRect(for: textView.textContainer!)
        // 留 2pt 余量：取整误差不至于把最后一行切掉
        let height = max(ceil(used.height) + 2, 1)
        heightConstraint.constant = height
        textView.frame = NSRect(x: 0, y: 0, width: textWidth, height: height)
        superview?.needsLayout = true
        superview?.superview?.needsLayout = true
    }
}

/// 问题气泡尺寸计算（纯函数，单测覆盖）：宽度取「单行文字宽 + 内边距」，
/// 超过对话区 78% 时夹到上限，再按夹后的宽度算换行高度。
///
/// 单行宽与折行高都按 `NSTextField` 的真实排版测量，而不是 NSString 的裸宽度：
/// NSTextFieldCell 的折行阈值比 `size(withAttributes:)` 宽约 4pt，用裸宽度定宽时
/// 气泡看着够宽、实际却折了行，第二行又被只容纳一行的高度整行裁掉（实机事故：
/// 「这个开发工具怎么样，有什么功能值得使用」少了末尾两个字）。
enum ChatBubbleMetrics {
    static let font = NSFont.systemFont(ofSize: CTKFont.body)
    /// 文字左右 / 上下内边距
    static let padding = NSSize(width: 10, height: 6)
    static let cornerRadius: CGFloat = 10
    /// 气泡最大宽度占对话区宽度的比例（留出对侧空白，视觉方向才像「我发的」）
    static let maxWidthRatio: CGFloat = 0.78
    /// 测量用的无限宽 / 高：只借用排版结果，不参与可视布局
    private static let unbounded: CGFloat = 10_000

    static func size(for text: String, maxWidth: CGFloat) -> NSSize {
        let limit = max(floor(maxWidth * maxWidthRatio), 1)
        let singleLine = measuredSize(for: text, width: unbounded)
        let width = min(ceil(singleLine.width) + padding.width * 2, limit)
        let textWidth = max(width - padding.width * 2, 1)
        let wrapped = measuredSize(for: text, width: textWidth)
        let lineHeight = ceil(font.ascender - font.descender)
        return NSSize(
            width: ceil(width),
            height: max(ceil(wrapped.height), lineHeight) + padding.height * 2
        )
    }

    /// 与 `ChatBubbleView` 里的 label 同配置排版测量（字体与折行模式必须保持一致，
    /// 否则测量结果和绘制又会分叉）
    private static func measuredSize(for text: String, width: CGFloat) -> NSSize {
        guard !text.isEmpty else { return .zero }
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = font
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        let bounds = NSRect(x: 0, y: 0, width: width, height: unbounded)
        return label.cell?.cellSize(forBounds: bounds) ?? .zero
    }
}

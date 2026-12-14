import AppKit
import ApplicationServices

/// AX 直读选中文本：主取词路径。相对模拟 ⌘C 的优势——
/// 不碰剪贴板（无快照/恢复竞态）、对禁复制应用（受保护 PDF 等）有效、
/// 顺带拿选区屏幕矩形（弹窗贴选区而非鼠标）与前后文（LLM 领域判断素材）。
///
/// 读取失败（目标应用未实现 AX、返回空、IPC 超时）返回 nil，调用方回退 ⌘C 路径。
enum AXSelectionReader {
    struct Result: Sendable {
        let text: String
        /// 选区在屏幕上的矩形（AppKit 左下原点坐标系）；取不到为 nil（弹窗回退鼠标定位）
        let rect: NSRect?
        /// 选区前后文（约 ±`contextCharacterLimit` 字符，默认可配）；取不到为 nil
        let context: String?
    }

    /// 单次取词等待 AX 的总预算
    static let defaultTimeout: TimeInterval = 0.4

    /// 单次 AX IPC 的 messaging timeout。
    /// 系统默认 6 秒，远大于我们的 400ms 预算：不设的话「外层超时返回、后台线程仍挂着 IPC」
    /// 会一直占着线程，快速连按慢应用时未完成调用持续累积。压到 200ms 让 IPC 自己先失败。
    static let messagingTimeout: Float = 0.2

    /// 读取前台应用选区（主线程调用：NSScreen / NSWorkspace 有线程约束）。
    /// AX IPC 在后台队列执行并用 continuation 等待——主线程不再 semaphore 同步阻塞。
    @MainActor
    static func readFrontmost(
        timeout: TimeInterval = defaultTimeout,
        includeContext: Bool = true,
        contextLimit: Int = AppConfig.defaultContextCharacterLimit
    ) async -> Result? {
        // 前台应用即取词目标：全局热键触发时本应用并未激活，frontmost 仍是用户正在用的 App
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        // 坐标翻转需要主屏高度：NSScreen 只能在主线程访问，提前取好传入后台
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return await read(pid: app.processIdentifier, primaryHeight: primaryHeight, timeout: timeout,
                          includeContext: includeContext, contextLimit: contextLimit)
    }

    /// 异步读取指定进程的选区：超时返回 nil（调用方回退 ⌘C）。
    /// 超时后仍卡住的 IPC 线程由 messaging timeout 兜底结束，不会被无限期占用。
    static func read(
        pid: pid_t, primaryHeight: CGFloat, timeout: TimeInterval = defaultTimeout, includeContext: Bool = true,
        contextLimit: Int = AppConfig.defaultContextCharacterLimit
    ) async -> Result? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Result?, Never>) in
            // 工作线程与超时定时器会竞争同一个 continuation，必须保证只 resume 一次
            let gate = ResumeGate()
            DispatchQueue.global(qos: .userInitiated).async {
                let result = readViaAX(
                    pid: pid, primaryHeight: primaryHeight,
                    includeContext: includeContext, contextLimit: contextLimit
                )
                gate.resume(continuation, with: result)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                gate.resume(continuation, with: nil)
            }
        }
    }

    // MARK: - AX IPC（后台线程）

    private static func readViaAX(
        pid: pid_t, primaryHeight: CGFloat, includeContext: Bool, contextLimit: Int
    ) -> Result? {
        let appElement = AXUIElementCreateApplication(pid)
        // 先设 messaging timeout：后面每一次 IPC 都受它约束
        AXUIElementSetMessagingTimeout(appElement, messagingTimeout)
        var focusedRef: CFTypeRef?
        var focusedError = AXUIElementCopyAttributeValue(
            appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef
        )
        if focusedError != .success {
            // Chromium 系（Chrome / Edge / Electron 应用）在没有任何辅助技术接入时**不构建 AX 树**：
            // 连 kAXFocusedUIElement 都返回 NoValue，选中文本自然无从读取。这里有别于「读不到选区」，
            // 是整个应用的 AX 都没开——先请它按需开启，再重试一次。
            Log.selection.debug("AX 聚焦元素不可得：pid=\(pid)，err=\(focusedError.rawValue)，尝试按需开启目标应用辅助功能")
            focusedRef = nil
            if enableAccessibilityIfNeeded(appElement) {
                focusedError = AXUIElementCopyAttributeValue(
                    appElement, kAXFocusedUIElementAttribute as CFString, &focusedRef
                )
                Log.selection.debug("按需开启后重试聚焦元素：err=\(focusedError.rawValue)")
            }
        }
        guard focusedError == .success, let focusedRef else {
            Log.selection.debug("AX 聚焦元素仍不可得：pid=\(pid)，err=\(focusedError.rawValue)")
            return nil
        }
        // AX 约定：focused UI element 属性必为 AXUIElement，强转是标准用法
        let focused = focusedRef as! AXUIElement
        // 子元素的超时不随父元素继承，逐个设置
        AXUIElementSetMessagingTimeout(focused, messagingTimeout)

        // 选区文本不一定在「聚焦元素」上：Safari / Chrome 等浏览器把网页文本与选中区间
        // 挂在 AXWebArea（网页文本区）上，聚焦元素可能只是它的子节点或外层分组。
        // 因此沿祖先链由近及远找第一处「确实有选中文本」的元素；命中后，选区的字符区间、
        // 屏幕矩形与前后文都用**同一个元素**解析——属性分散在不同层级会导致矩形与文本错位。
        for (depth, element) in elementChain(from: focused, limit: Self.ancestorSearchDepth).enumerated() {
            AXUIElementSetMessagingTimeout(element, messagingTimeout)
            guard let text = selectedText(of: element, depth: depth) else { continue }
            let range = selectedRange(of: element)
            // 选区矩形优先按字符区间算；Chrome 等不暴露 AXSelectedTextRange 的实现
            // 再退回文本标记范围的位置（否则弹窗只能贴鼠标，遮住选中的那行字）
            let rect = range.flatMap { selectionRect(of: element, range: $0, primaryHeight: primaryHeight) }
                ?? markerRect(of: element, primaryHeight: primaryHeight)
            return Result(
                text: text,
                rect: rect,
                context: includeContext
                    ? range.flatMap {
                        surroundingContext(of: element, range: $0, selectedText: text, limit: contextLimit)
                    }
                    : nil
            )
        }

        // 网页文本区的另一种常见形态：只暴露 AXSelectedTextMarkerRange，
        // AXSelectedText 为空。用文本标记范围取纯文本与选区矩形（矩形拿不到时退回鼠标定位）。
        if let selection = markerSelection(of: focused, primaryHeight: primaryHeight) {
            Log.selection.debug("AX 选中文本取自文本标记范围：\(selection.text.count) 字符")
            return Result(text: selection.text, rect: selection.rect, context: nil)
        }
        Log.selection.debug("AX 未取得选中文本：pid=\(pid)，聚焦元素 role=\(role(of: focused))")
        return nil
    }

    /// 请目标应用按需开启辅助功能（Chromium / Electron 默认不构建 AX 树）。
    ///
    /// 两个属性都是这类应用公开支持的通道：`AXManualAccessibility` 是 Chromium 的「手动开启」入口，
    /// `AXEnhancedUserInterface` 是 VoiceOver 等辅助技术走的入口，任一成功即视为已请求。
    /// 开启状态留在目标进程内（与接了一个读屏软件等效），因此**不在读完后立刻关掉**：
    /// 反复开关会让每次取词都多付一次树重建的开销，而代价（该应用开始维护 AX 树）本来就是可读性所需。
    @discardableResult
    private static func enableAccessibilityIfNeeded(_ app: AXUIElement) -> Bool {
        var enabled = false
        for attribute in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            let error = AXUIElementSetAttributeValue(app, attribute as CFString, kCFBooleanTrue)
            if error == .success {
                Log.selection.debug("已请求目标应用开启辅助功能：\(attribute)")
                enabled = true
            } else {
                Log.selection.debug("请求 \(attribute) 失败：err=\(error.rawValue)")
            }
        }
        return enabled
    }

    /// 文本标记范围兜底：WebKit（Safari）与 Blink（Chrome）的网页文本区常只暴露
    /// `AXSelectedTextMarkerRange`，需分别经 `AXStringForTextMarkerRange` 与
    /// `AXBoundsForTextMarkerRange` 才能拿到纯文本与选区矩形
    private static func markerSelection(
        of element: AXUIElement, primaryHeight: CGFloat
    ) -> (text: String, rect: NSRect?)? {
        var markerRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXSelectedTextMarkerRangeAttribute as CFString, &markerRef
        ) == .success, let marker = markerRef else { return nil }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForTextMarkerRangeParameterizedAttribute as CFString, marker, &textRef
        ) == .success,
              let text = textRef as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (text, markerRect(of: element, marker: marker, primaryHeight: primaryHeight))
    }

    /// 文本标记范围的屏幕矩形：从元素自身取 AXSelectedTextMarkerRange 再换算（矩形兜底入口）
    private static func markerRect(of element: AXUIElement, primaryHeight: CGFloat) -> NSRect? {
        var markerRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element, kAXSelectedTextMarkerRangeAttribute as CFString, &markerRef
        ) == .success, let marker = markerRef else { return nil }
        return markerRect(of: element, marker: marker, primaryHeight: primaryHeight)
    }

    /// 文本标记范围的屏幕矩形：AX 左上原点 → AppKit 左下原点（与按字符区间的换算同口径）
    private static func markerRect(
        of element: AXUIElement, marker: CFTypeRef, primaryHeight: CGFloat
    ) -> NSRect? {
        var rectRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForTextMarkerRangeParameterizedAttribute as CFString, marker, &rectRef
        ) == .success, let rectRef else { return nil }
        // AX 约定：bounds 属性必为 AXValue(CGRect)
        var axRect = CGRect.zero
        guard AXValueGetValue(rectRef as! AXValue, .cgRect, &axRect), !axRect.isEmpty else { return nil }
        return NSRect(
            x: axRect.minX, y: primaryHeight - axRect.maxY, width: axRect.width, height: axRect.height
        )
    }

    /// 祖先链搜索的最大层级：聚焦元素自身 + 至多 5 级父节点。
    /// 网页文本区通常只比聚焦元素高 1–3 级；层级再深收益递减，而每一级都是一次 IPC。
    private static let ancestorSearchDepth = 6

    /// 由近及远的元素链：自身 → 逐级 parent（数量有界，AX 树上不做无界遍历）
    private static func elementChain(from element: AXUIElement, limit: Int) -> [AXUIElement] {
        var chain = [element]
        var current = element
        while chain.count < limit {
            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parentRef else { break }
            // AX 约定：parent 属性必为 AXUIElement
            let parent = parentRef as! AXUIElement
            chain.append(parent)
            current = parent
        }
        return chain
    }

    /// 读某一层级元素的选中文本；空/缺失都返回 nil，让调用方继续往上层找。
    /// 日志只记层级、role 与错误码，**不记选中文本**（沿用全仓脱敏口径）。
    private static func selectedText(of element: AXUIElement, depth: Int) -> String? {
        var textRef: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &textRef)
        guard error == .success else {
            Log.selection.debug("AX 选中文本读取失败（层级 \(depth)，role=\(role(of: element))）：err=\(error.rawValue)")
            return nil
        }
        guard let text = textRef as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// 元素 role（仅用于诊断日志，不含任何用户内容）
    private static func role(of element: AXUIElement) -> String {
        var roleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
              let role = roleRef as? String else { return "unknown" }
        return role
    }

    /// 选区的字符区间（AXValue CFRange）
    private static func selectedRange(of element: AXUIElement) -> CFRange? {
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeValue = rangeRef else { return nil }
        // AX 约定：该属性必为 AXValue(CFRange)，强转是标准用法
        var range = CFRange()
        guard AXValueGetValue(rangeValue as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    /// 选区屏幕矩形：AX 返回左上原点坐标，换算成 AppKit 的左下原点（以主屏高度翻转）
    private static func selectionRect(of element: AXUIElement, range: CFRange, primaryHeight: CGFloat) -> NSRect? {
        var range = range
        guard let rangeValue = AXValueCreate(.cfRange, &range) else { return nil }
        var rectRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXBoundsForRangeParameterizedAttribute as CFString, rangeValue, &rectRef
        ) == .success, let rectValue = rectRef else { return nil }

        // AX 约定：bounds 属性必为 AXValue(CGRect)，强转是标准用法
        var axRect = CGRect.zero
        guard AXValueGetValue(rectValue as! AXValue, .cgRect, &axRect), !axRect.isEmpty else { return nil }

        return NSRect(
            x: axRect.minX,
            y: primaryHeight - axRect.maxY,
            width: axRect.width,
            height: axRect.height
        )
    }

    /// 选区前后各取 `limit` 个字符作为上下文；`limit <= 0` 视为不取。
    /// 元素不支持按区间取文本时直接返回 nil（不退回全文截断，避免把整篇文档发出去）。
    private static func surroundingContext(
        of element: AXUIElement, range: CFRange, selectedText: String, limit: Int
    ) -> String? {
        guard limit > 0 else { return nil }
        var countRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
              let total = countRef as? Int, total > range.length else { return nil }

        let lower = max(0, range.location - limit)
        let upper = min(total, range.location + range.length + limit)
        guard upper > lower else { return nil }

        var window = CFRange(location: lower, length: upper - lower)
        guard let windowValue = AXValueCreate(.cfRange, &window) else { return nil }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, windowValue, &textRef
        ) == .success, let text = textRef as? String, !text.isEmpty else { return nil }

        // 防御：个别实现返回的区间文本不含选中词（富文本偏移），此时上下文反而误导 LLM
        return text.contains(selectedText.trimmingCharacters(in: .whitespacesAndNewlines)) ? text : nil
    }
}

/// 保证 continuation 只被 resume 一次（工作线程与超时定时器竞争时的收尾闸门）
private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<AXSelectionReader.Result?, Never>, with value: AXSelectionReader.Result?) {
        lock.lock()
        if resumed {
            lock.unlock()
            return
        }
        resumed = true
        lock.unlock()
        continuation.resume(returning: value)
    }
}

/// AX 直读抽象：单测注入假实现，避免依赖真实辅助功能授权与前台应用
@MainActor
protocol SelectionReading {
    func read() async -> AXSelectionReader.Result?
}

/// 生产实现：读前台应用选区（⌥⌘K 触发时本应用未激活，frontmost 即是取词目标）
struct AXSelectionReaderAdapter: SelectionReading {
    func read() async -> AXSelectionReader.Result? {
        let config = AppConfig.shared
        return await AXSelectionReader.readFrontmost(
            includeContext: !config.localDictionaryOnly && config.sendsQueryContext,
            contextLimit: config.contextCharacterLimit
        )
    }
}

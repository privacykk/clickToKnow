import AppKit
import ApplicationServices

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBarController: StatusBarController?
    private var selectionMonitor: SelectionMonitor?
    private var popover: ResultPopover?
    /// 对选中内容提问的伴随面板（释义弹窗「提问」按钮打开；懒创建复用）
    private var followUpPanel: FollowUpPanel?
    /// 划词触发的鼠标监听引擎（开关打开时装、关闭即拆；暂停时忽略事件）
    private var selectionPopupMonitor: SelectionPopupMonitor?
    /// 划词操作条：只放动作按钮的轻量面板，不展示结果、不感知查询
    private var selectionPopupPanel: SelectionPopupPanel?
    /// 最近一次合格划词序列的素材：面板只回传「点了哪个动作」，
    /// 选中文本 / 选区矩形 / 上下文 / 定位锚必须在这里保管到动作被点击为止
    private var pendingSelectionPopup: (text: String, rect: NSRect?, context: String?, anchor: NSPoint)?
    /// 当前释义可供追问的素材：选中文本、上下文、查询时的配置快照，以及这条释义落历史后的记录 id。
    /// 只在本次查询真正走 LLM 时非 nil（系统词典回答不了问题）；释义弹窗关闭不清空——
    /// 追问面板是一场独立对话，素材保留到面板关闭或新查询 / 配置变更。
    /// threadID 让每轮追问都挂到同一个词条下，历史列表据此归组而不是散落成多条。
    private var pendingFollowUp: (text: String, context: String?, snapshot: QuerySnapshot, threadID: HistoryEntry.ID?)?
    /// 应用状态聚合模型（状态页数据源）
    private let statusModel = AppStatusModel()
    /// 快捷键绑定变更监听（AppConfig 广播后刷新状态页）
    private var hotKeyObserver: NSObjectProtocol?
    /// LLM 配置变更监听（清空查询缓存，防旧释义串味）
    private var configObserver: NSObjectProtocol?
    private var privacyObserver: NSObjectProtocol?
    /// 历史记录删除 / 清空 / 裁剪监听（淘汰对应内存缓存，关闭正在展示的历史复用结果）
    private var historyRemovalObserver: NSObjectProtocol?
    /// 程序坞图标显隐监听（切换激活策略，不碰查询会话与弹窗）
    private var dockIconObserver: NSObjectProtocol?
    /// 划词弹窗开关监听（开 = 装鼠标监听，关 = 拆监听并收起操作条）
    private var selectionPopupObserver: NSObjectProtocol?
    /// 本次运行是否已自动修复过失效的辅助功能授权：只做一次，后续交给状态页 / 菜单栏手动触发
    private var didAutoRepairAccessibility = false
    /// 当前弹窗内容来自哪条历史记录（该记录被删除时要立刻关闭，不能继续展示已删除的释义）。
    /// 写成 `private(set)` 是给单测留的最小读缝：缓存命中分支的回填是否真的发生，
    /// 只能靠观察这个状态来锁定（只测决策函数的返回值测不到「生产分支忘了回填」这类漏接）。
    private(set) var currentReuseSourceID: HistoryEntry.ID?

    /// 查询代际：新查询、关闭弹窗、暂停、展示失败提示都会让旧会话失效，
    /// 过期响应（增量/成功/失败）在落到 UI 前统一校验，不再只靠「成功才换代」。
    private let querySession = QuerySession()

    /// 当前在途的查询任务：发起新查询或关闭弹窗时取消，避免已无人看的请求继续烧 token
    private var currentRequest: Task<Void, Never>?

    /// 进程内查询缓存：同一词条重复查询直接命中，零延迟零费用
    private let cache = InterpretationCache()

    /// regular 策略下必须有主菜单，否则设置页输入框的 ⌘C/⌘V/⌘A 等标准编辑快捷键无处分发。
    /// 切到 .accessory（隐藏程序坞图标）后主菜单照样保留，不在此处区分策略。
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenuBuilder.make()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 整理旧配置和密钥归属。迁移密钥等到用户在设置页主动操作。
        AppConfig.shared.migrateLegacyConfigIfNeeded()
        // 启动即在后台打开历史库并完成旧 JSON 迁移：别等用户第一次打开历史窗口时才做
        _ = HistoryStore.shared
        statusBarController = StatusBarController(statusModel: statusModel)
        popover = ResultPopover()
        setupSelectionMonitor()
        // 划词入口（默认关闭）：装配动作条与触发器，只有开关打开时才真正安装鼠标监听
        setupSelectionPopup()
        statusModel.selectionMonitor = selectionMonitor
        statusModel.refresh()
        requestAccessibilityIfNeeded()
        observeHotKeyChanges()
        observeLLMConfigChanges()
        observeHistoryRemovals()
        observeDockIconChanges()
        observeSelectionPopupSettings()
        // 启动即展示主界面：用户打开应用立刻看到配置与状态，而不是只有一枚菜单栏图标
        statusBarController?.openSettings()
        Log.app.info("LLM 配置：\(AppConfig.shared.llmStatus == .ready ? "已就绪" : "未配置（回落到系统词典）")")
    }

    /// 退出前移除全部通知观察者，并把后台排队中的历史记录写完（写入是异步合并的，不 flush 会丢掉最后几条）
    func applicationWillTerminate(_ notification: Notification) {
        if let hotKeyObserver { NotificationCenter.default.removeObserver(hotKeyObserver) }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        if let privacyObserver { NotificationCenter.default.removeObserver(privacyObserver) }
        if let historyRemovalObserver { NotificationCenter.default.removeObserver(historyRemovalObserver) }
        if let dockIconObserver { NotificationCenter.default.removeObserver(dockIconObserver) }
        if let selectionPopupObserver { NotificationCenter.default.removeObserver(selectionPopupObserver) }
        // 退出时同步拆掉鼠标监听：进程结束时系统会回收，但显式拆更符合「开 = 装、关 = 拆」的闭环
        selectionPopupMonitor?.stop()
        HistoryStore.shared.flush()
    }

    /// 点击 Dock 图标 / Finder 重复启动时，若设置窗口不可见则重新打开。
    /// 不能只看 hasVisibleWindows：划词结果 NSPanel 也是窗口，展示期间会挡住 Dock 唤起。
    /// 隐藏程序坞图标（.accessory）后这条路径不再由 Dock 触发，菜单栏图标是入口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if statusBarController?.isSettingsWindowVisible != true {
            statusBarController?.openSettings()
        }
        return false
    }

    /// 主菜单「历史记录…」（⌘Y）入口：nil-target 动作沿响应链分发到这里，
    /// 再转发给菜单栏控制器（窗口懒创建复用的逻辑收在那一处）
    @objc func openHistory(_ sender: Any?) {
        statusBarController?.openHistory(sender)
    }

    /// 装配选词监听、弹窗关闭回调与菜单栏暂停开关
    private func setupSelectionMonitor() {
        selectionMonitor = SelectionMonitor(
            onSelected: { [weak self] text, location, context in
                self?.handleSelectedText(text, at: location, context: context)
            },
            onFailure: { [weak self] failure, location in
                self?.handleSelectionFailure(failure, at: location)
            }
        )
        selectionMonitor?.start()
        // 释义弹窗自行关闭（× / Esc / 超时）只让释义查询失效：追问面板是一段独立对话，
        // 不跟着一起关（素材由追问面板自己持有）；「常驻」时本来就两端都不关。
        popover?.onClose = { [weak self] in
            self?.invalidateDefinitionQuery()
        }
        // 「提问」：对当前释义的选中文本继续追问，打开伴随面板
        popover?.onAsk = { [weak self] in
            self?.presentFollowUp()
        }
        popover?.companionWindowNumbers = { [weak self] in
            guard let panel = self?.followUpPanel, panel.isVisible else { return [] }
            return [panel.windowNumber]
        }
        popover?.escapeHandledByCompanion = { [weak self] in
            self?.followUpPanel?.handlesEscape() == true
        }
        // 追问面板「常驻」：此时点外部既不关追问面板，也不关释义弹窗
        popover?.companionHoldsOpen = { [weak self] in
            AppConfig.shared.pinsFollowUpPanel && self?.followUpPanel?.isVisible == true
        }
        // 菜单栏「暂停取词」开关：暂停期间不应再有在途查询落到 UI
        statusBarController?.onTogglePause = { [weak self] paused in
            self?.invalidateCurrentQuery()
            if paused { self?.popover?.close() }
            self?.selectionMonitor?.setPaused(paused)
            // 划词入口与快捷键共用「暂停」口径：暂停时同时收起操作条并作废在途触发（R1.7 / R6.2）
            self?.selectionPopupMonitor?.setPaused(paused)
            self?.selectionPopupPanel?.close()
            self?.statusModel.refresh()
        }
    }

    /// 装配划词入口：触发器（鼠标序列 → AX 取词）+ 操作条（翻译 / 释义）。
    ///
    /// 两者的分工保持不变——触发器不感知 UI、弹窗不感知查询，查询一律回到 `handleSelectedText`
    /// 单一入口，因此缓存、历史、追问、失败提示语义与快捷键路径完全一致（R5.1 / R6.1）。
    private func setupSelectionPopup() {
        let panel = SelectionPopupPanel()
        selectionPopupPanel = panel

        let monitor = SelectionPopupMonitor()
        selectionPopupMonitor = monitor
        monitor.onTrigger = { [weak self] text, rect, context, anchor in
            guard let self, let panel = self.selectionPopupPanel else { return }
            self.pendingSelectionPopup = (text, rect, context, anchor)
            panel.show(
                actions: self.selectionPopupActions(),
                selectionRect: rect,
                fallbackAnchor: anchor
            )
        }

        panel.onAction = { [weak self] action in
            self?.performSelectionPopupAction(action)
        }
        // 面板自行关闭（点外部 / 按键 / 超时 / 切应用）时素材即失效：留着只会让下一次点击
        // 误用到上一次的选中内容
        panel.onClose = { [weak self] in
            self?.pendingSelectionPopup = nil
        }

        // 默认关闭：升级用户不注册任何鼠标监听，行为与升级前完全一致（R1.2）
        if AppConfig.shared.selectionPopupEnabled {
            monitor.start()
        }
    }

    /// 操作条的按钮集合：释义模板已是「翻译」时两个动作结果相同，只留一个避免歧义（R3.3）。
    /// 顺序固定「翻译」在前；未来追加动作只改这里，面板按数组渲染。
    private func selectionPopupActions() -> [SelectionPopupAction] {
        AppConfig.shared.explanationStyle == .translation ? [.translate] : [.translate, .explain]
    }

    /// 点击「翻译 / 释义」：回到唯一查询入口，只覆写本次快照的模板维度（R4.1 / R6.4）。
    /// 面板在回调之后自己还会幂等 close 一次；`handleSelectedText` 入口也关一次，语义一致、不叠加。
    private func performSelectionPopupAction(_ action: SelectionPopupAction) {
        guard let pending = pendingSelectionPopup else { return }
        pendingSelectionPopup = nil
        // 结果弹窗锚定到选区（与快捷键路径同一口径：选区左上角），拿不到选区时退回鼠标抬起点
        let location = pending.rect.map { NSPoint(x: $0.minX, y: $0.maxY) } ?? pending.anchor
        let styleOverride: ExplanationStyle?
        switch action {
        case .translate:
            styleOverride = .translation
        case .explain:
            // 释义 = 完全沿用用户当前生效的释义模板，不做任何覆写
            styleOverride = nil
        }
        handleSelectedText(
            pending.text, at: location, context: pending.context, styleOverride: styleOverride
        )
    }

    /// 让当前查询会话失效并断连：此后任何增量、成功、失败结果都不会落到 UI 或写历史。
    /// 关闭弹窗、暂停取词、新查询、展示取词失败提示都应走这里。
    /// 追问面板建立在同一份选中素材上，也必须一起关闭（新查询 / 暂停 / 配置变更）。
    private func invalidateCurrentQuery() {
        invalidateDefinitionQuery()
        followUpPanel?.close()
        pendingFollowUp = nil
    }

    /// 只让「释义查询」失效：释义弹窗自行关闭时用。
    /// 追问面板是多轮对话，已持有自己的 Input（选中文本 / 上下文 / Provider），
    /// 释义关掉后仍可继续问；pendingFollowUp 也保留到追问面板关闭或新查询为止。
    private func invalidateDefinitionQuery() {
        currentRequest?.cancel()
        currentRequest = nil
        currentReuseSourceID = nil
        querySession.invalidate()
    }

    /// LLM 配置变更（增删配置 / 切换生效项 / 改端点模型 / 写清密钥）后清空查询缓存。
    /// 缓存键虽含配置指纹，但「同一配置缺密钥走词典 → 补上密钥走 LLM」这类来源切换
    /// 必须在配置一变就让旧条目失效，不能等指纹自然变化。
    private func observeLLMConfigChanges() {
        configObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.llmConfigChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.invalidateCurrentQuery()
                self?.popover?.close()
                // 划词操作条描述的是「当前配置下的动作」：配置一变即失效，与结果弹窗同口径（R6.3）
                self?.selectionPopupPanel?.close()
                self?.cache.removeAll()
            }
        }
        privacyObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.privacyChangedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.invalidateCurrentQuery()
                self?.popover?.close()
                self?.selectionPopupPanel?.close()
                self?.cache.removeAll()
                self?.statusModel.refresh()
            }
        }
    }

    /// 划词弹窗开关（AppConfig 专用广播）：开 = 装鼠标监听，关 = 拆监听并收起已展示的操作条。
    /// 刻意不发 llmConfigChanged 那条链路——开关只是新增触发入口，不改变释义内容，
    /// 不该清查询缓存、也不该关掉正在展示的结果弹窗。
    private func observeSelectionPopupSettings() {
        selectionPopupObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.selectionPopupSettingsChangedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let enabled = AppConfig.shared.selectionPopupEnabled
                if enabled {
                    self.selectionPopupMonitor?.start()
                } else {
                    self.selectionPopupMonitor?.stop()
                    self.selectionPopupPanel?.close()
                    self.pendingSelectionPopup = nil
                }
                // 状态总览有「划词弹窗：已开启 / 已关闭」一行，与配置同一口径刷新
                self.statusModel.refresh()
                Log.app.info("划词弹窗：\(enabled ? "已开启" : "已关闭")")
            }
        }
    }

    /// 程序坞图标显隐（AppConfig 专用广播）：只切换激活策略。
    /// .regular 显示图标并支持点击唤起；.accessory 只留菜单栏图标，程序坞与 ⌘Tab 都不再有本应用。
    /// 刻意不联动查询会话与缓存：它不改变任何释义内容，切策略不该打断正在展示的弹窗。
    private func observeDockIconChanges() {
        dockIconObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.dockIconVisibilityChangedNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyDockIconVisibility()
            }
        }
    }

    /// 按当前配置应用激活策略（启动时已在入口按同一配置设好，这里只负责运行期切换）
    private func applyDockIconVisibility() {
        let shows = AppConfig.shared.showsDockIcon
        NSApp.setActivationPolicy(shows ? .regular : .accessory)
        Log.app.info("程序坞图标：\(shows ? "显示" : "隐藏（仅菜单栏图标）")")
    }

    /// 历史记录被删除 / 清空 / 自动裁剪：淘汰对应内存缓存；若弹窗正展示那条历史，立即关闭。
    /// 不做这一步，用户删掉记录后仍能命中旧结果，看起来像删除没生效。
    private func observeHistoryRemovals() {
        historyRemovalObserver = NotificationCenter.default.addObserver(
            forName: HistoryStore.didRemoveHistoryNotification, object: nil, queue: .main
        ) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self else { return }
                let fingerprints = Set(notification.userInfo?["fingerprints"] as? [String] ?? [])
                self.cache.removeEntries(matchingFingerprints: fingerprints)
                let ids = Set(notification.userInfo?["ids"] as? [HistoryEntry.ID] ?? [])
                if let source = self.currentReuseSourceID, ids.contains(source) {
                    self.invalidateCurrentQuery()
                    self.popover?.close()
                }
            }
        }
    }

    /// 抓取失败的可见反馈：文案由 SelectionFailure 自带，这里只负责失效旧会话、刷新状态与展示
    private func handleSelectionFailure(_ failure: SelectionFailure, at location: NSPoint) {
        // 新一次取词已失败：让上一次查询失效，否则旧响应返回后会把这条提示覆盖成释义
        invalidateCurrentQuery()
        // 取词失败提示与操作条不该同时存在：任一「查询 / 失败提示」都收起划词弹窗（R3.4）
        selectionPopupPanel?.close()
        popover?.resetPlacement() // 提示贴新选区，不继承上一次拖动后的位置
        var message = failure.localizedMessage
        if case .noAccessibilityPermission = failure {
            // 覆盖安装换掉二进制后，系统设置里旧条目还在但已失效：先刷新三态再决定用哪版提示
            statusModel.refresh()
            if statusModel.accessibilityState == .invalidated {
                message = SelectionFailure.accessibilityInvalidatedMessage
            }
        }
        popover?.show(MarkdownRenderer.render(message), at: location, autoCloseAfter: 8)
    }

    /// 绑定持久化后同步状态并记日志（热重注册本身已由设置页「试注册先行」流程完成）
    private func observeHotKeyChanges() {
        hotKeyObserver = NotificationCenter.default.addObserver(
            forName: AppConfig.hotKeyBindingChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.statusModel.refresh()
                Log.app.info("快捷键绑定已更新：\(self.statusModel.hotKeyBinding.displayString)")
            }
        }
    }

    /// 选词完成的核心流程：缓存查询 → loading 反馈 → 流式/非流式释义 → 落历史。
    /// 流式增量与最终结果都校验会话代际，过期响应一律丢弃。
    ///
    /// - Parameter styleOverride: 本次查询覆写的释义模板（划词弹窗「翻译」传 `.translation`；nil = 用配置值）。
    ///   只覆写快照的模板维度，绝不改用户持久化的设置，也不影响缓存键的其它维度。
    private func handleSelectedText(
        _ text: String, at location: NSPoint, context: String?, bypassCache: Bool = false,
        styleOverride: ExplanationStyle? = nil
    ) {
        invalidateCurrentQuery() // 新查询取代旧查询：旧请求立即断连而非仅丢弃结果
        // 任一查询开始即收起划词操作条（含本次动作自己发起的那次，面板随后还会幂等 close 一次）
        selectionPopupPanel?.close()
        // 新查询重新贴回选区：同一次查询后续的流式收尾/失败提示走 show 时会保留用户拖动的位置
        popover?.resetPlacement()
        let requestID = querySession.begin()

        // 查询开始时冻结配置：缓存键、Provider、历史归属都取自这一份快照，
        // 中途改配置/切模型不会让「按旧端点请求的结果写进新配置的缓存键」。
        // 模板在快照里一次定好：模板为「翻译」且开启了独立翻译模型时，端点/模型也一并取翻译配置
        // （否则先按释义配置建快照再覆写模板，翻译请求会发错模型）
        let snapshot = ProviderFactory.snapshot(for: styleOverride)
        let requestContext = snapshot.contextForRequest(context)
        // 翻译长文本对照：本次确实是 LLM 翻译、开关打开、原文够长时才在译文上方补原文。
        // 原文块只排一次；流式增量只重排译文，长文章不会每个增量都复制一大段属性字符串。
        let showsOriginal = TranslationPresentation.showsOriginal(
            enabled: AppConfig.shared.showsTranslationOriginal,
            style: snapshot.explanationStyle,
            usesLLM: snapshot.usesLLM,
            original: text
        )
        let originalBlock = showsOriginal ? TranslationPresentation.originalBlock(text) : nil
        // 译文正文统一走这里：有原文块就上下对照，没有就保持原样
        let displayTranslation: (String) -> NSAttributedString = { body in
            let translation = MarkdownRenderer.render(body)
            guard let originalBlock else { return translation }
            return TranslationPresentation.compose(originalBlock: originalBlock, translation: translation)
        }
        let retry: () -> Void = { [weak self] in
            // 「重新查询」绕过两层缓存：内存缓存与本地历史都不看一眼，直接请求；
            // 模板覆写必须一并带上，否则重查翻译会退回用户配置的释义模板
            self?.handleSelectedText(
                text, at: location, context: requestContext, bypassCache: true,
                styleOverride: styleOverride
            )
        }
        // 翻译守门：系统词典的结果不是翻译，冒充翻译是错误结果 —— 不回落词典，
        // 也不写缓存 / 历史（那会把「未配置」的错误提示固化成一条可复用的历史），
        // 只给引导 + 「重新查询」（R4.3）
        if styleOverride == .translation, !snapshot.usesLLM {
            showFailure(Self.translationRequiresLLMHint, for: text, at: location, retry: retry)
            return
        }
        // 只有真正走 LLM 的释义才支持追问（系统词典回答不了问题）；上下文沿用隐私开关裁剪后的结果。
        // threadID 先留空，释义落历史拿到记录 id 后再回填
        pendingFollowUp = snapshot.usesLLM ? (text, requestContext, snapshot, nil) : nil

        // 缓存键含来源、上下文与配置指纹：换供应商/模型、同词不同上下文、词典与 LLM 之间都不串
        let cacheKey = InterpretationCache.key(
            term: text,
            context: requestContext,
            source: snapshot.source,
            baseURL: snapshot.baseURL,
            model: snapshot.model,
            apiProtocol: snapshot.apiProtocol,
            profileID: snapshot.profileID,
            explanationStyle: snapshot.explanationStyle,
            outputLanguage: snapshot.outputLanguage,
            customPrompt: snapshot.customPrompt
        )
        let fingerprint = QueryFingerprint.make(from: cacheKey)
        currentReuseSourceID = nil
        if !bypassCache, let cached = cache.get(cacheKey) {
            guard querySession.isCurrent(requestID) else { return }
            // 内存缓存命中：历史归属（复用已有记录 / 写新记录 / 关掉保存历史时早退）收敛在
            // `resolveCacheHitHistory` 一处，单测用临时目录 store + 显式开关即可直接驱动生产逻辑
            let hit = resolveCacheHitHistory(
                cached, snapshot: snapshot, fingerprint: fingerprint,
                recordsQueryHistory: AppConfig.shared.recordsQueryHistory, store: .shared
            )
            show(cached, display: displayTranslation(cached.content),
                 at: location, historyID: hit.historyID, isFavorite: hit.isFavorite, retry: retry)
            return
        }
        // 内存缓存未命中：看本地历史里是否有条件完全一致的释义（关闭保存历史时一并停用）
        if !bypassCache,
           AppConfig.shared.recordsQueryHistory,
           AppConfig.shared.reusesQueryHistory,
           let entry = HistoryStore.shared.reusableEntry(fingerprint: fingerprint),
           let source = Interpretation.Source(rawValue: entry.source) {
            guard querySession.isCurrent(requestID) else { return }
            currentReuseSourceID = entry.id
            showReused(entry, interpretation: Interpretation(term: entry.term, content: entry.content, source: source),
                       originalBlock: originalBlock, at: location, retry: retry)
            return
        }

        // 立即反馈：否则非流式路径要数秒，期间界面像卡死。
        // 加载态不排自动关闭：流式增量不会刷新倒计时，而网络超时是 45s（单请求 20s），
        // 25s 的兜底会在慢请求上把弹窗关掉，连带取消在途查询。
        // 查询期间的时间上限交给网络层；结果落地后由 show 重新开始阅读倒计时。
        popover?.showLoading(at: location)

        let provider = ProviderFactory.make(snapshot)
        currentRequest = Task { [weak self] in
            do {
                let result: Interpretation
                if snapshot.streamsResults, let streaming = provider as? StreamingInterpretationProvider {
                    // 流式：增量按帧合并后再渲染（每个 delta 都全量解析 Markdown + 测高 + 定位
                    // 在长内容下都是主线程开销）；合并后只更新内容，不重装监视器、不重排倒计时，
                    // 否则悬停暂停每分钟都会被覆盖
                    let coalescer = StreamingCoalescer { [weak self] partial in
                        guard let self, self.querySession.isCurrent(requestID) else { return }
                        self.popover?.updateContent(displayTranslation(partial))
                    }
                    result = try await streaming.interpretStreaming(text, context: requestContext) { partial in
                        guard let self, self.querySession.isCurrent(requestID) else { return }
                        coalescer.push(partial)
                    }
                    coalescer.flush()
                } else {
                    result = try await provider.interpret(text, context: requestContext)
                }
                guard let self, self.querySession.isCurrent(requestID) else { return } // 已被新查询/关闭取代
                self.cache.put(cacheKey, result)
                let historyID = self.recordHistory(result, snapshot: snapshot, fingerprint: fingerprint)
                // 截断标志只在这一刻读一次并只喂给展示层：缓存与历史存的是不带提示的 result，
                // 复用旧结果时也就不会带着一句过期的「已达长度上限」。
                // 流式增量期间刻意不加：finish_reason 往往在最后一帧才到，中途加会让提示闪一下又消失。
                let reachedLengthLimit = (provider as? any OutputTruncationReporting)?.reachedOutputLengthLimit ?? false
                // 新写入的记录必然未收藏；复用历史时才会带出已有的收藏态（见缓存命中 / 历史复用两条路径）
                self.show(
                    result,
                    display: displayTranslation(Self.displayBody(result.content, reachedLengthLimit: reachedLengthLimit)),
                    at: location, historyID: historyID, isFavorite: false, retry: retry
                )
            } catch is CancellationError {
                // 弹窗已关闭或已被新查询取代：静默丢弃，不展示错误
            } catch {
                guard let self, self.querySession.isCurrent(requestID) else { return }
                let message = (error as? InterpretationError)?.userMessage
                    ?? "查询失败：\(error.localizedDescription)"
                // 日志只记类别与状态码：服务端正文可能回显密钥或选中文本，不写入日志系统
                if let interpretationError = error as? InterpretationError {
                    Log.llm.error("释义失败：\(interpretationError.logCategory)")
                } else {
                    Log.llm.error("释义失败：\(type(of: error))")
                }
                self.showFailure(message, for: text, at: location, retry: retry)
            }
        }
    }

    /// 内存缓存命中时的历史归属结果：弹窗收藏按钮的定位 id 与初始态必须同源。
    struct CacheHitHistory: Equatable {
        /// 收藏按钮定位用的记录 id（关掉「保存查询历史」时为 nil，按钮不出现）
        let historyID: HistoryEntry.ID?
        /// 按钮初始态：复用已有记录时必须如实反映那条记录的收藏状态
        let isFavorite: Bool
        /// 本次是否复用了已有记录（true = 没有写新行）
        let reusesExistingRecord: Bool
    }

    /// 内存缓存命中分支的历史归属：同一指纹已有记录就复用它的 id（不再追加一行），
    /// 未命中才写新记录；关掉「保存查询历史」时不查也不写，保持原有早退行为。
    /// 复用已有记录时**不更新** `queriedAt`（不调 `add`），与历史复用路径同一口径，
    /// 否则会打乱「最近查询」排序。
    ///
    /// 依赖显式入参而不是 `AppConfig.shared` / `HistoryStore.shared`：单测据此用临时目录 store
    /// 与显式开关直接驱动这段生产逻辑，不必复写一份同源判定。
    @discardableResult
    func resolveCacheHitHistory(
        _ cached: Interpretation, snapshot: QuerySnapshot, fingerprint: String,
        recordsQueryHistory: Bool, store: HistoryStore
    ) -> CacheHitHistory {
        // 「弹窗此刻展示的是哪条历史记录」由本方法独占：先清空，只有真的复用了已有记录才回填，
        // 避免上一轮查询的来源 id 残留
        currentReuseSourceID = nil
        guard recordsQueryHistory else {
            return CacheHitHistory(historyID: nil, isFavorite: false, reusesExistingRecord: false)
        }
        if let reused = store.reusableEntry(fingerprint: fingerprint) {
            attachThreadID(to: reused.id)
            // 复用来源 id 必须回填：`observeHistoryRemovals` 靠它判断「正在展示的这条被删了」。
            // 漏设的后果是用户在历史窗口删掉该记录后弹窗仍展示已删除的释义、收藏按钮点击后静默消失，
            // 追问挂靠的 threadID 也会指向已删记录而变成孤儿追问。
            currentReuseSourceID = reused.id
            return CacheHitHistory(
                historyID: reused.id, isFavorite: reused.isFavorite, reusesExistingRecord: true
            )
        }
        let id = writeHistory(cached, snapshot: snapshot, fingerprint: fingerprint, store: store)
        return CacheHitHistory(historyID: id, isFavorite: false, reusesExistingRecord: false)
    }

    /// 把成功释义落历史（关闭保存历史时跳过），返回记录 id 供弹窗收藏按钮定位。
    /// 同时把它记作追问的挂靠词条：之后对这条释义的每轮追问都归到同一个词条下
    private func recordHistory(
        _ result: Interpretation, snapshot: QuerySnapshot, fingerprint: String
    ) -> HistoryEntry.ID? {
        guard AppConfig.shared.recordsQueryHistory else { return nil }
        return writeHistory(result, snapshot: snapshot, fingerprint: fingerprint, store: .shared)
    }

    /// 真正写一条释义记录并回填追问挂靠词条（新查询与缓存命中两条写入路径共用，
    /// 漏回填任何一条都会让后续追问变成找不到词条的孤儿记录）
    private func writeHistory(
        _ result: Interpretation, snapshot: QuerySnapshot, fingerprint: String, store: HistoryStore
    ) -> HistoryEntry.ID {
        let id = store.add(result, model: snapshot.historyModel, fingerprint: fingerprint)
        attachThreadID(to: id)
        return id
    }

    /// 把当前释义对应的历史记录 id 记作追问的挂靠词条（多轮追问归到同一条记录下）。
    /// 三条展示路径都走这里：新查询写历史、内存缓存命中复用已有记录、历史复用；
    /// 漏掉任何一条都会让后续追问变成找不到词条的孤儿记录。
    private func attachThreadID(to id: HistoryEntry.ID) {
        pendingFollowUp?.threadID = id
    }

    /// 展示来自本地历史的释义：标注来源与时间，不再追加重复记录。
    /// 「重新查询」按钮走 bypassCache，会真正重新查询。
    private func showReused(
        _ entry: HistoryEntry, interpretation: Interpretation, originalBlock: NSAttributedString?,
        at location: NSPoint, retry: @escaping () -> Void
    ) {
        // 复用的历史条目就是这次追问的挂靠词条：追问继续归到同一条记录下
        attachThreadID(to: entry.id)
        let stamp = entry.date.formatted(date: .abbreviated, time: .shortened)
        let note = "_来自本地历史（\(stamp)）_"
        // 历史里只存译文：开了原文对照时用当前选区补回原文，来源提示仍置顶
        let display: NSAttributedString
        if let originalBlock {
            display = TranslationPresentation.compose(
                originalBlock: originalBlock,
                translation: MarkdownRenderer.render(interpretation.content),
                prefix: MarkdownRenderer.render(note)
            )
        } else {
            display = MarkdownRenderer.render(note + "\n\n" + interpretation.content)
        }
        popover?.show(
            display, at: location, result: interpretation, retry: retry,
            toggleFavorite: { HistoryStore.shared.toggleFavorite(id: entry.id) },
            isFavorite: entry.isFavorite,
            askEnabled: followUpAvailable
        )
    }

    /// 展示结果：`display` 已按「原文 / 译文对照」规则排好；
    /// 复制与朗读仍读 `result`（只含译文内容），历史也只在 `recordHistory` 里存译文。
    /// `isFavorite` 必须与 `historyID` 取自同一条记录：按钮初始态要如实反映那条记录的收藏状态。
    private func show(
        _ result: Interpretation, display: NSAttributedString, at location: NSPoint,
        historyID: HistoryEntry.ID?, isFavorite: Bool, retry: @escaping () -> Void
    ) {
        popover?.show(display, at: location, result: result, retry: retry,
                      toggleFavorite: historyID.map { id in { HistoryStore.shared.toggleFavorite(id: id) } },
                      isFavorite: isFavorite,
                      askEnabled: followUpAvailable)
    }

    /// 展示层截断提示：译文被模型的输出长度上限截断时追加在译文末尾。
    /// 刻意做成只进 `display` 的文案：缓存键 / 指纹 / 历史内容都不含它，
    /// 否则一次截断会被固化成「这条释义永远不完整」，下次复用旧结果时仍在误导用户。
    static let outputLengthLimitHint = "（已达长度上限，译文可能不完整）"

    /// 展示正文：命中长度上限时在译文末尾追加提示。
    /// 纯函数（不读 Provider、不碰缓存与历史），便于单测锁定「提示只在展示层」这条硬边界。
    static func displayBody(_ content: String, reachedLengthLimit: Bool) -> String {
        guard reachedLengthLimit else { return content }
        return content + "\n\n" + outputLengthLimitHint
    }

    /// 「提问」入口是否展示：设置开关打开、本次释义有可追问的素材，且所用协议真的能追问。
    /// 翻译专用协议（B 站翻译）不实现 `FollowUpAsking`，此时入口必须藏起来——
    /// 只按 `usesLLM` 判断会露出一个点了没反应的按钮。
    /// 改读 `ProviderFactory` 的协议能力表做静态判定：只为判断一个按钮的显隐就装配
    /// Provider + URLSession 太浪费，流式长文本的每个增量都会重算一次。
    private var followUpAvailable: Bool {
        guard AppConfig.shared.showsFollowUpPrompt, let pending = pendingFollowUp else { return false }
        return ProviderFactory.supportsFollowUp(pending.snapshot)
    }

    // MARK: - 对选中内容提问

    /// 释义弹窗「提问」：按查询时的快照装配追问输入，面板贴在释义旁，释义暂停自动关闭
    private func presentFollowUp() {
        guard let pending = pendingFollowUp,
              let asker = ProviderFactory.makeFollowUpAsker(pending.snapshot),
              let anchor = popover?.frame, popover?.isVisible == true else { return }
        let panel = followUpPanel ?? FollowUpPanel()
        followUpPanel = panel
        panel.companionWindowNumbers = { [weak self] in
            guard let popover = self?.popover, popover.isVisible else { return [] }
            return [popover.windowNumber]
        }
        panel.onClose = { [weak self] in
            guard let self else { return }
            self.popover?.holdOpen(false)
            // 释义弹窗已关闭、追问对话也结束：这份素材不再有任何入口，清掉避免残留
            if self.popover?.isVisible != true {
                self.pendingFollowUp = nil
            }
        }
        panel.onAnswered = { [weak self] question, result in
            self?.recordFollowUp(question, result)
        }
        // 常驻开关实时读取：设置页切换后无需重开面板
        panel.pinsOnOutsideClick = { AppConfig.shared.pinsFollowUpPanel }
        popover?.holdOpen(true)
        panel.show(
            FollowUpPanel.Input(
                selectedText: pending.text, context: pending.context, modelName: pending.snapshot.model,
                shortcuts: AppConfig.shared.followUpShortcuts,
                streams: pending.snapshot.streamsResults, asker: asker
            ),
            beside: anchor
        )
    }

    /// 追问落历史：词条 = 问题，正文前置选中文本摘要并挂到当前释义的词条下（多轮归组）。
    /// 指纹留空只供浏览、不参与自动复用——现有指纹维度没有「问题」这一维，
    /// 硬塞进去要升版本让全部旧历史失效，不值得
    private func recordFollowUp(_ question: String, _ result: Interpretation) {
        guard AppConfig.shared.recordsQueryHistory, let pending = pendingFollowUp else { return }
        let entry = Interpretation(
            term: question,
            content: FollowUpPrompt.historyContent(answer: result.content, about: pending.text),
            source: .llm
        )
        HistoryStore.shared.add(
            entry, model: pending.snapshot.historyModel, fingerprint: nil, threadID: pending.threadID
        )
    }

    /// 「翻译」动作在 LLM 未就绪时的引导文案：明确说明「为什么没有结果」与「去哪里解决」，
    /// 而不是回落成一份看起来像翻译、实际是词典释义的内容。
    /// 文案同时覆盖「翻译使用独立模型」的情况——失败时快照已冻结，不再回读配置判断是谁不可用，
    /// 一句提示两种场景都适用，不会误导。
    private static let translationRequiresLLMHint = """
    翻译需要可用的大模型（当前未配置、缺少密钥，或已开启「仅本地词典」）。系统词典只能给出释义，不能代替翻译。

    请到菜单栏「设置… → 大模型」完成配置；若已开启「翻译使用独立模型」，请检查所选翻译模型是否可用。修正后点「重新查询」。
    """

    /// 失败提示里回显原文的字符上限：选区可能是整段长文，全量回显会把弹窗撑成好几屏。
    private static let failureOriginalLimit = 80

    /// 失败提示里回显的原文：压掉换行与多余空白后限长，超出部分截断加省略号，最后做行内转义。
    /// 换行必须压掉——原文里的换行会把它拆成好几段 Markdown，提示的段落结构就乱了；
    /// 行内元字符必须转义——选区里的 `**x**`、`` `x` ``、`[x](y)` 否则会被解析成强调 / 代码 / 链接，
    /// 原文反而读不出来。限长按**转义前**的字符数算，转义只多出不可见的反斜杠。
    /// 提升为 internal static 只为让单测能直接锁定「渲染后不产生强调 / 链接」。
    static func failureOriginal(_ text: String) -> String {
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let limited = collapsed.count > failureOriginalLimit
            ? String(collapsed.prefix(failureOriginalLimit)) + "…"
            : collapsed
        return MarkdownRenderer.escapingInline(limited)
    }

    /// 展示失败提示：标题只留通用文案，原文另起普通字重段落并限长，附设置入口指引便于自查配置。
    /// 原文不再进加粗标题：长选区会把加粗标题撑成一大块，真正该看的失败原因反而被挤到弹窗外。
    private func showFailure(_ message: String, for text: String, at location: NSPoint, retry: @escaping () -> Void) {
        let hint = """
        **未能查询**

        原文：\(Self.failureOriginal(text))

        \(message)

        - 可在菜单栏「设置…」检查 Base URL / Model / 密钥；修正后点「重新查询」再试。
        """
        popover?.show(MarkdownRenderer.render(hint), at: location, retry: retry)
    }

    /// 首次启动弹系统授权框（AX 直读与模拟 ⌘C 都依赖辅助功能权限）。
    /// 授权因覆盖安装签名变更而失效时不再只是提示：系统只会把用户引到一个已经勾选的开关上，
    /// 所以每次启动自动跑一次「修复授权」（重置 TCC 条目 + 重新提示），失败也由状态页给出原因；
    /// 守卫保证一次运行内只自动修复一次，避免刷新状态时反复重置。
    private func requestAccessibilityIfNeeded() {
        if statusModel.accessibilityState == .invalidated {
            guard !didAutoRepairAccessibility else { return }
            didAutoRepairAccessibility = true
            Log.app.warning("辅助功能授权已因签名变更失效，启动时自动重建授权记录")
            statusModel.repairAccessibilityPermission()
            return
        }
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            Log.app.warning("需要辅助功能权限：系统设置 → 隐私与安全 → 辅助功能，勾选本程序后重启")
        }
    }
}

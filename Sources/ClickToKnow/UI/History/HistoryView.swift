import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 历史记录（生词本）：左侧「搜索 + 来源筛选 + 按日分组列表」，右侧完整释义详情。
/// 支持单条删除、清空（二次确认）与按当前筛选导出 CSV / Anki TSV；
/// 数据源是 HistoryStore.shared，窗口打开时拉取，并订阅变更通知实时刷新。
@MainActor
struct HistoryView: View {
    /// 全量记录（新 → 旧），筛选只作用于展示层
    @State private var entries: [HistoryEntry] = []
    /// 一次性派生的列表结果（筛选 / 分组 / 预览 / id 索引）：
    /// 只在数据或筛选变化时重算，body 各处只读，避免每次渲染多遍全量扫描
    @State private var listing = HistoryListing.empty
    /// 左列表当前选中条目 id
    @State private var selection: HistoryEntry.ID?
    /// 搜索关键词（词条或释义内容）
    @State private var query = ""
    /// 防抖后实际参与筛选的关键词：逐键输入不再逐键全量扫描
    @State private var appliedQuery = ""
    /// 搜索防抖任务（连续输入时取消重排）
    @State private var queryDebounce: Task<Void, Never>?
    /// 来源筛选（全部 / 大模型 / 系统词典）
    @State private var sourceFilter: HistoryFilter.Source = .all
    @State private var favoritesOnly = false
    /// 清空确认弹窗开关
    @State private var pendingClear = false
    /// 启动加载时的问题（如旧文件损坏、写入失败）：顶部常驻提示，避免用户以为数据莫名消失
    @State private var loadWarning: String?
    /// 历史库不可用 / 待迁移 / 旧文件损坏：显示处理入口（重试、从空历史开始）
    @State private var blockedReason: HistoryBlockReason?
    /// 历史是否仍在后台准备（首次升级导入旧数据）
    @State private var isPreparingHistory = true
    /// 「从空历史开始」二次确认
    @State private var confirmsStartEmpty = false
    /// 底部状态栏的短提示（导出 / 删除 / 清空结果）
    @State private var notice: String?
    /// 提示是否为失败态（决定文字颜色）
    @State private var noticeIsError = false
    /// 提示自动消失任务（连续操作时取消重排）
    @State private var noticeTask: Task<Void, Never>?
    /// 搜索框焦点（⌘F 聚焦）
    @FocusState private var searchFocused: Bool
    /// 悬停中的来源胶囊：驱动未选中态的浅底反馈（选中态底色已足够醒目，不再叠加）
    @State private var hoveredSourceChip: HistoryFilter.Source?
    /// 悬停中的收藏胶囊（与来源胶囊同一套 hover 反馈）
    @State private var hoveredFavoriteChip = false
    /// 侧栏悬停行：轻量高亮反馈，选中态仍交给 List 原生渲染
    @State private var hoveredID: HistoryEntry.ID?
    /// 列表的滚动代理：键盘导航时把目标行滚进可视区
    @State private var listProxy: ScrollViewProxy?
    /// 已折叠的日期分组（自管折叠态：原生 Section 在 sidebar 下折叠态不可控）
    @State private var collapsedDays: Set<Date> = []
    /// 悬停中的分组标题：驱动色带提亮与小手光标
    @State private var hoveredHeader: Date?
    /// 详情页里已展开原文的长文本记录（默认折叠，避免整段原文把译文挤到屏幕外）
    @State private var expandedOriginalThreads: Set<HistoryEntry.ID> = []
    /// 侧栏显隐自管：不依赖原生开关的隐式状态，折叠后工具栏按钮保证能再展开
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// 历史列表与年度热力图共用同一窗口和同一份 entries，不新增第二套数据订阅
    @State private var page: Page = .history
    /// 待确认删除的词条（非 nil 时弹二次确认）：删除会级联删掉全部追问，不可恢复
    @State private var pendingDeletion: HistoryListing.Thread?
    /// 最近一次用键盘 ← 折叠的分组：选中项被移出折叠组后，→ 仍能把它展开回来
    @State private var lastCollapsedDay: Date?
    /// 当前生效的高亮关键词：随 listing 一起重算（不在 body 里反复拆词），
    /// 只在筛选关键词变化时更新，避免每次渲染都重新切分可见行文本
    @State private var highlightKeywords: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            pageSwitcher
            Divider()
            content
        }
            .frame(minWidth: 760, minHeight: 480)
            .toolbar { toolbarContent }
            .confirmationDialog("清空全部历史记录？", isPresented: $pendingClear) {
                Button("清空 \(entries.count) 条记录", role: .destructive) { clearAll() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后无法恢复；已经导出的文件不受影响。")
            }
            // 删除词条会级联删掉全部追问且不可恢复：详情按钮 / 行内按钮 / ⌫ / 右键菜单
            // 统一走二次确认（单轮追问的删除仍即点即删，影响面小）
            .confirmationDialog(
                Text(deleteDialogTitle),
                isPresented: Binding(
                    get: { pendingDeletion != nil },
                    set: { if !$0 { pendingDeletion = nil } }
                ),
                presenting: pendingDeletion
            ) { thread in
                Button(thread.hasRounds ? "删除词条及 \(thread.rounds.count) 轮追问" : "删除", role: .destructive) {
                    delete(thread)
                    pendingDeletion = nil
                }
                Button("取消", role: .cancel) { pendingDeletion = nil }
            } message: { thread in
                Text(deleteDialogMessage(for: thread))
            }
            .background(pageShortcutCatcher)
            .onAppear { reload() }
            .onChange(of: query) { newValue in scheduleQuery(newValue) }
            .onChange(of: filter) { _ in
                rebuildListing()
                reconcileSelection()
            }
            .onChange(of: favoritesOnly) { _ in
                rebuildListing()
                reconcileSelection()
            }
            .onReceive(NotificationCenter.default.publisher(for: HistoryStore.didChangeNotification)) { _ in
                reload()
            }
            .onReceive(NotificationCenter.default.publisher(for: HistoryStore.didFailToSaveNotification)) { _ in
                if let message = HistoryStore.shared.lastSaveError {
                    showNotice(message, isError: true)
                }
            }
            .onDisappear {
                noticeTask?.cancel()
                queryDebounce?.cancel()
            }
    }

    /// 两栏主体：侧栏显隐绑定自管状态。macOS 14+ 移除原生侧栏开关，
    /// 统一用工具栏里自己的按钮，避免双开关或原生开关在 AppKit 壳下不渲染。
    @ViewBuilder
    private var splitView: some View {
        if #available(macOS 14.0, *) {
            navigationSplit.toolbar(removing: .sidebarToggle)
        } else {
            navigationSplit
        }
    }

    private var navigationSplit: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 400)
        } detail: {
            detail
        }
    }

    /// 页面主体：热力图只读父视图的历史镜像，通过闭包回到既有线程详情
    @ViewBuilder
    private var content: some View {
        switch page {
        case .history:
            splitView
        case .heatmap:
            HeatmapView(
                entries: entries,
                loadWarning: loadWarning,
                blockedReason: blockedReason,
                isPreparing: isPreparingHistory,
                onOpenEntry: openFromHeatmap,
                onRetry: { HistoryStore.shared.retryPreparation() }
            )
        }
    }

    /// 页面切换：正文顶部的紧凑胶囊分段。
    /// AppKit 壳窗口的 .principal 工具项实机不渲染，入口必须留在正文里（实机事故），
    /// 所以这里用自绘分段而不是系统 segmented：去掉冗余的「页面」标签、带上图标，
    /// 整条压到一行胶囊，把垂直空间让给列表。
    private var pageSwitcher: some View {
        HStack(spacing: 2) {
            ForEach(Page.allCases) { item in
                pageTab(item)
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: CTKRadius.control + 1))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("历史窗口页面")
    }

    /// 单个页面标签：选中态用控件底色 + 细描边提出来，未选中态只留次要色文字，
    /// 悬停给一档浅底反馈（`.plain` 按钮样式没有自带 hover）
    private func pageTab(_ item: Page) -> some View {
        let isActive = page == item
        return Button {
            withAnimation(.easeInOut(duration: CTKAnimation.normal)) { page = item }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: item.icon)
                    .font(.system(size: CTKFont.secondary, weight: .semibold))
                Text(item.title)
                    .font(.callout.weight(isActive ? .semibold : .regular))
            }
            .foregroundStyle(isActive ? Color.primary : Color.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: CTKRadius.small + 1)
                    .fill(isActive ? Color(nsColor: .controlBackgroundColor) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CTKRadius.small + 1)
                    .strokeBorder(isActive ? Color.primary.opacity(0.10) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: CTKRadius.small + 1))
        }
        .buttonStyle(.plain)
        .help(item.title)
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    // MARK: - 左侧列表

    /// 侧栏：搜索框 + 来源胶囊 + 分组列表 + 底部计数。
    /// 筛选是否生效在这里算一次并向下透传，避免 body 各处重复推导。
    private var sidebar: some View {
        let filtersActive = hasActiveFilters
        return VStack(spacing: 0) {
            if let blockedReason {
                blockedBanner(blockedReason)
            } else if let loadWarning {
                warningBanner(loadWarning)
            }
            VStack(spacing: CTKSpacing.m) {
                searchField
                filterBar(filtersActive: filtersActive)
            }
            .padding(.horizontal, CTKSpacing.l)
            .padding(.top, 10)
            .padding(.bottom, 10)

            Divider()

            if listing.visible.isEmpty {
                if blockedReason != nil {
                    // 历史不可用时下面已经给出处理入口，不再重复「还没有查询记录」
                    Spacer()
                } else if isPreparingHistory {
                    preparingHistory
                } else {
                    emptySidebar(filtersActive: filtersActive)
                }
            } else {
                entryList
            }

            footer(filtersActive: filtersActive)
        }
    }

    /// 顶部告警横幅：只在启动加载出问题时出现（如原文件损坏已备份），不占常驻空间。
    /// 版式与 blockedBanner 对齐：主色标题 + 次要色正文，两档横幅观感一致。
    private func warningBanner(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("历史记录加载遇到问题", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topTrailing) {
            Button {
                loadWarning = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: CTKFont.badge))
            }
            .buttonStyle(.plain)
            .help("已知悉，隐藏提示")
        }
        .padding(.horizontal, CTKSpacing.l)
        .padding(.vertical, CTKSpacing.m)
        .background(CTKColor.warningBackground)
    }

    /// 历史库不可用时的处理面板：说明原因，并给出「重新加载 / 从空历史开始」入口。
    /// 后台准备期间（首次升级导入）单独显示 preparingHistory，不误报成空历史。
    private func blockedBanner(_ reason: HistoryBlockReason) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("历史记录暂不可用", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)
            Text(reason.message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("重新加载") { HistoryStore.shared.retryPreparation() }
                    .neutralActionStyle()
                    .controlSize(.small)
                    .disabled(isPreparingHistory)
                if case .corruptLegacyJSON = reason {
                    Button("从空历史开始…", role: .destructive) { confirmsStartEmpty = true }
                        .destructiveActionStyle()
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, CTKSpacing.l)
        .padding(.vertical, 10)
        .background(CTKColor.warningBackground)
        .confirmationDialog("从空历史开始？", isPresented: $confirmsStartEmpty) {
            Button("从空历史开始", role: .destructive) {
                HistoryStore.shared.startEmptyAfterCorruptLegacy()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("旧的 history.json 无法解析。原文件会备份为 history.corrupt-…json（可人工抢救），之后不再尝试导入。")
        }
    }

    /// 首次升级导入旧历史期间的占位，避免被误认为「没有记录」
    private var preparingHistory: some View {
        VStack(spacing: CTKSpacing.m) {
            Spacer()
            ProgressView().controlSize(.small)
            Text("正在准备历史记录…")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    /// 自绘搜索框：系统 .searchable 依赖工具栏，这里在侧栏内固定展示更稳定
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: CTKFont.secondary))
                .foregroundStyle(.secondary)
            TextField("搜索词条或释义", text: $query)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($searchFocused)
            if !query.isEmpty {
                Button {
                    clearQuery()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: CTKFont.secondary))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("清空搜索")
            } else if !searchFocused {
                // 空且未聚焦时提示快捷键：侧栏内没有工具栏搜索框，入口全靠 ⌘F
                Text("⌘F")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        // 底色与描边用系统控件色，深浅色模式自动跟随；聚焦时描边切强调色
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: CTKRadius.control))
        .overlay(
            RoundedRectangle(cornerRadius: CTKRadius.control)
                .strokeBorder(
                    searchFocused ? Color(nsColor: .controlAccentColor) : Color(nsColor: .separatorColor),
                    lineWidth: searchFocused ? 1.5 : 1
                )
        )
        .animation(.easeInOut(duration: CTKAnimation.quick), value: searchFocused)
        .onExitCommand { escapeSearch() }
    }

    /// Esc：有内容先清空，没内容则收焦点。
    /// 收焦点必须推迟到下一轮 runloop：Esc 此刻仍在字段编辑器内处理，
    /// 同步赋值会被随后的编辑状态覆盖回去（与设置页数值框同一教训）。
    private func escapeSearch() {
        if !query.isEmpty {
            clearQuery()
        } else {
            DispatchQueue.main.async { searchFocused = false }
        }
    }

    /// 来源胶囊筛选条：来源三档 + 收藏星标开关，右侧一键重置
    private func filterBar(filtersActive: Bool) -> some View {
        HStack(spacing: 6) {
            ForEach(HistoryFilter.Source.allCases) { source in
                filterChip(source)
            }
            favoriteChip
            Spacer(minLength: 0)
            if filtersActive {
                Button {
                    resetFilter()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: CTKFont.secondary))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("清除关键词、来源与收藏筛选")
            }
        }
    }

    /// 单个来源胶囊：选中态用强调色浅底 + 细描边突出，未选中也有浅底保持胶囊形态；
    /// 未选中时悬停提亮一档，补足 `.plain` 样式缺失的 hover 反馈
    private func filterChip(_ source: HistoryFilter.Source) -> some View {
        let isActive = sourceFilter == source
        let isHovered = hoveredSourceChip == source
        return Button {
            sourceFilter = source
        } label: {
            Text(source.title)
                .font(.caption)
                .fontWeight(isActive ? .semibold : .regular)
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .frame(height: Self.chipHeight)
                .background(
                    isActive
                        ? Color.accentColor.opacity(0.15)
                        : Color.primary.opacity(isHovered ? 0.05 : 0.04),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(isActive ? Color.accentColor.opacity(0.35) : Color.clear)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hoveredSourceChip = inside ? source : (hoveredSourceChip == source ? nil : hoveredSourceChip)
        }
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }

    /// 收藏开关胶囊：星标点亮表示「仅显示收藏」，比整行 Toggle 更省侧栏高度。
    /// 选中色沿用黄色（收藏语义全局统一为黄色）
    private var favoriteChip: some View {
        let isHovered = hoveredFavoriteChip
        return Button {
            favoritesOnly.toggle()
        } label: {
            Image(systemName: favoritesOnly ? "star.fill" : "star")
                .font(.system(size: CTKFont.badge, weight: .semibold))
                .foregroundStyle(favoritesOnly ? CTKColor.favorite : Color.secondary)
                .padding(.horizontal, CTKSpacing.m)
                .padding(.vertical, CTKSpacing.s)
                .frame(height: Self.chipHeight)
                .background(
                    favoritesOnly
                        ? CTKColor.favorite.opacity(0.18)
                        : Color.primary.opacity(isHovered ? 0.05 : 0.04),
                    in: Capsule()
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in hoveredFavoriteChip = inside }
        .help("仅显示收藏")
        .accessibilityLabel("仅显示收藏")
        .accessibilityAddTraits(favoritesOnly ? .isSelected : [])
    }

    /// 按天分组后的列表（新 → 旧）。
    /// 不用原生 Section：sidebar 样式下它是折叠态不可控的灰底整高行（实测事故）。
    /// 改平铺行 + 自管 collapsedDays：默认全展开、点击日期色带折叠/展开该组。
    ///
    /// 选中也不走 List(selection:)：无 tag 的标题行会以隐式索引参与原生选中映射，
    /// 与有 tag 的条目行混排时点击位置与实际选中 id 错位（左侧高亮与右侧详情脱节，实测事故）。
    /// 改行内 onTapGesture 手动写 selection + 自绘选中底，映射恒等、任何系统版本行为一致。
    private var entryList: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(listing.sections) { section in
                    groupHeader(section)
                    if !collapsedDays.contains(section.id) {
                        ForEach(section.threads) { thread in
                            row(thread)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .onAppear { listProxy = proxy }
            .onDisappear { listProxy = nil }
            .onMoveCommand { direction in
                switch direction {
                case .up, .down: moveSelection(direction)
                case .left: collapseSelectedSection()
                case .right: expandSelectedSection()
                default: break
                }
            }
            .onDeleteCommand {
                guard let thread = selectedThread else { return }
                requestDelete(thread)
            }
        }
    }

    /// ← 折叠选中项所在的日期分组：选中项若被藏进折叠组，就交给紧邻的可见行，
    /// 避免列表里高亮消失、右侧详情却还开着上一条（同时记住这次折叠，→ 能展开回来）
    private func collapseSelectedSection() {
        guard let selection, let sectionID = listing.sectionID(containing: selection) else { return }
        guard !collapsedDays.contains(sectionID) else { return }
        let fallback = listing.fallbackSelection(
            hiding: sectionID, current: selection, collapsedDays: collapsedDays
        )
        withAnimation(.easeInOut(duration: 0.18)) {
            collapsedDays.insert(sectionID)
            lastCollapsedDay = sectionID
            if let fallback { self.selection = fallback }
        }
    }

    /// → 展开分组：优先展开选中项所在组；选中项已被 ← 移出折叠组时，展开最近一次折叠的那一组
    private func expandSelectedSection() {
        if let selection, let sectionID = listing.sectionID(containing: selection),
           collapsedDays.contains(sectionID) {
            withAnimation(.easeInOut(duration: 0.18)) { _ = collapsedDays.remove(sectionID) }
            return
        }
        guard let last = lastCollapsedDay, collapsedDays.contains(last) else { return }
        withAnimation(.easeInOut(duration: 0.18)) { _ = collapsedDays.remove(last) }
    }

    /// 方向键在「展开中的线程」里上下移动选中项（折叠组内的行不可见，不参与导航）。
    /// 键盘导航后主动滚到目标行：折叠 / 筛选后目标行可能在可视区外，不滚会「选中但看不见」。
    private func moveSelection(_ direction: MoveCommandDirection) {
        let rows = listing.visibleThreads(collapsedDays: collapsedDays)
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selection } ?? -1
        let next: Int
        switch direction {
        case .up: next = max(0, current - 1)
        case .down: next = min(rows.count - 1, current + 1)
        default: return
        }
        selection = rows[next].id
        // anchor 传 nil 走最小滚动：目标行已可见时不再每次都把它拽到中央
        listProxy?.scrollTo(rows[next].id, anchor: nil)
    }

    /// 分组标题行：淡强调色色带（不再常驻描边），箭头常显指示折叠态，
    /// 悬停才提亮并换小手光标，点击折叠 / 展开。无 tag 不参与选中；不透明底色遮掉原生行高亮。
    /// 行内边距与条目行共用 `Self.listRowInsets` + 同一档水平 padding：两行的色带 / 卡片同宽，
    /// 不会出现「标题比内容窄一截」的错位（实机反馈）。
    private func groupHeader(_ section: HistoryListing.DaySection) -> some View {
        let collapsed = collapsedDays.contains(section.id)
        let tint = Color.accentColor
        let hovered = hoveredHeader == section.id
        return HStack(spacing: 7) {
            Image(systemName: "chevron.down")
                .font(.system(size: CTKFont.badge, weight: .bold))
                .foregroundStyle(hovered ? tint : Color.secondary)
                .rotationEffect(.degrees(collapsed ? -90 : 0))
            Text(section.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 6)
            Text("\(section.recordCount)")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 7)
                .padding(.vertical, CTKSpacing.xs)
                .background(tint.opacity(0.14), in: Capsule())
        }
        .padding(.horizontal, CTKSpacing.s)
        .padding(.vertical, 6)
        .background(
            ZStack {
                // 不透明底：遮住 sidebar 原生悬停/选中高亮，色带观感才干净
                RoundedRectangle(cornerRadius: CTKRadius.small).fill(Color(nsColor: .windowBackgroundColor))
                RoundedRectangle(cornerRadius: CTKRadius.small).fill(tint.opacity(hovered ? 0.13 : 0.06))
            }
        )
        .overlay(
            RoundedRectangle(cornerRadius: CTKRadius.small)
                .strokeBorder(tint.opacity(hovered ? 0.22 : 0))
        )
        .contentShape(RoundedRectangle(cornerRadius: CTKRadius.small))
        .listRowInsets(Self.listRowInsets)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.18)) {
                if collapsed {
                    collapsedDays.remove(section.id)
                } else {
                    collapsedDays.insert(section.id)
                }
            }
        }
        .onHover { inside in
            // 离开只清自己的悬停态，避免快速划过时把新标题的悬停误清掉
            if inside {
                hoveredHeader = section.id
                NSCursor.pointingHand.set()
            } else if hoveredHeader == section.id {
                hoveredHeader = nil
                NSCursor.arrow.set()
            }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("\(section.title)，\(section.recordCount) 条，\(collapsed ? "已折叠" : "已展开")")
    }

    /// 列表行统一内边距：分组标题色带与条目卡片必须同宽同起点，
    /// 否则在带行内边距的 sidebar 样式下标题会比内容窄一截（实机反馈）。
    private static let listRowInsets = EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8)

    /// 筛选胶囊统一高度：来源胶囊与收藏胶囊原本各自算内边距，文字与图标行高不同，
    /// 并排时一颗高一颗矮，统一后才是同一条胶囊栏。
    private static let chipHeight: CGFloat = 22

    /// 单行（一个词条）：来源徽标 + 词条/时间、来源与模型、释义首行预览、追问轮数；
    /// 追问不再各占一行——行右侧的「N 轮追问」胶囊提示详情里还有多轮对话可读。
    /// 悬停时右上角的时间换成收藏 / 删除快捷按钮（不必再走右键菜单），搜索关键词在标题与预览里高亮。
    private func row(_ thread: HistoryListing.Thread) -> some View {
        let entry = thread.primaryEntry
        let source = entry.map(Self.presentation(of:))
        let isHovered = hoveredID == thread.id
        return HStack(alignment: .top, spacing: CTKSpacing.m) {
            if let source {
                sourceBadge(source)
                    .padding(.top, 1)
            }
            VStack(alignment: .leading, spacing: CTKSpacing.xs) {
                HStack(alignment: .center, spacing: 5) {
                    // 长文本词条在列表里同样只取首行预览，保证截断处带省略号而不是被换行硬切
                    highlightedText(
                        thread.hasLongTitle ? thread.compactTitle : thread.title,
                        font: .system(size: 13, weight: .semibold)
                    )
                    .lineLimit(1)
                    if thread.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: CTKFont.badge))
                            .accessibilityLabel("已收藏")
                            .foregroundStyle(CTKColor.favorite)
                    }
                    Spacer(minLength: 6)
                    // 时间与快捷按钮叠在同一格：悬停时按钮浮出，标题不会被挤窄
                    ZStack(alignment: .trailing) {
                        Text(thread.latestDate.formatted(date: .omitted, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .opacity(isHovered ? 0 : 1)
                        if isHovered {
                            rowActions(thread)
                        }
                    }
                    .frame(width: Self.rowActionWidth, alignment: .trailing)
                }

                HStack(spacing: 6) {
                    if let source {
                        Text(source.label)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if thread.hasRounds {
                        roundCountChip(thread.rounds.count)
                    }
                }

                let preview = entry.flatMap { listing.previews[$0.id] } ?? ""
                if !preview.isEmpty {
                    highlightedText(preview, font: .caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, CTKSpacing.s)
        .padding(.horizontal, CTKSpacing.s)
        .background(
            RoundedRectangle(cornerRadius: CTKRadius.small)
                .fill(
                    selection == thread.id
                        ? CTKColor.selectedFill
                        : Color.primary.opacity(isHovered ? 0.05 : 0)
                )
        )
        // 选中态再描一圈细边：只靠浅底色在长列表里不够醒目
        .overlay(
            RoundedRectangle(cornerRadius: CTKRadius.small)
                .strokeBorder(selection == thread.id ? Color.accentColor.opacity(0.35) : Color.clear)
        )
        // 与分组标题共用同一套行内边距：色带与卡片同宽同起点；
        // 原生分隔线与行背景一并去掉，圆角卡片才不会被拉成整行方条
        .listRowInsets(Self.listRowInsets)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .contentShape(Rectangle())
        .onTapGesture {
            selection = thread.id
        }
        .onHover { inside in
            // 离开只清自己的悬停态，避免快速划过时把新行的悬停误清掉
            if inside {
                hoveredID = thread.id
            } else if hoveredID == thread.id {
                hoveredID = nil
            }
        }
        .contextMenu {
            if let entry {
                Button("复制释义") { copy(entry) }
            }
            Button(thread.isFavorite ? "取消收藏" : "收藏") { toggleFavorite(thread) }
            Divider()
            Button(thread.hasRounds ? "删除词条及 \(thread.rounds.count) 轮追问" : "删除", role: .destructive) {
                requestDelete(thread)
            }
        }
    }

    /// 行内快捷操作：悬停时浮出，收藏 / 删除不必再走右键菜单。
    /// 点击时顺手选中该行：即使父级的 onTapGesture 一并触发，语义也保持一致。
    private func rowActions(_ thread: HistoryListing.Thread) -> some View {
        HStack(spacing: 2) {
            Button {
                selection = thread.id
                toggleFavorite(thread)
            } label: {
                Image(systemName: thread.isFavorite ? "star.fill" : "star")
                    .font(.system(size: CTKFont.badge, weight: .semibold))
                    .foregroundStyle(thread.isFavorite ? CTKColor.favorite : Color.secondary)
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(thread.isFavorite ? "取消收藏" : "收藏")

            Button {
                selection = thread.id
                requestDelete(thread)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: CTKFont.badge))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(thread.hasRounds ? "删除词条及其全部追问" : "删除这条记录")
        }
    }

    /// 行右上角固定宽度：时间与快捷按钮叠在同一格里切换，宽度固定标题才不会忽宽忽窄
    private static let rowActionWidth: CGFloat = 46

    /// 关键词高亮文本：命中片段换强调色 + 加粗，其余保持原样；
    /// 无关键词或无命中时退回原文（省掉一次富文本拼接）
    private func highlightedText(_ text: String, font: Font) -> Text {
        let segments = HistoryHighlight.segments(of: text, keywords: highlightKeywords)
        guard segments.contains(where: \.isMatch) else { return Text(text).font(font) }
        return segments.reduce(Text("")) { partial, segment in
            partial + (segment.isMatch
                ? Text(segment.text).font(font).bold().foregroundColor(Color.accentColor)
                : Text(segment.text).font(font))
        }
    }

    /// 删除词条统一走二次确认：会级联删掉全部追问且不可恢复
    private func requestDelete(_ thread: HistoryListing.Thread) {
        pendingDeletion = thread
    }

    /// 删除确认标题：含追问时把「连同追问一起删」写进标题，避免用户以为只删词条
    private var deleteDialogTitle: String {
        guard let thread = pendingDeletion else { return "删除这条记录？" }
        return thread.hasRounds ? "删除词条及其 \(thread.rounds.count) 轮追问？" : "删除这条记录？"
    }

    /// 删除确认正文：带上词条名（长文本只给压缩后的首行），让用户确认删的是哪一条
    private func deleteDialogMessage(for thread: HistoryListing.Thread) -> String {
        let title = thread.hasLongTitle ? thread.compactTitle : thread.title
        return "「\(title)」删除后无法恢复。"
    }

    /// 追问轮数胶囊：让「这一行背后还有对话」在列表层面可见，不用点开才知道
    private func roundCountChip(_ count: Int) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "text.bubble")
                .font(.system(size: CTKFont.badge))
            Text("\(count) 轮追问")
                .font(.caption2)
        }
        .foregroundStyle(Color.accentColor)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Color.accentColor.opacity(0.12), in: Capsule())
        .accessibilityLabel("含 \(count) 轮追问")
    }

    /// 来源徽标：图标落在来源色浅底圆角块里，列表扫读时一眼区分大模型 / 词典
    private func sourceBadge(_ source: SourcePresentation) -> some View {
        Image(systemName: source.icon)
            .font(.system(size: CTKFont.badge, weight: .semibold))
            .foregroundStyle(source.color)
            .frame(width: 22, height: 22)
            .background(source.color.opacity(0.14), in: RoundedRectangle(cornerRadius: CTKRadius.small))
    }

    /// 无记录 / 无匹配时的侧栏空态
    private func emptySidebar(filtersActive: Bool) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: filtersActive ? "line.3.horizontal.decrease.circle" : "clock.arrow.circlepath")
                .font(.system(size: CTKFont.cardIcon, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: 56, height: 56)
                .background(CTKColor.hoverFill, in: Circle())
            Text(filtersActive ? "没有匹配的记录" : "还没有查询记录")
                .font(.callout)
                .foregroundStyle(.secondary)
            if filtersActive {
                Button("清除筛选") { resetFilter() }
                    .buttonStyle(.link)
            } else {
                Text("选中文字后按快捷键查询，结果会自动收进这里。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 20)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 底部状态栏：总数 / 筛选计数 + 操作反馈（带结果图标，成功/失败一眼可辨）。
    /// 追问归入词条后列表行数少于记录数，多出来的部分单独标出，避免「怎么少了」的错觉
    private func footer(filtersActive: Bool) -> some View {
        let summary = filtersActive
            ? "共 \(entries.count) 条 · 筛选后 \(listing.visible.count) 条"
            : "共 \(entries.count) 条记录" + threadCountSuffix
        return VStack(spacing: 0) {
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: CTKFont.badge))
                    .foregroundStyle(.tertiary)
                Text(summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let notice {
                    HStack(spacing: 3) {
                        Image(systemName: noticeIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .font(.system(size: CTKFont.badge))
                        Text(notice)
                            .font(.caption2)
                    }
                    .foregroundStyle(noticeIsError ? Color.red : Color.green)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, CTKSpacing.l)
            .padding(.vertical, 6)
            .animation(.easeInOut(duration: CTKAnimation.normal), value: notice)
        }
    }

    // MARK: - 右侧详情

    /// 详情区：有选中词条 / 记录展示全文，否则给出引导
    @ViewBuilder
    private var detail: some View {
        if let thread = selectedThread {
            detailView(thread)
        } else {
            placeholder
        }
    }

    /// 详情正文：词条标题与操作 + 元信息胶囊 + 释义卡片 + 多轮追问对话
    private func detailView(_ thread: HistoryListing.Thread) -> some View {
        let entry = thread.primaryEntry
        let source = entry.map(Self.presentation(of:))
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: CTKSpacing.xl) {
                    // 顶部锚点：切换条目时把详情滚回开头——SwiftUI 会复用同一个 ScrollView，
                    // 不显式回顶就会停在上一条的滚动位置（读长文时最容易看错）
                    Color.clear
                        .frame(height: 0)
                        .id(Self.detailTopID)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: CTKSpacing.m) {
                            // 长文本词条只显示首行预览：整段原文交给下方可折叠的「原文」块，
                            // 否则标题字号会把详情页上半屏撑满、按钮与元信息被挤到中部
                            Text(thread.hasLongTitle ? thread.compactTitle : thread.title)
                                .font(.title2.bold())
                                .lineLimit(thread.hasLongTitle ? 2 : nil)
                                .truncationMode(.tail)
                                .textSelection(.enabled)
                            Button {
                                toggleFavorite(thread)
                            } label: {
                                Image(systemName: thread.isFavorite ? "star.fill" : "star")
                                    .font(.system(size: CTKFont.title))
                                    .foregroundStyle(thread.isFavorite ? CTKColor.favorite : Color.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(thread.isFavorite ? "取消收藏" : "收藏")
                            Spacer(minLength: 12)
                            if let root = thread.root {
                                Button {
                                    copy(root)
                                } label: {
                                    Label("复制", systemImage: "doc.on.doc")
                                }
                                .buttonStyle(.bordered)
                                .help("复制释义正文")
                            }
                            Button(role: .destructive) {
                                requestDelete(thread)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .buttonStyle(.bordered)
                            .tint(.red)
                            .help(thread.hasRounds ? "删除词条及其全部追问" : "删除这条记录")
                        }

                        HStack(spacing: CTKSpacing.m) {
                            if let source, let entry {
                                metaChip(systemImage: source.icon, text: source.label, color: source.color)
                                metaChip(
                                    systemImage: "clock",
                                    text: entry.date.formatted(date: .abbreviated, time: .shortened),
                                    color: .secondary
                                )
                            }
                            if thread.hasRounds {
                                metaChip(
                                    systemImage: "text.bubble",
                                    text: "\(thread.rounds.count) 轮追问",
                                    color: .accentColor
                                )
                            }
                        }
                    }

                    // 长文本词条（翻译长文 / 整段选中）：原文默认折叠 4 行，完整内容可展开或复制；
                    // 不折叠的话整段原文会把下方的译文推到屏幕外，详情页读起来像在翻原文。
                    if let root = thread.root, thread.hasLongTitle {
                        originalSection(text: root.term, threadID: thread.id)
                    }

                    // 释义正文落在浅色卡片里，与窗口底色拉开层次，长文阅读更聚焦。
                    // 词条被裁剪 / 删除后只剩追问，此时直接从对话读起
                    if let root = thread.root {
                        MarkdownText(markdown: root.content)
                            .padding(18)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: CTKRadius.card))
                            .overlay(
                                RoundedRectangle(cornerRadius: CTKRadius.card)
                                    .strokeBorder(Color.primary.opacity(0.07))
                            )
                    }

                    if thread.hasRounds {
                        conversationSection(thread.rounds)
                    }
                }
                .padding(CTKSpacing.xxl)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .onChange(of: selection) { _ in
                proxy.scrollTo(Self.detailTopID, anchor: .top)
            }
        }
    }

    /// 详情页顶部锚点 id（切换条目时回顶用）
    private static let detailTopID = "history-detail-top"

    /// 多轮追问：按发生顺序排成对话卡片（旧 → 新），每轮可单独收藏 / 复制 / 删除
    private func conversationSection(_ rounds: [HistoryEntry]) -> some View {
        VStack(alignment: .leading, spacing: CTKSpacing.l) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.text.bubble.right")
                    .font(.system(size: CTKFont.secondary))
                    .foregroundStyle(Color.accentColor)
                Text("追问对话 · \(rounds.count) 轮")
                    .font(.headline)
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: CTKSpacing.l) {
                ForEach(rounds) { round in
                    roundCard(round)
                }
            }
        }
    }

    /// 单轮追问：问题 + 时间 + 收藏 / 删除；回答正文去掉只服务于归组导出的「针对」标记
    private func roundCard(_ round: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: CTKSpacing.m) {
                Text(round.term)
                    .font(.callout.weight(.semibold))
                    .textSelection(.enabled)
                if round.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: CTKFont.badge))
                        .foregroundStyle(CTKColor.favorite)
                }
                Spacer(minLength: 8)
                Text(round.date.formatted(date: .omitted, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Button {
                    HistoryStore.shared.toggleFavorite(id: round.id)
                } label: {
                    Image(systemName: round.isFavorite ? "star.fill" : "star")
                        .font(.system(size: CTKFont.badge))
                        .foregroundStyle(round.isFavorite ? CTKColor.favorite : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(round.isFavorite ? "取消收藏" : "收藏这一轮")
                Button(role: .destructive) {
                    delete(round)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: CTKFont.badge))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("删除这一轮追问")
            }
            MarkdownText(markdown: FollowUpPrompt.historyAnswer(in: round.content))
                .padding(14)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: CTKRadius.card))
                .overlay(
                    RoundedRectangle(cornerRadius: CTKRadius.card)
                        .strokeBorder(Color.primary.opacity(0.07))
                )
        }
        .padding(14)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: CTKRadius.card))
        .contextMenu {
            Button("复制回答") { copyAnswer(round) }
        }
    }

    /// 长文本词条的原文块：默认折叠 4 行（可展开 / 收起），并支持整体复制。
    /// 展开状态按记录 id 记忆，切到别的记录再切回来仍然保持。
    private func originalSection(text: String, threadID: HistoryEntry.ID) -> some View {
        let expanded = expandedOriginalThreads.contains(threadID)
        return VStack(alignment: .leading, spacing: CTKSpacing.m) {
            HStack(spacing: CTKSpacing.l) {
                Text("原文")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    copyOriginal(text)
                } label: {
                    HStack(spacing: CTKSpacing.xs) {
                        Image(systemName: "doc.on.doc").font(.caption)
                        Text("复制原文").font(.caption)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("复制完整原文到剪贴板")
                Button {
                    toggleOriginalExpansion(threadID)
                } label: {
                    HStack(spacing: CTKSpacing.xs) {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                        Text(expanded ? "收起原文" : "展开原文").font(.caption)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(expanded ? nil : 4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: CTKRadius.card))
        .overlay(
            RoundedRectangle(cornerRadius: CTKRadius.card)
                .strokeBorder(Color.primary.opacity(0.06))
        )
    }

    private func toggleOriginalExpansion(_ threadID: HistoryEntry.ID) {
        if expandedOriginalThreads.contains(threadID) {
            expandedOriginalThreads.remove(threadID)
        } else {
            expandedOriginalThreads.insert(threadID)
        }
    }

    /// 复制长文本词条的原文：不受折叠状态影响，始终复制完整内容
    private func copyOriginal(_ text: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showNotice("已复制原文")
    }

    /// 元信息胶囊（来源 / 时间）：浅底 + 同色细描边
    private func metaChip(systemImage: String, text: String, color: Color) -> some View {
        HStack(spacing: CTKSpacing.s) {
            Image(systemName: systemImage)
                .font(.system(size: CTKFont.badge, weight: .semibold))
            Text(text)
                .font(.caption)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, CTKSpacing.s)
        .background(color.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.22)))
    }

    /// 未选中条目时的占位页
    private var placeholder: some View {
        VStack(spacing: CTKSpacing.l) {
            Image(systemName: "text.quote")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Color.accentColor.opacity(0.7))
                .frame(width: 64, height: 64)
                .background(Color.accentColor.opacity(0.08), in: Circle())
            Text(entries.isEmpty ? "查询结果会收进这里" : "选中左侧条目查看完整释义")
                .font(.callout)
                .foregroundStyle(.secondary)
            if !entries.isEmpty {
                Text("列表按日期分组，支持搜索、来源筛选与收藏")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 工具栏

    /// 侧栏开关 + 导出菜单 + 清空（清空需二次确认）。
    /// 侧栏开关自管显隐：原生开关在 AppKit 壳下曾整体不渲染，折叠后无法再展开。
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if page == .history {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(.easeInOut(duration: CTKAnimation.normal)) {
                        columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
                    }
                } label: {
                    // 折叠后图标填实，直观区分「展开 / 已隐藏」两种状态
                    Image(systemName: columnVisibility == .detailOnly ? "sidebar.left" : "sidebar.left.fill")
                }
                .help("显示 / 隐藏侧栏")
            }
            ToolbarItemGroup {
                Menu {
                    Button("CSV（表格 / 通用）") { export(format: .csv) }
                    Button("Anki TSV（导入卡片）") { export(format: .anki) }
                } label: {
                    Label("导出", systemImage: "square.and.arrow.up")
                }
                .disabled(listing.visible.isEmpty)
                .help("按当前筛选导出，所见即所得")

                Button(role: .destructive) {
                    pendingClear = true
                } label: {
                    Label("清空", systemImage: "trash")
                }
                .disabled(entries.isEmpty)
                .help("清空全部历史记录（需确认）")
            }
        }
    }

    /// ⌘F 只在历史页生效，热力图页不承接无关的搜索快捷键；⌘1 / ⌘2 两个页面通用
    @ViewBuilder
    private var pageShortcutCatcher: some View {
        ZStack {
            if page == .history { shortcutCatcher }
            pageShortcutButton(.history, key: "1")
            pageShortcutButton(.heatmap, key: "2")
        }
    }

    /// ⌘F 聚焦搜索框（隐藏按钮承接快捷键）
    private var shortcutCatcher: some View {
        Button("") { searchFocused = true }
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    /// ⌘1 / ⌘2 切换页面（隐藏按钮承接快捷键）
    private func pageShortcutButton(_ target: Page, key: Character) -> some View {
        Button("") { page = target }
            .keyboardShortcut(KeyEquivalent(key), modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }

    // MARK: - 筛选与数据

    /// 当前筛选条件（关键词取防抖后的值，输入过程中不逐键重算）
    private var filter: HistoryFilter {
        HistoryFilter(query: appliedQuery, source: sourceFilter)
    }

    private var hasActiveFilters: Bool { filter.isActive || favoritesOnly }

    /// 底部文案里「追问已归入词条」的说明：没有追问时为空串，不打扰原有文案
    private var threadCountSuffix: String {
        guard listing.threads.count != entries.count else { return "" }
        return " · \(listing.threads.count) 个词条"
    }

    /// 当前选中线程（id 索引 O(1) 查找；一个词条行对应词条 + 全部追问）
    private var selectedThread: HistoryListing.Thread? {
        guard let selection else { return nil }
        return listing.threadsByID[selection]
    }

    /// 重算一次性派生结果（数据 / 筛选 / 收藏开关变化时调用）
    private func rebuildListing() {
        listing = HistoryListing(entries: entries, filter: filter, favoritesOnly: favoritesOnly)
        highlightKeywords = HistoryHighlight.keywords(from: appliedQuery)
    }

    /// 搜索防抖：停顿 150ms 后才应用关键词；清空 / 重置走立即路径不受此限
    private func scheduleQuery(_ newValue: String) {
        queryDebounce?.cancel()
        queryDebounce = Task {
            try? await Task.sleep(nanoseconds: UInt64(CTKDuration.searchDebounce * 1_000_000_000))
            guard !Task.isCancelled else { return }
            appliedQuery = newValue
        }
    }

    /// 立即清空搜索（取消在途防抖，不等停顿）
    private func clearQuery() {
        queryDebounce?.cancel()
        query = ""
        appliedQuery = ""
    }

    /// 从 HistoryStore 重新拉取，并尽量保留当前选中项
    private func reload() {
        entries = HistoryStore.shared.entries
        loadWarning = HistoryStore.shared.loadWarning
        blockedReason = {
            if case .blocked(let reason) = HistoryStore.shared.state { return reason }
            return nil
        }()
        isPreparingHistory = HistoryStore.shared.state == .loading
        rebuildListing()
        reconcileSelection()
    }

    /// 筛选变化后，若选中项不在结果里则自动落到首条，避免详情与列表脱节
    private func reconcileSelection() {
        guard let selection, listing.threads.contains(where: { $0.id == selection }) else {
            self.selection = listing.threads.first?.id
            return
        }
    }

    /// 清除关键词与来源筛选（关键词立即生效，不走防抖）
    private func resetFilter() {
        clearQuery()
        sourceFilter = .all
        favoritesOnly = false
    }

    // MARK: - 行为

    /// 从热力图日清单回到完整详情：用未筛选列表恢复词条与追问的线程归属，
    /// 再写入手动 selection，避免引入第二套选中机制或让追问定位成孤儿记录。
    private func openFromHeatmap(_ entry: HistoryEntry) {
        resetFilter()
        let allListing = HistoryListing(entries: entries, filter: HistoryFilter(), favoritesOnly: false)
        guard let thread = allListing.thread(containing: entry.id) else {
            showNotice("未找到对应的历史记录", isError: true)
            return
        }
        listing = allListing
        highlightKeywords = []
        selection = thread.id
        if let section = allListing.sections.first(where: { section in
            section.threads.contains(where: { $0.id == thread.id })
        }) {
            collapsedDays.remove(section.id)
        }
        columnVisibility = .all
        page = .history
        DispatchQueue.main.async { listProxy?.scrollTo(thread.id, anchor: .center) }
    }

    /// 导出格式：CSV 通用 / Anki TSV 可直接导入 Anki。
    /// 文件名 / 扩展名 / MIME 集中在枚举上，保存面板与写文件只问枚举，不再散落三元判断。
    private enum ExportFormat {
        case csv, anki

        /// 保存面板默认文件名（带扩展名，与旧行为一致）
        var defaultFileName: String {
            "\(baseName).\(fileExtension)"
        }

        /// 不含扩展名的文件名主体
        private var baseName: String {
            switch self {
            case .csv: return "clicktoknow-history"
            case .anki: return "clicktoknow-anki"
            }
        }

        /// 文件扩展名
        var fileExtension: String {
            switch self {
            case .csv: return "csv"
            case .anki: return "txt"
            }
        }

        /// 保存面板允许的类型（UTType 按扩展名反查，系统自动追加扩展名）
        var contentType: UTType {
            UTType(filenameExtension: fileExtension) ?? .plainText
        }

        /// 按当前筛选结果生成导出文本（HistoryStore.shared 在主线程，显式标注隔离）
        @MainActor
        func exportText(_ entries: [HistoryEntry]) -> String {
            switch self {
            case .csv: return HistoryStore.shared.exportCSV(entries)
            case .anki: return HistoryStore.shared.exportAnkiTSV(entries)
            }
        }
    }

    /// 弹保存面板导出当前筛选结果（结果经底部提示反馈）
    private func export(format: ExportFormat) {
        let source = listing.visible
        guard !source.isEmpty else { return }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = format.defaultFileName
        panel.allowedContentTypes = [format.contentType]
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let text = format.exportText(source)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            showNotice("已导出 \(source.count) 条")
        } catch {
            showNotice("导出失败：\(error.localizedDescription)", isError: true)
        }
    }

    /// 删除一个词条：挂在该词条下的追问由 HistoryStore 级联删除，列表经变更通知自动刷新
    private func delete(_ thread: HistoryListing.Thread) {
        HistoryStore.shared.remove(id: thread.id)
        let suffix = thread.hasRounds ? "及 \(thread.rounds.count) 轮追问" : ""
        let title = thread.hasLongTitle ? thread.compactTitle : thread.title
        showNotice("已删除「\(title)」\(suffix)")
    }

    /// 删除单轮追问（词条本身保留）
    private func delete(_ round: HistoryEntry) {
        HistoryStore.shared.remove(id: round.id)
        showNotice("已删除一轮追问")
    }

    /// 收藏 / 取消收藏整个词条对话：已收藏（词条或任一轮追问）时全部取消，
    /// 否则收藏词条本身；词条被裁剪时落到第一条追问
    private func toggleFavorite(_ thread: HistoryListing.Thread) {
        if thread.isFavorite {
            for entry in thread.entries where entry.isFavorite {
                HistoryStore.shared.toggleFavorite(id: entry.id)
            }
        } else if let target = thread.favoriteTarget {
            HistoryStore.shared.toggleFavorite(id: target.id)
        }
    }

    /// 清空全部（已二次确认）
    private func clearAll() {
        let count = entries.count
        HistoryStore.shared.removeAll()
        selection = nil
        showNotice("已清空 \(count) 条记录")
    }

    /// 复制释义正文到剪贴板
    private func copy(_ entry: HistoryEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(entry.content, forType: .string)
        showNotice("已复制释义")
    }

    /// 复制单轮追问的回答（去掉归组用的「针对」标记）
    private func copyAnswer(_ round: HistoryEntry) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(FollowUpPrompt.historyAnswer(in: round.content), forType: .string)
        showNotice("已复制回答")
    }

    /// 底部短提示，3 秒后自动消失
    private func showNotice(_ text: String, isError: Bool = false) {
        notice = text
        noticeIsError = isError
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(CTKDuration.notice * 1_000_000_000))
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    // MARK: - 展示辅助

    /// 历史窗口内部页面；分段切换不改变原菜单与 ⌘Y 入口
    private enum Page: String, CaseIterable, Identifiable {
        case history
        case heatmap

        var id: String { rawValue }
        var title: String {
            switch self {
            case .history: return "历史记录"
            case .heatmap: return "学习热力图"
            }
        }

        /// 分段控件上的图标
        var icon: String {
            switch self {
            case .history: return "clock.arrow.circlepath"
            case .heatmap: return "calendar"
            }
        }
    }

    /// 来源在界面上的三要素：图标 / 文案 / 颜色一次算出，
    /// 同一条目在行与详情里只推导一次，徽标与胶囊共享同一份结果（避免 `sourceColor` 一行调两遍）
    private struct SourcePresentation {
        let icon: String
        let label: String
        let color: Color
    }

    /// 来源展示三要素：大模型紫 sparkles + 模型名，系统词典青 book + 固定文案
    private static func presentation(of entry: HistoryEntry) -> SourcePresentation {
        let isLLM = entry.source == Interpretation.Source.llm.rawValue
        if !isLLM {
            return SourcePresentation(icon: "character.book.closed", label: "系统词典", color: .teal)
        }
        let model = entry.model.flatMap { $0.isEmpty ? nil : $0 }
        return SourcePresentation(
            icon: "sparkles",
            label: model.map { "大模型 · \($0)" } ?? "大模型",
            color: .purple
        )
    }
}

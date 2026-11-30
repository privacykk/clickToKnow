import AppKit
import SwiftUI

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
    /// 侧栏悬停行：轻量高亮反馈，选中态仍交给 List 原生渲染
    @State private var hoveredID: HistoryEntry.ID?
    /// 已折叠的日期分组（自管折叠态：原生 Section 在 sidebar 下折叠态不可控）
    @State private var collapsedDays: Set<Date> = []
    /// 悬停中的分组标题：驱动色带提亮与小手光标
    @State private var hoveredHeader: Date?
    /// 侧栏显隐自管：不依赖原生开关的隐式状态，折叠后工具栏按钮保证能再展开
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        splitView
            .frame(minWidth: 760, minHeight: 480)
            .toolbar { toolbarContent }
            .confirmationDialog("清空全部历史记录？", isPresented: $pendingClear) {
                Button("清空 \(entries.count) 条记录", role: .destructive) { clearAll() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除后无法恢复；已经导出的文件不受影响。")
            }
            .background(shortcutCatcher)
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

    // MARK: - 左侧列表

    /// 侧栏：搜索框 + 来源胶囊 + 分组列表 + 底部计数
    private var sidebar: some View {
        VStack(spacing: 0) {
            if let blockedReason {
                blockedBanner(blockedReason)
            } else if let loadWarning {
                warningBanner(loadWarning)
            }
            VStack(spacing: 8) {
                searchField
                filterBar
            }
            .padding(.horizontal, 12)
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
                    emptySidebar
                }
            } else {
                entryList
            }

            footer
        }
    }

    /// 顶部告警横幅：只在启动加载出问题时出现（如原文件损坏已备份），不占常驻空间
    private func warningBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button {
                loadWarning = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
            }
            .buttonStyle(.plain)
            .help("已知悉，隐藏提示")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }

    /// 历史库不可用时的处理面板：说明原因，并给出「重试 / 从空历史开始」入口。
    /// 后台准备期间（首次升级导入）单独显示 preparingHistory，不误报成空历史。
    private func blockedBanner(_ reason: HistoryBlockReason) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("历史记录暂不可用", systemImage: "exclamationmark.triangle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
            Text(reason.message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("重试") { HistoryStore.shared.retryPreparation() }
                    .controlSize(.small)
                    .disabled(isPreparingHistory)
                if case .corruptLegacyJSON = reason {
                    Button("从空历史开始…", role: .destructive) { confirmsStartEmpty = true }
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.12))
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
        VStack(spacing: 8) {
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
                .font(.system(size: 12))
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
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("清空搜索")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    searchFocused ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.08),
                    lineWidth: searchFocused ? 1.5 : 1
                )
        )
        .animation(.easeInOut(duration: 0.15), value: searchFocused)
    }

    /// 来源胶囊筛选条：来源三档 + 收藏星标开关，右侧一键重置
    private var filterBar: some View {
        HStack(spacing: 6) {
            ForEach(HistoryFilter.Source.allCases) { source in
                filterChip(source)
            }
            favoriteChip
            Spacer(minLength: 0)
            if hasActiveFilters {
                Button {
                    resetFilter()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("清除关键词、来源与收藏筛选")
            }
        }
    }

    /// 单个来源胶囊：选中态用强调色浅底 + 细描边突出，未选中也有浅底保持胶囊形态
    private func filterChip(_ source: HistoryFilter.Source) -> some View {
        let isActive = sourceFilter == source
        return Button {
            sourceFilter = source
        } label: {
            Text(source.title)
                .font(.caption)
                .fontWeight(isActive ? .semibold : .regular)
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(
                    isActive ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.04),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(isActive ? Color.accentColor.opacity(0.35) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    /// 收藏开关胶囊：星标点亮表示「仅显示收藏」，比整行 Toggle 更省侧栏高度
    private var favoriteChip: some View {
        Button {
            favoritesOnly.toggle()
        } label: {
            Image(systemName: favoritesOnly ? "star.fill" : "star")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(favoritesOnly ? Color.yellow : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    favoritesOnly ? Color.yellow.opacity(0.18) : Color.primary.opacity(0.04),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .help("仅显示收藏")
        .accessibilityLabel("仅显示收藏")
    }

    /// 按天分组后的列表（新 → 旧）。
    /// 不用原生 Section：sidebar 样式下它是折叠态不可控的灰底整高行（实测事故）。
    /// 改平铺行 + 自管 collapsedDays：默认全展开、点击日期色带折叠/展开该组。
    ///
    /// 选中也不走 List(selection:)：无 tag 的标题行会以隐式索引参与原生选中映射，
    /// 与有 tag 的条目行混排时点击位置与实际选中 id 错位（左侧高亮与右侧详情脱节，实测事故）。
    /// 改行内 onTapGesture 手动写 selection + 自绘选中底，映射恒等、任何系统版本行为一致。
    private var entryList: some View {
        List {
            ForEach(listing.sections) { section in
                groupHeader(section)
                if !collapsedDays.contains(section.id) {
                    ForEach(section.entries) { entry in
                        row(entry)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onMoveCommand { direction in moveSelection(direction) }
        .onDeleteCommand {
            guard let entry = selectedEntry else { return }
            delete(entry)
        }
    }

    /// 方向键在「展开中的条目」里上下移动选中项（折叠组内的行不可见，不参与导航）
    private func moveSelection(_ direction: MoveCommandDirection) {
        let rows = listing.expandedEntries(collapsedDays: collapsedDays)
        guard !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == selection } ?? -1
        let next: Int
        switch direction {
        case .up: next = max(0, current - 1)
        case .down: next = min(rows.count - 1, current + 1)
        default: return
        }
        selection = rows[next].id
    }

    /// 分组标题行：每个日期一个色相的圆角色带（字号/高度加大），箭头常显指示折叠态，
    /// 悬停提亮 + 小手光标，点击折叠/展开。无 tag 不参与选中；不透明底色遮掉原生行高亮。
    private func groupHeader(_ section: HistoryListing.DaySection) -> some View {
        let collapsed = collapsedDays.contains(section.id)
        let hue = dayHue(section.id)
        let hovered = hoveredHeader == section.id
        return HStack(spacing: 7) {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(hue)
                .rotationEffect(.degrees(collapsed ? -90 : 0))
            Text(section.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Spacer(minLength: 6)
            Text("\(section.entries.count)")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(hue)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(hue.opacity(0.18), in: Capsule())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            ZStack {
                // 不透明底：遮住 sidebar 原生悬停/选中高亮，色带观感才干净
                RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor))
                RoundedRectangle(cornerRadius: 8).fill(hue.opacity(hovered ? 0.26 : 0.15))
            }
        )
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(hue.opacity(0.3)))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 3, trailing: 8))
        .listRowBackground(Color.clear)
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
        .accessibilityLabel("\(section.title)，\(section.entries.count) 条，\(collapsed ? "已折叠" : "已展开")")
    }

    /// 日期色相：按天序数在色环上取色——相邻日期色相不同，同一天永远同色
    private func dayHue(_ day: Date) -> Color {
        let palette: [Color] = [.purple, .teal, .orange, .pink, .indigo, .green, .cyan, .brown]
        let ordinal = Int(day.timeIntervalSince1970 / 86_400)
        return palette[((ordinal % palette.count) + palette.count) % palette.count]
    }

    /// 单行：来源徽标 + 词条/时间、来源与模型、释义首行预览；悬停轻量高亮
    private func row(_ entry: HistoryEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            sourceBadge(entry)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(entry.term)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if entry.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .accessibilityLabel("已收藏")
                            .foregroundStyle(Color.yellow)
                    }
                    Spacer(minLength: 6)
                    Text(entry.date.formatted(date: .omitted, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Text(sourceLabel(entry))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                let preview = listing.previews[entry.id] ?? ""
                if !preview.isEmpty {
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(
                    selection == entry.id
                        ? Color.accentColor.opacity(0.18)
                        : Color.primary.opacity(hoveredID == entry.id ? 0.05 : 0)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            selection = entry.id
        }
        .onHover { inside in
            // 离开只清自己的悬停态，避免快速划过时把新行的悬停误清掉
            if inside {
                hoveredID = entry.id
            } else if hoveredID == entry.id {
                hoveredID = nil
            }
        }
        .contextMenu {
            Button("复制释义") { copy(entry) }
            Button(entry.isFavorite ? "取消收藏" : "收藏") { HistoryStore.shared.toggleFavorite(id: entry.id) }
            Divider()
            Button("删除", role: .destructive) { delete(entry) }
        }
    }

    /// 来源徽标：图标落在来源色浅底圆角块里，列表扫读时一眼区分大模型 / 词典
    private func sourceBadge(_ entry: HistoryEntry) -> some View {
        Image(systemName: sourceIcon(entry))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(sourceColor(entry))
            .frame(width: 22, height: 22)
            .background(sourceColor(entry).opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
    }

    /// 无记录 / 无匹配时的侧栏空态
    private var emptySidebar: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: hasActiveFilters ? "line.3.horizontal.decrease.circle" : "clock.arrow.circlepath")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
                .frame(width: 56, height: 56)
                .background(Color.primary.opacity(0.05), in: Circle())
            Text(hasActiveFilters ? "没有匹配的记录" : "还没有查询记录")
                .font(.callout)
                .foregroundStyle(.secondary)
            if hasActiveFilters {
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

    /// 底部状态栏：总数 / 筛选计数 + 操作反馈（带结果图标，成功/失败一眼可辨）
    private var footer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                Text(summaryText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let notice {
                    HStack(spacing: 3) {
                        Image(systemName: noticeIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 10))
                        Text(notice)
                            .font(.caption2)
                    }
                    .foregroundStyle(noticeIsError ? Color.red : Color.green)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .animation(.easeInOut(duration: 0.2), value: notice)
        }
    }

    // MARK: - 右侧详情

    /// 详情区：有选中条目展示全文，否则给出引导
    @ViewBuilder
    private var detail: some View {
        if let entry = selectedEntry {
            detailView(entry)
        } else {
            placeholder
        }
    }

    /// 详情正文：标题行（词条 + 收藏 + 操作）+ 元信息胶囊 + 卡片化 Markdown 内容
    private func detailView(_ entry: HistoryEntry) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(entry.term)
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .textSelection(.enabled)
                        Button {
                            HistoryStore.shared.toggleFavorite(id: entry.id)
                        } label: {
                            Image(systemName: entry.isFavorite ? "star.fill" : "star")
                                .font(.system(size: 15))
                                .foregroundStyle(entry.isFavorite ? Color.yellow : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(entry.isFavorite ? "取消收藏" : "收藏")
                        Spacer(minLength: 12)
                        Button {
                            copy(entry)
                        } label: {
                            Label("复制", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .help("复制释义正文")
                        Button(role: .destructive) {
                            delete(entry)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .help("删除这条记录")
                    }

                    HStack(spacing: 8) {
                        metaChip(
                            systemImage: sourceIcon(entry),
                            text: sourceLabel(entry),
                            color: sourceColor(entry)
                        )
                        metaChip(
                            systemImage: "clock",
                            text: entry.date.formatted(date: .abbreviated, time: .shortened),
                            color: .secondary
                        )
                    }
                }

                // 释义正文落在浅色卡片里，与窗口底色拉开层次，长文阅读更聚焦
                MarkdownText(markdown: entry.content)
                    .padding(18)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.primary.opacity(0.07))
                    )
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// 元信息胶囊（来源 / 时间）：浅底 + 同色细描边
    private func metaChip(systemImage: String, text: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 9, weight: .semibold))
            Text(text)
                .font(.caption)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.12), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.22)))
    }

    /// 未选中条目时的占位页
    private var placeholder: some View {
        VStack(spacing: 12) {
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
        ToolbarItem(placement: .navigation) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
                }
            } label: {
                Image(systemName: "sidebar.left")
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

    /// ⌘F 聚焦搜索框（隐藏按钮承接快捷键）
    private var shortcutCatcher: some View {
        Button("") { searchFocused = true }
            .keyboardShortcut("f", modifiers: .command)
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

    /// 当前选中条目（id 索引 O(1) 查找；在全量里找，避免筛选瞬间详情闪烁）
    private var selectedEntry: HistoryEntry? {
        guard let selection else { return nil }
        return listing.entriesByID[selection]
    }

    /// 底部计数：无筛选时只显示总数
    private var summaryText: String {
        hasActiveFilters
            ? "共 \(entries.count) 条 · 筛选后 \(listing.visible.count) 条"
            : "共 \(entries.count) 条记录"
    }

    /// 重算一次性派生结果（数据 / 筛选 / 收藏开关变化时调用）
    private func rebuildListing() {
        listing = HistoryListing(entries: entries, filter: filter, favoritesOnly: favoritesOnly)
    }

    /// 搜索防抖：停顿 150ms 后才应用关键词；清空 / 重置走立即路径不受此限
    private func scheduleQuery(_ newValue: String) {
        queryDebounce?.cancel()
        queryDebounce = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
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
        if let selection, listing.visible.contains(where: { $0.id == selection }) {
            return
        }
        selection = listing.visible.first?.id
    }

    /// 筛选变化后，若选中项不在结果里则自动落到首条，避免详情与列表脱节
    private func reconcileSelection() {
        guard let selection, listing.visible.contains(where: { $0.id == selection }) else {
            self.selection = listing.visible.first?.id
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

    /// 导出格式：CSV 通用 / Anki TSV 可直接导入 Anki
    private enum ExportFormat {
        case csv, anki

        /// 保存面板默认文件名
        var fileName: String {
            switch self {
            case .csv: return "clicktoknow-history.csv"
            case .anki: return "clicktoknow-anki.txt"
            }
        }
    }

    /// 弹保存面板导出当前筛选结果（结果经底部提示反馈）
    private func export(format: ExportFormat) {
        let source = listing.visible
        guard !source.isEmpty else { return }

        let panel = NSSavePanel()
        panel.nameFieldStringValue = format.fileName
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let text = format == .csv
            ? HistoryStore.shared.exportCSV(source)
            : HistoryStore.shared.exportAnkiTSV(source)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            showNotice("已导出 \(source.count) 条")
        } catch {
            showNotice("导出失败：\(error.localizedDescription)", isError: true)
        }
    }

    /// 删除单条（列表会经变更通知自动刷新，选中项顺延到首条）
    private func delete(_ entry: HistoryEntry) {
        HistoryStore.shared.remove(id: entry.id)
        showNotice("已删除「\(entry.term)」")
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

    /// 底部短提示，3 秒后自动消失
    private func showNotice(_ text: String, isError: Bool = false) {
        notice = text
        noticeIsError = isError
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    // MARK: - 展示辅助

    /// 是否大模型来源
    private func isLLM(_ entry: HistoryEntry) -> Bool {
        entry.source == Interpretation.Source.llm.rawValue
    }

    private func sourceIcon(_ entry: HistoryEntry) -> String {
        isLLM(entry) ? "sparkles" : "character.book.closed"
    }

    /// 来源文案：大模型附带模型名，系统词典固定文案
    private func sourceLabel(_ entry: HistoryEntry) -> String {
        guard isLLM(entry) else { return "系统词典" }
        guard let model = entry.model, !model.isEmpty else { return "大模型" }
        return "大模型 · \(model)"
    }

    /// 来源色：大模型紫 / 系统词典青，侧栏徽标与详情胶囊共用同一口径
    private func sourceColor(_ entry: HistoryEntry) -> Color {
        isLLM(entry) ? .purple : .teal
    }
}

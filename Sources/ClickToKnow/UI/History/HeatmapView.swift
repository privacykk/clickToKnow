import AppKit
import SwiftUI

/// 年度学习热力图：只消费 HistoryView 传入的历史镜像，不直接订阅 Store 或读取数据库。
@MainActor
struct HeatmapView: View {
    private static let cellSize: CGFloat = 12
    private static let cellSpacing: CGFloat = 3
    private static let weekdayLabels = ["一", "二", "三", "四", "五", "六", "日"]
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 EEEE"
        return formatter
    }()

    let entries: [HistoryEntry]
    let loadWarning: String?
    let blockedReason: HistoryBlockReason?
    let isPreparing: Bool
    let onOpenEntry: (HistoryEntry) -> Void
    let onRetry: () -> Void

    @State private var selectedYear: Int
    @State private var selectedDate: Date?
    @State private var activity: HistoryActivity

    init(
        entries: [HistoryEntry],
        loadWarning: String?,
        blockedReason: HistoryBlockReason?,
        isPreparing: Bool,
        onOpenEntry: @escaping (HistoryEntry) -> Void,
        onRetry: @escaping () -> Void
    ) {
        self.entries = entries
        self.loadWarning = loadWarning
        self.blockedReason = blockedReason
        self.isPreparing = isPreparing
        self.onOpenEntry = onOpenEntry
        self.onRetry = onRetry
        let initial = HistoryActivity(entries: entries, calendar: HistoryActivity.productionCalendar())
        _selectedYear = State(initialValue: initial.year)
        _selectedDate = State(initialValue: initial.defaultSelectedDate)
        _activity = State(initialValue: initial)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CTKSpacing.xl) {
                header
                if blockedReason == nil, let loadWarning {
                    warningBanner(loadWarning)
                }

                if let blockedReason {
                    blockedBanner(blockedReason)
                } else if isPreparing {
                    preparing
                } else if entries.isEmpty {
                    emptyState
                } else {
                    summaryCards
                    heatmapCard
                    dayDetail
                }
            }
            .padding(CTKSpacing.xxl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { rebuildActivity(preserveSelection: true) }
        .onChange(of: entries) { _ in rebuildActivity(preserveSelection: true) }
        .onChange(of: selectedYear) { _ in rebuildActivity(preserveSelection: false) }
    }

    /// 标题与年份导航：数据边界由模型统一收敛，按钮只表达可行的前后一年
    private var header: some View {
        HStack(alignment: .center, spacing: CTKSpacing.xl) {
            VStack(alignment: .leading, spacing: CTKSpacing.s) {
                Label("学习热力图", systemImage: "calendar")
                    .font(.title2.bold())
                Text("统计基于当前保留的 \(entries.count) 条历史记录；自动清理会影响早期数据，停止记录历史后不会产生新数据。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: CTKSpacing.l)
            if !entries.isEmpty, blockedReason == nil, !isPreparing {
                HStack(spacing: CTKSpacing.m) {
                    Button {
                        selectedYear -= 1
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                    .disabled(selectedYear <= activity.minimumYear)
                    .help("上一年")

                    Text("\(selectedYear) 年")
                        .font(.headline.monospacedDigit())
                        .frame(minWidth: 72)

                    Button {
                        selectedYear += 1
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(selectedYear >= activity.maximumYear)
                    .help("下一年")
                }
                .controlSize(.small)
            }
        }
    }

    private var summaryCards: some View {
        HStack(spacing: CTKSpacing.l) {
            summaryCard(title: "学习活动", value: activity.summary.totalCount, unit: "次", icon: "checkmark.circle")
            summaryCard(title: "活跃天数", value: activity.summary.activeDays, unit: "天", icon: "calendar.circle")
            summaryCard(title: "最长连续", value: activity.summary.longestStreak, unit: "天", icon: "flame")
            summaryCard(title: "单日最高", value: activity.summary.maximumDayCount, unit: "次", icon: "chart.bar.fill")
        }
    }

    private func summaryCard(title: String, value: Int, unit: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: CTKSpacing.m) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: CTKSpacing.s) {
                Text("\(value)")
                    .font(.system(size: 24, weight: .semibold).monospacedDigit())
                Text(unit)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(CTKSpacing.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: CTKRadius.card))
        .overlay(
            RoundedRectangle(cornerRadius: CTKRadius.card)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45))
        )
    }

    /// 图表卡片：周列固定七行，月份标签按同一周列步长定位，避免文字测量造成网格漂移
    private var heatmapCard: some View {
        VStack(alignment: .leading, spacing: CTKSpacing.l) {
            HStack(alignment: .top, spacing: CTKSpacing.m) {
                weekdayColumn
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: CTKSpacing.s) {
                            monthRow
                            LazyHStack(spacing: Self.cellSpacing) {
                                ForEach(activity.weeks) { week in
                                    VStack(spacing: Self.cellSpacing) {
                                        ForEach(0..<7, id: \.self) { index in
                                            dayCell(week.days[index])
                                        }
                                    }
                                    .id(week.id)
                                }
                            }
                        }
                        .padding(.bottom, CTKSpacing.s)
                    }
                    .frame(height: 142)
                    .onAppear { scrollToRecent(proxy) }
                    .onChange(of: selectedYear) { _ in scrollToRecent(proxy) }
                }
            }

            HStack(spacing: CTKSpacing.s) {
                Spacer()
                Text("少")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                ForEach(HistoryActivity.Level.allCases, id: \.self) { level in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(color(for: level))
                        .frame(width: Self.cellSize, height: Self.cellSize)
                }
                Text("多")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(CTKSpacing.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: CTKRadius.card))
        .overlay(
            RoundedRectangle(cornerRadius: CTKRadius.card)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45))
        )
    }

    private var weekdayColumn: some View {
        VStack(spacing: Self.cellSpacing) {
            ForEach(Self.weekdayLabels, id: \.self) { label in
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: Self.cellSize)
            }
        }
        .padding(.top, 18)
    }

    private var monthRow: some View {
        ZStack(alignment: .leading) {
            ForEach(activity.monthLabels) { label in
                Text(label.title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .offset(x: CGFloat(label.weekIndex) * (Self.cellSize + Self.cellSpacing))
            }
        }
        .frame(width: gridWidth, height: 14, alignment: .leading)
        .accessibilityHidden(true)
    }

    private var gridWidth: CGFloat {
        let count = activity.weeks.count
        return CGFloat(count) * Self.cellSize + CGFloat(max(count - 1, 0)) * Self.cellSpacing
    }

    @ViewBuilder
    private func dayCell(_ day: HistoryActivity.Day?) -> some View {
        if let day, !day.isFuture {
            Button {
                selectedDate = day.date
            } label: {
                RoundedRectangle(cornerRadius: 2)
                    .fill(color(for: day.level))
                    .overlay(
                        RoundedRectangle(cornerRadius: 2)
                            .strokeBorder(
                                selectedDate == day.date ? Color.accentColor : Color.clear,
                                lineWidth: 2
                            )
                    )
            }
            .buttonStyle(.plain)
            .frame(width: Self.cellSize, height: Self.cellSize)
            .help("\(Self.dayFormatter.string(from: day.date))：\(day.count) 次学习")
            .accessibilityLabel("\(Self.dayFormatter.string(from: day.date))，\(day.count) 次学习")
            .accessibilityAddTraits(selectedDate == day.date ? .isSelected : [])
        } else {
            RoundedRectangle(cornerRadius: 2)
                .fill(day?.isFuture == true ? Color.primary.opacity(0.025) : Color.clear)
                .frame(width: Self.cellSize, height: Self.cellSize)
                .accessibilityHidden(true)
        }
    }

    private func color(for level: HistoryActivity.Level) -> Color {
        switch level {
        case .zero: return Color.primary.opacity(0.07)
        case .low: return Color.accentColor.opacity(0.22)
        case .medium: return Color.accentColor.opacity(0.42)
        case .high: return Color.accentColor.opacity(0.68)
        case .highest: return Color.accentColor.opacity(0.95)
        }
    }

    /// 当日清单：每次 body 最多读取一个日期桶，不扫描全量历史
    private var dayDetail: some View {
        let records = selectedDate.map { activity.entries(on: $0) } ?? []
        return VStack(alignment: .leading, spacing: CTKSpacing.l) {
            HStack(spacing: CTKSpacing.m) {
                Label("当日记录", systemImage: "list.bullet")
                    .font(.headline)
                if let selectedDate {
                    Text(Self.dayFormatter.string(from: selectedDate))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if selectedDate != nil {
                    Text("\(records.count) 次学习")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if selectedDate == nil {
                detailPlaceholder(activity.summary.totalCount == 0 ? "这一年还没有学习记录。" : "选择一个日期查看学习记录。")
            } else if records.isEmpty {
                detailPlaceholder("这一天没有学习记录，选择其他有颜色的日期看看。")
            } else {
                LazyVStack(spacing: CTKSpacing.s) {
                    ForEach(records) { entry in
                        entryRow(entry)
                    }
                }
            }
        }
        .padding(CTKSpacing.xl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: CTKRadius.card))
        .overlay(
            RoundedRectangle(cornerRadius: CTKRadius.card)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45))
        )
    }

    private func entryRow(_ entry: HistoryEntry) -> some View {
        Button {
            onOpenEntry(entry)
        } label: {
            HStack(alignment: .top, spacing: CTKSpacing.l) {
                Text(entry.date.formatted(date: .omitted, time: .shortened))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading)
                VStack(alignment: .leading, spacing: CTKSpacing.xs) {
                    Text(HistoryListing.Thread.compactTitle(entry.term))
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(HistoryListing.previewText(previewContent(of: entry)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: CTKSpacing.m)
                Text(entry.source == Interpretation.Source.llm.rawValue ? "大模型" : "系统词典")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, CTKSpacing.xs)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, CTKSpacing.l)
            .padding(.vertical, CTKSpacing.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(CTKColor.hoverFill, in: RoundedRectangle(cornerRadius: CTKRadius.control))
        .help("在历史记录中查看完整内容")
        .accessibilityLabel("查看 \(HistoryListing.Thread.compactTitle(entry.term))，\(entry.date.formatted(date: .omitted, time: .shortened))")
    }

    /// 追问正文首行含归组标记，清单预览取真正的回答而不是“针对”标记
    private func previewContent(of entry: HistoryEntry) -> String {
        if entry.threadID != nil || FollowUpPrompt.historySubject(in: entry.content) != nil {
            return FollowUpPrompt.historyAnswer(in: entry.content)
        }
        return entry.content
    }

    private func detailPlaceholder(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .center)
    }

    private var preparing: some View {
        VStack(spacing: CTKSpacing.l) {
            ProgressView().controlSize(.small)
            Text("正在准备学习数据…")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 260)
    }

    private var emptyState: some View {
        VStack(spacing: CTKSpacing.l) {
            Image(systemName: "calendar.badge.plus")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
            Text("还没有学习数据")
                .font(.headline)
            Text("选中文字后按快捷键查询，保存下来的释义与追问会自动形成学习热力图。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
        .padding(.horizontal, CTKSpacing.xxl)
    }

    private func warningBanner(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption)
            .foregroundStyle(.orange)
            .padding(CTKSpacing.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CTKColor.warningBackground, in: RoundedRectangle(cornerRadius: CTKRadius.control))
    }

    private func blockedBanner(_ reason: HistoryBlockReason) -> some View {
        VStack(alignment: .leading, spacing: CTKSpacing.m) {
            Label("历史记录暂不可用", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(reason.message)
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("重新加载", action: onRetry)
                .neutralActionStyle()
                .controlSize(.small)
        }
        .padding(CTKSpacing.xl)
        .frame(maxWidth: .infinity, minHeight: 220, alignment: .topLeading)
        .background(CTKColor.warningBackground, in: RoundedRectangle(cornerRadius: CTKRadius.card))
    }

    /// 年份或记录变化时只重建一次派生结果；仍有效的手动选中日不因流式新增记录被抢走
    private func rebuildActivity(preserveSelection: Bool) {
        let revised = HistoryActivity(
            entries: entries,
            year: selectedYear,
            calendar: HistoryActivity.productionCalendar()
        )
        activity = revised
        selectedYear = revised.year

        if preserveSelection, let selectedDate {
            let normalized = revised.normalized(selectedDate)
            self.selectedDate = revised.days.contains(where: { $0.date == normalized && !$0.isFuture })
                ? normalized
                : revised.defaultSelectedDate
        } else {
            selectedDate = revised.defaultSelectedDate
        }
    }

    /// 当前年滚到今天所在周；往年滚到最近活跃周。异步等布局完成再定位，避免首屏仍停在年初
    private func scrollToRecent(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            let targetDate = selectedDate ?? activity.defaultSelectedDate
            let targetWeek = activity.weeks.first { week in
                week.days.contains { day in
                    guard let day, let targetDate else { return false }
                    return day.date == targetDate
                }
            }
            guard let target = targetWeek?.id ?? activity.weeks.last?.id else { return }
            proxy.scrollTo(target, anchor: .trailing)
        }
    }
}

import Foundation

/// 历史列表的一次性派生结果：筛选、按日分组、行预览与 id 索引在数据/筛选变化时算一次，
/// 视图 body 只读结果。
///
/// 存在的理由：此前 `visibleEntries` / `sections` / `previewText` 都是计算属性，
/// 一次 body 求值会被侧栏、工具栏、计数、分组多处反复触发——5,000 条规模下
/// 每次渲染要做多遍全量小写化扫描与逐行字符串替换，逐键搜索时尤为明显。
/// 纯值类型、不依赖 SwiftUI，便于单测。
struct HistoryListing {
    /// 按日分组（新 → 旧，分组标题为 今天 / 昨天 / 具体日期）
    struct DaySection: Identifiable {
        let id: Date
        let title: String
        let entries: [HistoryEntry]
    }

    /// 筛选后的记录（保持新 → 旧顺序）
    let visible: [HistoryEntry]
    /// 侧栏分组
    let sections: [DaySection]
    /// 行预览（去 Markdown 记号后的首行非空内容），按条目 id 索引
    let previews: [HistoryEntry.ID: String]
    /// 全量记录的 id 索引：选中项详情 O(1) 查找，不再逐条线性扫
    let entriesByID: [HistoryEntry.ID: HistoryEntry]

    /// - Parameters:
    ///   - now: 「今天 / 昨天」的判定基准（单测注入固定时间）
    init(
        entries: [HistoryEntry],
        filter: HistoryFilter,
        favoritesOnly: Bool,
        calendar: Calendar = .current,
        now: Date = Date()
    ) {
        let source = favoritesOnly ? entries.filter(\.isFavorite) : entries
        visible = filter.apply(to: source)
        entriesByID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var previews: [HistoryEntry.ID: String] = [:]
        for entry in visible {
            previews[entry.id] = Self.previewText(entry.content)
        }
        self.previews = previews

        // 按天分桶：entries 本身新 → 旧，首次出现的日期顺序即分组顺序
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)
        var order: [Date] = []
        var buckets: [Date: [HistoryEntry]] = [:]
        for entry in visible {
            let day = calendar.startOfDay(for: entry.date)
            if buckets[day] == nil { order.append(day) }
            buckets[day, default: []].append(entry)
        }
        sections = order.map { day in
            DaySection(
                id: day,
                title: Self.dayTitle(day, today: today, yesterday: yesterday, calendar: calendar),
                entries: buckets[day] ?? []
            )
        }
    }

    /// 空列表（视图初始态）
    static let empty = HistoryListing(entries: [], filter: HistoryFilter(), favoritesOnly: false)

    /// 展开中的条目（保持分组新 → 旧、组内顺序）：折叠组内的行不可见，
    /// 方向键导航只在可见行里移动，避免选中藏在折叠组里的条目。
    func expandedEntries(collapsedDays: Set<Date>) -> [HistoryEntry] {
        sections.flatMap { collapsedDays.contains($0.id) ? [] : $0.entries }
    }

    /// 列表预览：去掉 Markdown 记号后取第一行非空内容
    static func previewText(_ content: String) -> String {
        let cleaned = content
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "#", with: "")
        return cleaned
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
    }

    /// 分组标题（UX：越近越口语、越远越完整）：
    /// 今天 / 昨天；今年内「11月25日 · 周二」（星期帮助回忆「上周哪天」，省去年份冗余）；
    /// 跨年才带年份「2025年11月20日」，避免侧栏里每行都拖着一串年月日。
    private static func dayTitle(_ day: Date, today: Date, yesterday: Date?, calendar: Calendar) -> String {
        if day == today { return "今天" }
        if day == yesterday { return "昨天" }
        if calendar.component(.year, from: day) == calendar.component(.year, from: today) {
            let date = day.formatted(.dateTime.month().day())
            let weekday = day.formatted(.dateTime.weekday(.abbreviated))
            return "\(date) · \(weekday)"
        }
        return day.formatted(.dateTime.year().month().day())
    }
}
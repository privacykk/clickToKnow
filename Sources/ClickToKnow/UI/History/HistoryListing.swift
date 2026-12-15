import Foundation

/// 历史列表的一次性派生结果：筛选、按词条归组、按日分组、行预览与 id 索引在数据/筛选变化时算一次，
/// 视图 body 只读结果。
///
/// 存在的理由：此前 `visibleEntries` / `sections` / `previewText` 都是计算属性，
/// 一次 body 求值会被侧栏、工具栏、计数、分组多处反复触发——5,000 条规模下
/// 每次渲染要做多遍全量小写化扫描与逐行字符串替换，逐键搜索时尤为明显。
/// 纯值类型、不依赖 SwiftUI，便于单测。
///
/// 归组语义：一个词条（释义记录）+ 对它的全部追问 = 一个线程，列表只出词条行，
/// 追问收进该词条的详情里，不再各占一行散落成「问题列表」。追问在存储上仍是独立行，
/// 靠 `HistoryEntry.threadID` 挂到词条下；旧版本写下的追问没有该字段，
/// 按正文里的「_针对：…_」标记恢复归属（见 `legacyParent(of:roots:)`）。
struct HistoryListing {
    /// 一个词条与它的多轮追问
    struct Thread: Identifiable {
        /// 线程 id：有词条记录时即词条 id；词条被裁剪 / 删除后沿用追问挂靠的 id
        let id: HistoryEntry.ID
        /// 词条释义（线程根）。根记录被裁剪 / 删除后为 nil，追问仍按线程归组
        let root: HistoryEntry?
        /// 追问记录（旧 → 新）
        let rounds: [HistoryEntry]
        /// 线程标题：词条名；根缺失时从追问正文的「针对」标记恢复
        let title: String

        /// 根 + 追问（旧 → 新）：列表计数与详情渲染共用
        var entries: [HistoryEntry] { (root.map { [$0] } ?? []) + rounds }
        /// 最新活动时间：排序锚点、行内时间与日期分组都按它，追问落在新的一天就归到那一天
        var latestDate: Date { entries.last?.date ?? .distantPast }
        var hasRounds: Bool { !rounds.isEmpty }
        var isFavorite: Bool { entries.contains(where: \.isFavorite) }
        /// 行徽标与预览取词条本身；词条被裁剪后取第一条追问，行仍可读
        var primaryEntry: HistoryEntry? { root ?? rounds.first }
        /// 收藏按钮的作用对象：有词条时收藏词条，否则收藏第一条追问
        var favoriteTarget: HistoryEntry? { primaryEntry }

        /// 标题是否属于「长文本」：翻译长文 / 整段选中时，词条名本身就是一大段原文，
        /// 详情页不能再按标题字号整段渲染——否则上半屏被标题撑满，动作按钮与元信息被挤到中部。
        var hasLongTitle: Bool { Self.isLongTitle(title) }
        /// 长文本标题的首行预览（连续空白压成单空格，超过阈值截断加省略号）
        var compactTitle: String { Self.compactTitle(title) }

        /// 「长文本」字数阈值：单行超过 80 字、或含换行（段落 / 文章）都按长文本处理。
        /// 阈值取得比弹窗原文对照（30 字）宽：这里的目的是「别把整段话当标题」，
        /// 而不是「是否值得做上下对照」，几十字的标题仍属正常词条名。
        static let longTitleThreshold = 80

        static func isLongTitle(_ title: String) -> Bool {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            return trimmed.contains(where: \.isNewline) || trimmed.count > longTitleThreshold
        }

        static func compactTitle(_ title: String) -> String {
            let firstLine = title
                .split(whereSeparator: \.isNewline)
                .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                .map(String.init) ?? title
            let collapsed = firstLine
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            guard collapsed.count > longTitleThreshold else { return collapsed }
            return String(collapsed.prefix(longTitleThreshold)) + "…"
        }
    }

    /// 按日分组（新 → 旧，分组标题为 今天 / 昨天 / 具体日期）
    struct DaySection: Identifiable {
        let id: Date
        let title: String
        let threads: [Thread]
        /// 组内记录条数（含追问）：与「共 N 条记录」口径一致
        var recordCount: Int { threads.reduce(0) { $0 + $1.entries.count } }
    }

    /// 筛选后的可见记录（新 → 旧，含追问）：导出与「筛选后 N 条」计数用，保持逐条口径
    let visible: [HistoryEntry]
    /// 筛选后的线程（新 → 旧）
    let threads: [Thread]
    /// 侧栏分组
    let sections: [DaySection]
    /// 行预览（去 Markdown 记号后的首行非空内容），按条目 id 索引
    let previews: [HistoryEntry.ID: String]
    /// 全量记录的 id 索引：详情选中 O(1) 查找，不再逐条线性扫
    let entriesByID: [HistoryEntry.ID: HistoryEntry]
    /// 线程 id 索引（选中项 → 线程）
    let threadsByID: [HistoryEntry.ID: Thread]

    /// - Parameters:
    ///   - now: 「今天 / 昨天」的判定基准（单测注入固定时间）
    init(
        entries: [HistoryEntry],
        filter: HistoryFilter,
        favoritesOnly: Bool,
        calendar: Calendar = .current,
        now: Date = Date()
    ) {
        entriesByID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // 1. 归属：显式 threadID 优先；旧数据按正文标记 + 词条名恢复。
        //    按旧 → 新扫描，只允许挂到更早的词条上（追问一定发生在释义之后）
        var owner: [HistoryEntry.ID: HistoryEntry.ID] = [:]
        var roots: [(term: String, id: HistoryEntry.ID)] = []
        for entry in entries.reversed() {
            if let threadID = entry.threadID {
                owner[entry.id] = threadID
            } else if FollowUpPrompt.historySubject(in: entry.content) != nil {
                if let parent = Self.legacyParent(of: entry, roots: roots) {
                    owner[entry.id] = parent
                }
            } else {
                roots.append((entry.term, entry.id))
            }
        }

        // 2. 按线程聚合。entries 新 → 旧，追问先按新 → 旧收集，最后反转成对话顺序
        struct Builder {
            var root: HistoryEntry?
            var roundsNewestFirst: [HistoryEntry] = []
        }
        var builders: [HistoryEntry.ID: Builder] = [:]
        var firstSeen: [HistoryEntry.ID: Int] = [:]
        for (index, entry) in entries.enumerated() {
            let threadID = owner[entry.id] ?? entry.id
            if firstSeen[threadID] == nil { firstSeen[threadID] = index }
            if owner[entry.id] == nil {
                builders[threadID, default: Builder()].root = entry
            } else {
                builders[threadID, default: Builder()].roundsNewestFirst.append(entry)
            }
        }
        let allThreads = builders.map { threadID, builder -> Thread in
            let rounds = Array(builder.roundsNewestFirst.reversed())
            // 词条被裁剪后标题仍要可读：从追问正文的「针对」标记恢复，再退到问题本身
            let title = builder.root?.term
                ?? rounds.first.flatMap { FollowUpPrompt.historySubject(in: $0.content) }
                ?? rounds.first?.term
                ?? ""
            return Thread(id: threadID, root: builder.root, rounds: rounds, title: title)
        }
        .sorted { lhs, rhs in
            if lhs.latestDate != rhs.latestDate { return lhs.latestDate > rhs.latestDate }
            return (firstSeen[lhs.id] ?? 0) < (firstSeen[rhs.id] ?? 0)
        }

        // 3. 筛选按「整组」判定：任一记录命中即整组可见（搜到了追问也要能顺着词条读上下文），
        //    收藏同理——追问被收藏时词条行同样保留
        let matched = allThreads.filter { thread in
            if favoritesOnly && !thread.isFavorite { return false }
            return thread.entries.contains(where: filter.includes)
        }
        threads = matched
        threadsByID = Dictionary(matched.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        // 4. 逐条可见记录：保持原有新 → 旧顺序，导出与计数口径不变
        let visibleThreadIDs = Set(matched.map(\.id))
        visible = entries.filter { visibleThreadIDs.contains(owner[$0.id] ?? $0.id) }

        var previews: [HistoryEntry.ID: String] = [:]
        for entry in visible {
            previews[entry.id] = Self.previewText(entry.content)
        }
        self.previews = previews

        // 5. 按天分桶：线程本身新 → 旧，首次出现的日期顺序即分组顺序
        let today = calendar.startOfDay(for: now)
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)
        var order: [Date] = []
        var buckets: [Date: [Thread]] = [:]
        for thread in matched {
            let day = calendar.startOfDay(for: thread.latestDate)
            if buckets[day] == nil { order.append(day) }
            buckets[day, default: []].append(thread)
        }
        sections = order.map { day in
            DaySection(
                id: day,
                title: Self.dayTitle(day, today: today, yesterday: yesterday, calendar: calendar),
                threads: buckets[day] ?? []
            )
        }
    }

    /// 空列表（视图初始态）
    static let empty = HistoryListing(entries: [], filter: HistoryFilter(), favoritesOnly: false)

    /// 展开中的线程（保持分组新 → 旧、组内顺序）：折叠组内的行不可见，
    /// 方向键导航只在可见行里移动，避免选中藏在折叠组里的条目。
    func visibleThreads(collapsedDays: Set<Date>) -> [Thread] {
        sections.flatMap { collapsedDays.contains($0.id) ? [] : $0.threads }
    }

    /// 按任意一条原始记录反查所属线程：热力图日清单可能点中追问，不能只按线程根 id 查
    func thread(containing entryID: HistoryEntry.ID) -> Thread? {
        threads.first { thread in
            thread.entries.contains(where: { $0.id == entryID })
        }
    }

    /// 线程所属的日期分组 id：键盘 ← / → 折叠、展开当前选中项所在分组时用
    func sectionID(containing threadID: HistoryEntry.ID) -> Date? {
        sections.first { section in
            section.threads.contains { $0.id == threadID }
        }?.id
    }

    /// 折叠某个分组后，原选中项若被藏进折叠组，返回应接管的可见行：
    /// 优先取紧邻其后的可见行（更旧），没有再退到剩余可见行的最后一条。
    /// 选中项本来就可见时原样返回；全部折叠导致无可见行时返回 nil（保持原选中，详情不闪）。
    ///
    /// - Parameters:
    ///   - collapsedDays: 折叠「之前」的折叠集合（不含本次要折叠的 sectionID）
    func fallbackSelection(
        hiding sectionID: Date,
        current: HistoryEntry.ID,
        collapsedDays: Set<Date>
    ) -> HistoryEntry.ID? {
        var after = collapsedDays
        after.insert(sectionID)
        let remaining = visibleThreads(collapsedDays: after)
        guard !remaining.contains(where: { $0.id == current }) else { return current }
        guard !remaining.isEmpty else { return nil }

        // 用折叠前的顺序定位原选中项，再在剩余可见行里找它的下一条
        let before = visibleThreads(collapsedDays: collapsedDays)
        let hiddenIndex = before.firstIndex { $0.id == current } ?? -1
        let order = Dictionary(uniqueKeysWithValues: before.enumerated().map { ($1.id, $0) })
        let next = remaining.first { (order[$0.id] ?? Int.max) > hiddenIndex }
        return (next ?? remaining.last)?.id
    }

    /// 旧数据（没有 threadID）的归属推导：追问正文首行是「_针对：<选中文本>_」，
    /// 取它之前最近一条同名词条；摘要超长会被截断成「…」结尾，此时按词条名前缀兜底。
    private static func legacyParent(
        of entry: HistoryEntry, roots: [(term: String, id: HistoryEntry.ID)]
    ) -> HistoryEntry.ID? {
        guard let subject = FollowUpPrompt.historySubject(in: entry.content) else { return nil }
        if let exact = roots.last(where: { $0.term == subject }) { return exact.id }
        guard subject.hasSuffix("…") else { return nil }
        let prefix = String(subject.dropLast())
        guard !prefix.isEmpty else { return nil }
        return roots.last(where: { $0.term.hasPrefix(prefix) })?.id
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

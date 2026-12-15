import XCTest

@testable import ClickToKnow

/// 历史列表一次性派生结果（HistoryListing）：筛选 / 分组 / 预览 / id 索引
/// 与旧版视图内联计算语义一致，且只在数据或筛选变化时算一次。
final class HistoryListingTests: XCTestCase {
    /// 固定时区与基准时间，保证「今天 / 昨天」分组断言不受运行时刻影响
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func entry(
        _ term: String, content: String = "释义", source: String = "llm",
        offset: TimeInterval = 0, favorite: Bool = false
    ) -> HistoryEntry {
        HistoryEntry(
            term: term, content: content, source: source, model: nil,
            date: now.addingTimeInterval(offset), favorite: favorite
        )
    }

    /// 筛选语义与 HistoryFilter 一致：关键词 AND、来源维度、收藏开关
    func test_visibleMatchesFilterAndFavorites() {
        let entries = [
            entry("helm", content: "Kubernetes 包管理器"),
            entry("helm", content: "舵", source: "systemDictionary"),
            entry("ingress", content: "网络入口"),
            entry("pod", content: "最小调度单元", favorite: true),
        ]
        let keyword = HistoryListing(
            entries: entries, filter: HistoryFilter(query: "helm 包管理", source: .all),
            favoritesOnly: false, calendar: calendar, now: now
        )
        XCTAssertEqual(keyword.visible.map(\.content), ["Kubernetes 包管理器"])

        let dictionaryOnly = HistoryListing(
            entries: entries, filter: HistoryFilter(query: "", source: .systemDictionary),
            favoritesOnly: false, calendar: calendar, now: now
        )
        XCTAssertEqual(dictionaryOnly.visible.map(\.term), ["helm"])
        XCTAssertEqual(dictionaryOnly.visible.map(\.content), ["舵"])

        let favorites = HistoryListing(
            entries: entries, filter: HistoryFilter(), favoritesOnly: true,
            calendar: calendar, now: now
        )
        XCTAssertEqual(favorites.visible.map(\.term), ["pod"])
    }

    /// 分组保持新 → 旧：今天 / 昨天 / 更早，各桶内顺序不变
    func test_sectionsGroupByDayNewestFirst() {
        let entries = [
            entry("a", offset: -60),                    // 今天
            entry("b", offset: -3600),                  // 今天
            entry("c", offset: -86_400),                // 昨天
            entry("d", offset: -5 * 86_400),            // 更早
        ]
        let listing = HistoryListing(
            entries: entries, filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )
        XCTAssertEqual(listing.sections.count, 3)
        XCTAssertEqual(listing.sections[0].title, "今天")
        XCTAssertEqual(listing.sections[0].threads.map(\.title), ["a", "b"])
        XCTAssertEqual(listing.sections[1].title, "昨天")
        XCTAssertEqual(listing.sections[1].threads.map(\.title), ["c"])
        XCTAssertEqual(listing.sections[2].threads.map(\.title), ["d"])
        XCTAssertEqual(listing.sections[2].recordCount, 1)
        XCTAssertFalse(listing.sections[2].title.isEmpty)
        XCTAssertNotEqual(listing.sections[2].title, "今天")
        XCTAssertNotEqual(listing.sections[2].title, "昨天")
        // 分组 id 为当天开始时刻，互不相同
        XCTAssertEqual(Set(listing.sections.map(\.id)).count, 3)
    }

    /// 展开线程派生：保持分组与组内顺序，折叠组整组剔除（方向键导航只在可见行移动）
    func test_expandedEntriesSkipsCollapsedDays() {
        let entries = [
            entry("a", offset: -60),                    // 今天
            entry("b", offset: -3600),                  // 今天
            entry("c", offset: -86_400),                // 昨天
            entry("d", offset: -5 * 86_400),            // 更早
        ]
        let listing = HistoryListing(
            entries: entries, filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )
        XCTAssertEqual(listing.visibleThreads(collapsedDays: []).map(\.title), ["a", "b", "c", "d"])

        let yesterday = calendar.startOfDay(for: now.addingTimeInterval(-86_400))
        XCTAssertEqual(
            listing.visibleThreads(collapsedDays: [yesterday]).map(\.title), ["a", "b", "d"],
            "折叠组整组剔除，其余顺序不变"
        )
        XCTAssertTrue(
            listing.visibleThreads(collapsedDays: Set(listing.sections.map(\.id))).isEmpty,
            "全部折叠时导航空集，不崩溃"
        )
    }

    /// 分组标题 UX 契约：今年内省去年份、补星期；跨年才带年份
    func test_dayTitleDropsRedundantYearWithinSameYear() {
        let entries = [
            entry("a", offset: -5 * 86_400),   // 2023-11-09（与基准同年）
            entry("b", offset: -400 * 86_400), // 2022-10-10（跨年）
        ]
        let listing = HistoryListing(
            entries: entries, filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )
        let recentDay = calendar.startOfDay(for: now.addingTimeInterval(-5 * 86_400))
        let expected = recentDay.formatted(.dateTime.month().day())
            + " · " + recentDay.formatted(.dateTime.weekday(.abbreviated))
        XCTAssertEqual(listing.sections[0].title, expected)
        XCTAssertFalse(listing.sections[0].title.contains("2023"))
        XCTAssertTrue(listing.sections[1].title.contains("2022"))
    }

    /// 筛选后无匹配：visible 与 sections 均空，但 id 索引仍覆盖全量（详情不闪烁）
    func test_emptyMatchKeepsFullIndex() {
        let entries = [entry("helm"), entry("pod")]
        let listing = HistoryListing(
            entries: entries, filter: HistoryFilter(query: "不存在", source: .all),
            favoritesOnly: false, calendar: calendar, now: now
        )
        XCTAssertTrue(listing.visible.isEmpty)
        XCTAssertTrue(listing.sections.isEmpty)
        XCTAssertTrue(listing.previews.isEmpty)
        XCTAssertEqual(listing.entriesByID.count, 2)
        XCTAssertNotNil(listing.entriesByID[entries[0].id])
    }

    /// 行预览：去 Markdown 记号后取首行非空内容（与旧版视图逻辑一致）
    func test_previewStripsMarkdownAndTakesFirstLine() {
        XCTAssertEqual(HistoryListing.previewText("## 标题\n\n**含义**：`code`"), "标题")
        XCTAssertEqual(HistoryListing.previewText("\n\n  **含义**：包管理器  "), "含义：包管理器")
        XCTAssertEqual(HistoryListing.previewText(""), "")
        XCTAssertEqual(HistoryListing.previewText("**\n`#"), "")

        let item = entry("helm", content: "**含义**：包管理器\n第二行")
        let listing = HistoryListing(
            entries: [item], filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )
        XCTAssertEqual(listing.previews[item.id], "含义：包管理器")
    }

    /// 空输入：各结果均空，不崩溃
    func test_emptyEntries() {
        let listing = HistoryListing(
            entries: [], filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )
        XCTAssertTrue(listing.visible.isEmpty)
        XCTAssertTrue(listing.sections.isEmpty)
        XCTAssertTrue(listing.entriesByID.isEmpty)
    }
    // MARK: - 长文本词条的详情标题

    /// 普通词条 / 80 字以内的单行标题仍按原样当标题；空标题不按长文本处理
    func test_shortAndBoundaryTitlesAreNotLongText() {
        XCTAssertFalse(HistoryListing.Thread.isLongTitle("helm"))
        XCTAssertFalse(
            HistoryListing.Thread.isLongTitle(String(repeating: "字", count: 80)),
            "阈值是「超过 80 字」，80 字仍可当标题"
        )
        XCTAssertFalse(HistoryListing.Thread.isLongTitle("   "))
        XCTAssertEqual(HistoryListing.Thread.compactTitle("helm"), "helm")
        XCTAssertEqual(HistoryListing.Thread.compactTitle(""), "")
    }

    /// 单行超过阈值：压缩空白后截断到 80 字 + 省略号（预览标题不能再次撑满标题区）
    func test_longSingleLineTitleIsCompacted() {
        let long = "iframe first: " + String(repeating: "embed dar ", count: 12)
        XCTAssertTrue(HistoryListing.Thread.isLongTitle(long))

        let compact = HistoryListing.Thread.compactTitle(long)
        XCTAssertEqual(compact.count, HistoryListing.Thread.longTitleThreshold + 1, "80 字 + 省略号")
        XCTAssertTrue(compact.hasSuffix("…"))
        XCTAssertFalse(compact.contains("  "), "连续空白应压成单空格")
    }

    /// 含换行的段落即使很短也按长文本处理：标题只取第一段非空行
    func test_multilineTitleUsesFirstNonEmptyLine() {
        let title = "\n第一行内容\n第二行内容"
        XCTAssertTrue(HistoryListing.Thread.isLongTitle(title))
        XCTAssertEqual(HistoryListing.Thread.compactTitle(title), "第一行内容")
    }

    /// Thread 上的派生属性与静态规则一致：长文记录暴露 compactTitle 供详情页使用
    func test_threadExposesCompactTitleForLongText() {
        let longTerm = String(repeating: "长", count: 120)
        let record: HistoryEntry = entry(longTerm)
        let listing = HistoryListing(
            entries: [record], filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )
        guard let thread = listing.threads.first else {
            return XCTFail("应生成一个线程")
        }
        XCTAssertTrue(thread.hasLongTitle)
        XCTAssertEqual(thread.compactTitle, String(repeating: "长", count: 80) + "…")
    }

    /// 键盘 ← / → 需要知道选中项属于哪个分组；未知 id 不误判到别的分组
    func test_sectionIDContainingThread() {
        let entries = [
            entry("a", offset: -60),                    // 今天
            entry("c", offset: -86_400),                // 昨天
        ]
        let listing = HistoryListing(
            entries: entries, filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )
        let today = listing.sections[0]
        XCTAssertEqual(listing.sectionID(containing: today.threads[0].id), today.id)
        XCTAssertNil(listing.sectionID(containing: UUID()))
    }

    /// 折叠分组后接管选中：优先取紧邻其后的可见行，没有再退到剩余最后一条
    func test_fallbackSelectionAfterCollapsingSection() {
        let entries = [
            entry("a", offset: -60),                    // 今天
            entry("b", offset: -3600),                  // 今天
            entry("c", offset: -86_400),                // 昨天
            entry("d", offset: -5 * 86_400),            // 更早
        ]
        let listing = HistoryListing(
            entries: entries, filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )
        let today = listing.sections[0]
        let yesterday = listing.sections[1]
        let todayB = today.threads[1]

        // 折叠今天：选中 b 被藏起来，接管到下一条可见行 c
        XCTAssertEqual(
            listing.fallbackSelection(hiding: today.id, current: todayB.id, collapsedDays: []),
            yesterday.threads[0].id
        )
        // 选中项本来就不在被折叠的分组里：原样返回
        XCTAssertEqual(
            listing.fallbackSelection(hiding: today.id, current: yesterday.threads[0].id, collapsedDays: []),
            yesterday.threads[0].id
        )
        // 折叠最后一个分组：没有更旧的可见行，退到剩余可见行的最后一条
        let last = listing.sections[2]
        XCTAssertEqual(
            listing.fallbackSelection(hiding: last.id, current: last.threads[0].id, collapsedDays: []),
            yesterday.threads[0].id
        )
        // 全部折叠：无可见行，返回 nil（调用方保留原选中，详情不闪）
        let all = Set(listing.sections.map(\.id))
        XCTAssertNil(
            listing.fallbackSelection(hiding: today.id, current: todayB.id, collapsedDays: all)
        )
    }
}

/// HistoryFilter 词条命中短路优化：语义必须与逐项 OR 完全一致
/// （词条全命中直接通过；否则词条 / 释义任一命中即可）。
final class HistoryFilterShortCircuitTests: XCTestCase {
    private func entry(_ term: String, _ content: String) -> HistoryEntry {
        HistoryEntry(term: term, content: content, source: "llm", model: nil)
    }

    /// 词条命中全部关键词：不依赖释义内容（正文再长也直接通过）
    func test_termOnlyMatch() {
        let entries = [entry("helm chart", String(repeating: "无关正文 ", count: 2000))]
        let result = HistoryFilter(query: "helm chart", source: .all).apply(to: entries)
        XCTAssertEqual(result.count, 1)
    }

    /// 关键词分散在词条与释义：跨字段 AND 仍须命中
    func test_keywordsSplitAcrossTermAndContent() {
        let entries = [
            entry("helm", "Kubernetes 的包管理器"),
            entry("helm", "舵"),
        ]
        let result = HistoryFilter(query: "helm 包管理", source: .all).apply(to: entries)
        XCTAssertEqual(result.map(\.content), ["Kubernetes 的包管理器"])
    }

    /// 仅释义命中、大小写不敏感、未命中排除（短路不得改变任一语义）
    func test_contentOnlyMatchAndCaseInsensitive() {
        let entries = [
            entry("pod", "Kubernetes 最小调度单元"),
            entry("ingress", "网络入口"),
        ]
        XCTAssertEqual(
            HistoryFilter(query: "调度", source: .all).apply(to: entries).map(\.term), ["pod"]
        )
        XCTAssertEqual(
            HistoryFilter(query: "KUBERNETES", source: .all).apply(to: entries).map(\.term), ["pod"]
        )
        XCTAssertTrue(HistoryFilter(query: "数据库", source: .all).apply(to: entries).isEmpty)
    }
}

/// 多轮追问归组：一个词条 + 它的全部追问 = 一行，追问不再各占一行；
/// 旧数据（无 threadID）按正文标记恢复，词条被裁剪后追问仍成组。
final class HistoryThreadGroupingTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func root(_ term: String, offset: TimeInterval, content: String = "释义") -> HistoryEntry {
        HistoryEntry(
            term: term, content: content, source: "llm", model: nil,
            date: now.addingTimeInterval(offset)
        )
    }

    private func round(
        _ question: String, about subject: String, threadID: UUID?,
        offset: TimeInterval, content: String = "回答", favorite: Bool = false
    ) -> HistoryEntry {
        HistoryEntry(
            term: question,
            content: FollowUpPrompt.historyContent(answer: content, about: subject),
            source: "llm", model: nil,
            date: now.addingTimeInterval(offset), favorite: favorite, threadID: threadID
        )
    }

    /// 显式 threadID：多轮追问归入同一行，列表行数 = 词条数
    func test_roundsGroupUnderWordByThreadID() {
        let word = root("Antigravity", offset: -300)
        let first = round("有什么优势", about: "Antigravity", threadID: word.id, offset: -200)
        let second = round("相比较 trae 呢", about: "Antigravity", threadID: word.id, offset: -100)
        // 存储是新 → 旧
        let entries = [second, first, word]

        let listing = HistoryListing(
            entries: entries, filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )

        XCTAssertEqual(listing.threads.count, 1, "一个词条只出一行")
        let thread = listing.threads.first
        XCTAssertEqual(thread?.title, "Antigravity")
        XCTAssertEqual(thread?.root?.id, word.id)
        XCTAssertEqual(thread?.rounds.map(\.term), ["有什么优势", "相比较 trae 呢"], "追问按发生顺序排列")
        XCTAssertEqual(thread?.latestDate, second.date, "排序 / 时间显示取最新一轮")
        XCTAssertEqual(listing.visible.count, 3, "逐条口径（导出 / 筛选计数）不变")
        XCTAssertEqual(listing.sections.first?.recordCount, 3)
        XCTAssertEqual(listing.threadsByID[word.id]?.rounds.count, 2)
    }

    /// 旧数据没有 threadID：按「_针对：…_」标记 + 词条名恢复归属
    func test_legacyRoundsGroupByContentMarker() {
        let word = root("MCP", offset: -300)
        let legacy = round("这个工具怎么样", about: "MCP", threadID: nil, offset: -200)
        let other = root("pod", offset: -100)

        let listing = HistoryListing(
            entries: [other, legacy, word], filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )

        XCTAssertEqual(listing.threads.count, 2)
        XCTAssertEqual(listing.threads.map(\.title), ["pod", "MCP"], "按最新活动时间新 → 旧")
        let mcp = listing.threads.first { $0.title == "MCP" }
        XCTAssertEqual(mcp?.rounds.map(\.term), ["这个工具怎么样"])
        XCTAssertEqual(mcp?.root?.id, word.id)
    }

    /// 摘要被截断（以「…」结尾）：按词条名前缀兜底归组
    func test_legacyTruncatedExcerptMatchesByPrefix() {
        let longTerm = String(repeating: "被选中的长句", count: 20)
        let word = root(longTerm, offset: -300)
        let legacy = round("总结一下", about: longTerm, threadID: nil, offset: -200)

        let listing = HistoryListing(
            entries: [legacy, word], filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )

        XCTAssertEqual(listing.threads.count, 1)
        XCTAssertEqual(listing.threads.first?.rounds.count, 1)
    }

    /// 词条被裁剪 / 删除后：追问仍按线程归组，标题从标记恢复
    func test_orphanRoundsKeepThreadWhenRootMissing() {
        let missingRoot = UUID()
        let legacy = round("有什么优势", about: "Antigravity", threadID: missingRoot, offset: -100)

        let listing = HistoryListing(
            entries: [legacy], filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )

        XCTAssertEqual(listing.threads.count, 1)
        let thread = listing.threads.first
        XCTAssertNil(thread?.root)
        XCTAssertEqual(thread?.title, "Antigravity")
        XCTAssertEqual(thread?.rounds.count, 1)
    }

    /// 只有追问命中关键词：整组可见（否则读到半截对话，词条上下文丢失）
    func test_keywordMatchingOnlyRoundKeepsWholeThreadVisible() {
        let word = root("helm", offset: -300, content: "包管理器")
        let roundEntry = round(
            "retention 怎么配", about: "helm", threadID: word.id, offset: -200, content: "用 retention 参数"
        )
        let filter = HistoryFilter(query: "retention", source: .all)

        let listing = HistoryListing(
            entries: [roundEntry, word], filter: filter, favoritesOnly: false,
            calendar: calendar, now: now
        )

        XCTAssertEqual(listing.threads.count, 1)
        XCTAssertEqual(listing.visible.count, 2, "词条记录一并留在导出 / 计数里")
        XCTAssertTrue(HistoryFilter().includes(word), "空条件不过滤任何记录")
    }

    /// 收藏落在追问上：词条行同样保留（收藏筛选按整组判定）
    func test_favoriteRoundKeepsThreadVisible() {
        let word = root("helm", offset: -300)
        let favoriteRound = round(
            "有什么优势", about: "helm", threadID: word.id, offset: -200, favorite: true
        )

        let listing = HistoryListing(
            entries: [favoriteRound, word], filter: HistoryFilter(), favoritesOnly: true,
            calendar: calendar, now: now
        )

        XCTAssertEqual(listing.threads.count, 1)
        XCTAssertTrue(listing.threads.first?.isFavorite == true)
        XCTAssertEqual(listing.visible.map(\.term), ["有什么优势", "helm"], "整组可见")
    }

    /// 热力图日清单可按词条或任意一轮追问反查同一线程；未知 id 不误选其他记录
    func test_threadContainingEntryFindsRootAndRound() {
        let word = root("Antigravity", offset: -300)
        let followUp = round("有什么优势", about: "Antigravity", threadID: word.id, offset: -200)
        let listing = HistoryListing(
            entries: [followUp, word], filter: HistoryFilter(), favoritesOnly: false,
            calendar: calendar, now: now
        )

        XCTAssertEqual(listing.thread(containing: word.id)?.id, word.id)
        XCTAssertEqual(listing.thread(containing: followUp.id)?.id, word.id)
        XCTAssertNil(listing.thread(containing: UUID()))
    }

    /// 正文标记的写入 / 解析 / 去标记三条路径必须互相自洽（摘要含下划线也不能切错）
    func test_historyMarkerRoundTrip() {
        let content = FollowUpPrompt.historyContent(answer: "回答正文", about: "my_var 是什么")
        XCTAssertEqual(FollowUpPrompt.historySubject(in: content), "my_var 是什么")
        XCTAssertEqual(FollowUpPrompt.historyAnswer(in: content), "回答正文")
        XCTAssertNil(FollowUpPrompt.historySubject(in: "普通释义"), "无标记的释义不是追问")
        XCTAssertEqual(FollowUpPrompt.historyAnswer(in: "普通释义"), "普通释义")
    }
}

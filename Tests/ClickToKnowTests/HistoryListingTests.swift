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
        XCTAssertEqual(listing.sections[0].entries.map(\.term), ["a", "b"])
        XCTAssertEqual(listing.sections[1].title, "昨天")
        XCTAssertEqual(listing.sections[1].entries.map(\.term), ["c"])
        XCTAssertEqual(listing.sections[2].entries.map(\.term), ["d"])
        XCTAssertFalse(listing.sections[2].title.isEmpty)
        XCTAssertNotEqual(listing.sections[2].title, "今天")
        XCTAssertNotEqual(listing.sections[2].title, "昨天")
        // 分组 id 为当天开始时刻，互不相同
        XCTAssertEqual(Set(listing.sections.map(\.id)).count, 3)
    }

    /// 展开条目派生：保持分组与组内顺序，折叠组整组剔除（方向键导航只在可见行移动）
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
        XCTAssertEqual(listing.expandedEntries(collapsedDays: []).map(\.term), ["a", "b", "c", "d"])

        let yesterday = calendar.startOfDay(for: now.addingTimeInterval(-86_400))
        XCTAssertEqual(
            listing.expandedEntries(collapsedDays: [yesterday]).map(\.term), ["a", "b", "d"],
            "折叠组整组剔除，其余顺序不变"
        )
        XCTAssertEqual(
            listing.expandedEntries(collapsedDays: Set(listing.sections.map(\.id))), [],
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
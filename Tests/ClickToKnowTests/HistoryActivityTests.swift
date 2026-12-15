import XCTest

@testable import ClickToKnow

/// 年度学习活动：自然日分桶、周/月布局、强度、摘要与日记录派生
final class HistoryActivityTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        calendar.firstWeekday = 2
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, calendar: Calendar? = nil) -> Date {
        (calendar ?? self.calendar).date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func entry(
        _ term: String, at date: Date, threadID: UUID? = nil, source: String = "llm"
    ) -> HistoryEntry {
        HistoryEntry(
            term: term, content: "释义", source: source, model: nil,
            date: date, threadID: threadID
        )
    }

    /// 同日释义与追问每条都计一次，原始 threadID 留给详情跳转
    func test_dailyAggregationCountsEveryPersistedEntry() {
        let day = date(2026, 5, 10)
        let rootID = UUID()
        let records = [
            entry("第二次", at: day.addingTimeInterval(60)),
            entry("追问", at: day.addingTimeInterval(120), threadID: rootID),
            entry("第一次", at: day),
        ]
        let activity = HistoryActivity(
            entries: records, year: 2026, calendar: calendar, now: date(2026, 12, 15)
        )

        XCTAssertEqual(activity.summary.totalCount, 3)
        XCTAssertEqual(activity.summary.activeDays, 1)
        XCTAssertEqual(activity.summary.maximumDayCount, 3)
        XCTAssertEqual(activity.entries(on: day).map(\.term), ["追问", "第二次", "第一次"])
        XCTAssertEqual(activity.entries(on: day).first?.threadID, rootID)
    }

    /// UTC 深夜在 GMT+8 已落到次日，统计必须按展示日历而非 UTC 日期
    func test_localCalendarDeterminesDayBucket() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let instant = date(2026, 12, 15, 16, calendar: utc).addingTimeInterval(30 * 60)
        var local = calendar
        local.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!

        let activity = HistoryActivity(
            entries: [entry("跨日", at: instant)], year: 2026,
            calendar: local, now: date(2026, 12, 20, calendar: local)
        )

        XCTAssertEqual(activity.entries(on: date(2026, 12, 16, calendar: local)).count, 1)
        XCTAssertTrue(activity.entries(on: date(2026, 12, 15, calendar: local)).isEmpty)
    }

    /// 2023 年从周日开始：首周前六格为空；2024 闰年包含 2 月 29 日且共 53 周
    func test_weekAlignmentAndLeapYear() {
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        let common = HistoryActivity(
            entries: [entry("2023", at: date(2023, 1, 1))],
            year: 2023, calendar: sundayFirst, now: date(2026, 12, 15)
        )
        XCTAssertEqual(common.weeks.first?.days.prefix(6).allSatisfy { $0 == nil }, true)
        XCTAssertEqual(common.weeks.first?.days[6]?.date, calendar.startOfDay(for: date(2023, 1, 1)))
        XCTAssertEqual(common.days.count, 365)

        let leap = HistoryActivity(
            entries: [entry("2024", at: date(2024, 1, 1))],
            year: 2024, calendar: calendar, now: date(2026, 12, 15)
        )
        XCTAssertEqual(leap.days.count, 366)
        XCTAssertEqual(leap.weeks.count, 53)
        XCTAssertEqual(leap.weeks.first?.days[0]?.date, calendar.startOfDay(for: date(2024, 1, 1)))
        XCTAssertTrue(leap.days.contains(where: { $0.date == calendar.startOfDay(for: date(2024, 2, 29)) }))
        XCTAssertEqual(leap.monthLabels.count, 12)
        XCTAssertEqual(leap.monthLabels.map(\.title), (1...12).map { "\($0)月" })
    }

    /// 当前年未来日期不可贡献次数和摘要，即使测试数据里存在异常的未来时间戳
    func test_futureDaysArePlaceholdersAndExcludedFromSummary() {
        let today = date(2026, 6, 15)
        let activity = HistoryActivity(
            entries: [entry("今天", at: today), entry("未来", at: date(2026, 6, 16))],
            year: 2026, calendar: calendar, now: today
        )

        XCTAssertEqual(activity.days.first(where: { $0.date == calendar.startOfDay(for: today) })?.count, 1)
        let tomorrow = activity.days.first(where: { $0.date == calendar.startOfDay(for: date(2026, 6, 16)) })
        XCTAssertEqual(tomorrow?.isFuture, true)
        XCTAssertEqual(tomorrow?.count, 0)
        XCTAssertEqual(activity.summary.totalCount, 1)
        XCTAssertEqual(activity.summary.activeDays, 1)
        XCTAssertEqual(activity.maximumYear, 2026)
    }

    /// 固定阈值覆盖 0 / 1 / 2～3 / 4～6 / 7 及以上
    func test_levelThresholds() {
        let expected: [(Int, HistoryActivity.Level)] = [
            (0, .zero), (1, .low), (2, .medium), (3, .medium),
            (4, .high), (6, .high), (7, .highest), (100, .highest),
        ]
        for (count, level) in expected {
            XCTAssertEqual(HistoryActivity.Level(count: count), level, "次数：\(count)")
        }
    }

    /// 年内最长连续只累计活跃自然日，单日峰值与总次数独立统计
    func test_summaryComputesLongestStreakAndPeak() {
        let activeDays = [1, 2, 4, 5, 6, 8]
        var records = activeDays.map { entry("day-\($0)", at: date(2026, 1, $0)) }
        records.append(entry("额外", at: date(2026, 1, 5, 13)))
        records.append(entry("去年", at: date(2025, 12, 31)))

        let activity = HistoryActivity(
            entries: records, year: 2026, calendar: calendar, now: date(2026, 12, 15)
        )

        XCTAssertEqual(activity.summary.totalCount, 7)
        XCTAssertEqual(activity.summary.activeDays, 6)
        XCTAssertEqual(activity.summary.longestStreak, 3)
        XCTAssertEqual(activity.summary.maximumDayCount, 2)
        XCTAssertEqual(activity.minimumYear, 2025)
    }

    /// 空库仍生成完整当前年，年份范围收敛到当前年，摘要不虚报
    func test_emptyEntriesProduceCurrentYearGrid() {
        let now = date(2026, 12, 15)
        let activity = HistoryActivity(entries: [], calendar: calendar, now: now)

        XCTAssertEqual(activity.year, 2026)
        XCTAssertEqual(activity.minimumYear, 2026)
        XCTAssertEqual(activity.maximumYear, 2026)
        XCTAssertEqual(activity.days.count, 365)
        XCTAssertEqual(activity.summary, HistoryActivity.Summary())
        XCTAssertEqual(activity.defaultSelectedDate, calendar.startOfDay(for: date(2026, 12, 15)))
    }

    /// 往年默认选最近活跃日；选中年无记录时不选，越界年份被导航范围收敛
    func test_defaultSelectionAndYearClamping() {
        let records = [entry("旧记录", at: date(2024, 3, 5))]
        let past = HistoryActivity(entries: records, year: 2024, calendar: calendar, now: date(2026, 12, 15))
        XCTAssertEqual(past.defaultSelectedDate, calendar.startOfDay(for: date(2024, 3, 5)))

        let emptyPast = HistoryActivity(entries: records, year: 2025, calendar: calendar, now: date(2026, 12, 15))
        XCTAssertNil(emptyPast.defaultSelectedDate)

        let clamped = HistoryActivity(entries: records, year: 2030, calendar: calendar, now: date(2026, 12, 15))
        XCTAssertEqual(clamped.year, 2026)
        XCTAssertEqual(clamped.minimumYear, 2024)
    }

    /// 日清单与热力图共用同一按日索引，来源不被筛选，排序只按记录时间
    func test_dayEntriesKeepAllSourcesAndSortNewestFirst() {
        let day = date(2026, 8, 1)
        let records = [
            entry("词典", at: day.addingTimeInterval(100), source: "systemDictionary"),
            entry("模型", at: day.addingTimeInterval(200)),
        ]
        let activity = HistoryActivity(entries: records, year: 2026, calendar: calendar, now: date(2026, 12, 15))

        XCTAssertEqual(activity.entries(on: day).map(\.source), ["llm", "systemDictionary"])
        XCTAssertEqual(activity.entries(on: date(2026, 8, 2)).count, 0)
    }
}

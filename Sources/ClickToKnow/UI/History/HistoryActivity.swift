import Foundation

/// 年度学习活动的一次性派生结果：按本地自然日聚合历史记录，并预先排好热力图的周与月份。
/// 纯值类型、不依赖 SwiftUI，视图只读结果，避免每次 body 求值都扫描全量历史。
struct HistoryActivity {
    /// 固定热度档位：跨日期、跨年份使用同一阈值，不随单年峰值动态漂移。
    enum Level: Int, CaseIterable, Equatable {
        case zero
        case low
        case medium
        case high
        case highest

        init(count: Int) {
            switch count {
            case ...0: self = .zero
            case 1: self = .low
            case 2...3: self = .medium
            case 4...6: self = .high
            default: self = .highest
            }
        }
    }

    struct Day: Identifiable, Equatable {
        /// 本地自然日的开始时刻，同时作为网格稳定 id
        let date: Date
        let count: Int
        let level: Level
        let isFuture: Bool

        var id: Date { date }
    }

    struct Week: Identifiable, Equatable {
        let id: Int
        /// 固定七个位置；年初、年末不足一周的位置用 nil 保持列对齐
        let days: [Day?]
    }

    struct MonthLabel: Identifiable, Equatable {
        let month: Int
        let weekIndex: Int
        var id: Int { month }
        var title: String { "\(month)月" }
    }

    struct Summary: Equatable {
        var totalCount = 0
        var activeDays = 0
        var longestStreak = 0
        var maximumDayCount = 0
    }

    let year: Int
    /// 年份导航范围：空库时只剩当前年；异常的未来记录不会扩展出未来年份
    let minimumYear: Int
    let maximumYear: Int
    let days: [Day]
    let weeks: [Week]
    let monthLabels: [MonthLabel]
    let summary: Summary
    /// 注入的“今天”，供默认选中与单测共用同一个时间基准
    let today: Date

    private let calendar: Calendar
    private let recordsByDay: [Date: [HistoryEntry]]

    init(
        entries: [HistoryEntry],
        year selectedYear: Int? = nil,
        calendar inputCalendar: Calendar = .current,
        now: Date = Date()
    ) {
        var calendar = inputCalendar
        // 中文学习日历固定周一起步，不随系统“每周第一天”设置改变网格行列语义
        calendar.firstWeekday = 2
        self.calendar = calendar

        let currentYear = calendar.component(.year, from: now)
        self.today = calendar.startOfDay(for: now)
        let earliestRecordYear = entries.map { calendar.component(.year, from: $0.date) }.min()
        let minimumYear = min(earliestRecordYear ?? currentYear, currentYear)
        self.minimumYear = minimumYear
        self.maximumYear = currentYear
        let requestedYear = selectedYear ?? currentYear
        self.year = min(max(requestedYear, minimumYear), currentYear)

        var grouped: [Date: [HistoryEntry]] = [:]
        for entry in entries {
            let day = calendar.startOfDay(for: entry.date)
            grouped[day, default: []].append(entry)
        }
        self.recordsByDay = grouped

        guard let start = calendar.date(from: DateComponents(year: self.year, month: 1, day: 1)),
              let nextYear = calendar.date(byAdding: .year, value: 1, to: start) else {
            self.days = []
            self.weeks = []
            self.monthLabels = []
            self.summary = Summary()
            return
        }

        let today = self.today
        var days: [Day] = []
        var months: [MonthLabel] = []
        var summary = Summary()
        var runningStreak = 0
        var dayIndex = 0
        var cursor = start
        let firstWeekOffset = (calendar.component(.weekday, from: start) - calendar.firstWeekday + 7) % 7

        while cursor < nextYear {
            let day = calendar.startOfDay(for: cursor)
            let isFuture = day > today
            let count = isFuture ? 0 : (grouped[day]?.count ?? 0)
            days.append(Day(date: day, count: count, level: Level(count: count), isFuture: isFuture))

            let components = calendar.dateComponents([.month, .day], from: day)
            if components.day == 1, let month = components.month {
                months.append(MonthLabel(month: month, weekIndex: (firstWeekOffset + dayIndex) / 7))
            }

            if !isFuture {
                summary.totalCount += count
                summary.maximumDayCount = max(summary.maximumDayCount, count)
                if count > 0 {
                    summary.activeDays += 1
                    runningStreak += 1
                    summary.longestStreak = max(summary.longestStreak, runningStreak)
                } else {
                    runningStreak = 0
                }
            }

            dayIndex += 1
            // 公历逐日推进必然存在；保留 guard 是为了避免损坏日历导致死循环
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            cursor = next
        }

        self.days = days
        self.monthLabels = months
        self.summary = summary

        var cells = Array<Day?>(repeating: nil, count: firstWeekOffset)
        cells.append(contentsOf: days)
        let remainder = cells.count % 7
        if remainder != 0 {
            cells.append(contentsOf: Array<Day?>(repeating: nil, count: 7 - remainder))
        }
        self.weeks = stride(from: 0, to: cells.count, by: 7).map { index in
            Week(id: index / 7, days: Array(cells[index..<(index + 7)]))
        }
    }

    /// 生产视图统一从这里取日历，确保统计和布局都使用当前时区且周一为一周开始
    static func productionCalendar() -> Calendar {
        var calendar = Calendar.current
        calendar.firstWeekday = 2
        return calendar
    }

    /// 当日记录固定新到旧，供底部清单直接展示；原始 id/threadID 完整保留用于线程跳转
    func entries(on day: Date) -> [HistoryEntry] {
        let start = calendar.startOfDay(for: day)
        return (recordsByDay[start] ?? []).sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// 当前年默认选今天；往年默认选最近有活动的一天，无活动则不选
    var defaultSelectedDate: Date? {
        if year == maximumYear { return today }
        return days.last(where: { $0.count > 0 && !$0.isFuture })?.date
    }

    /// 视图校正选中日时使用本地自然日起点，避免带时分秒的 Date 无法匹配格子
    func normalized(_ day: Date) -> Date {
        calendar.startOfDay(for: day)
    }
}

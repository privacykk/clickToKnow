import Foundation

/// 搜索关键词高亮：把一段文本按命中的关键词切成「命中 / 未命中」片段，
/// 列表行据此拼成富文本，命中位置一眼可见。
///
/// 纯函数、不依赖 SwiftUI，便于单测。命中判定与 `HistoryFilter` 保持同一口径：
/// 关键词按空白拆分、忽略大小写（筛选是 AND 语义，高亮是「任一命中即标出」，
/// 两者展示口径不同但拆词规则必须一致，否则会出现「筛出来了却不高亮」）。
enum HistoryHighlight {
    /// 一段连续文本：`isMatch` 为真时列表行用强调色渲染
    struct Segment: Equatable {
        let text: String
        let isMatch: Bool
    }

    /// 拆好的关键词：空白分隔、小写化、去重（与 `HistoryFilter` 的拆词规则一致）
    static func keywords(from query: String) -> [String] {
        let tokens = query
            .split(whereSeparator: \.isWhitespace)
            .map { $0.lowercased() }
        return Array(Set(tokens))
    }

    /// 按关键词切分文本：命中区间合并成一段，未命中的部分保持原样（含大小写与空白）。
    /// 无关键词 / 无命中时返回单个未命中片段，调用方可直接退回原文渲染。
    static func segments(of text: String, keywords: [String]) -> [Segment] {
        guard !text.isEmpty else { return [] }
        guard !keywords.isEmpty else { return [Segment(text: text, isMatch: false)] }

        // 在原文上按 .caseInsensitive 搜索：索引属于原文，
        // 不能先 lowercased() 再切——个别字符小写化后长度会变，索引会错位。
        var ranges: [Range<String.Index>] = []
        for keyword in keywords where !keyword.isEmpty {
            var cursor = text.startIndex
            while cursor < text.endIndex,
                  let found = text.range(of: keyword, options: [.caseInsensitive], range: cursor..<text.endIndex) {
                ranges.append(found)
                cursor = found.upperBound
            }
        }
        guard !ranges.isEmpty else { return [Segment(text: text, isMatch: false)] }

        // 多关键词命中同一段（或互相包含）时合并，避免把一个词切成碎片
        var merged: [Range<String.Index>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last, last.upperBound > range.lowerBound {
                merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }

        var segments: [Segment] = []
        var cursor = text.startIndex
        for range in merged {
            if cursor < range.lowerBound {
                segments.append(Segment(text: String(text[cursor..<range.lowerBound]), isMatch: false))
            }
            segments.append(Segment(text: String(text[range]), isMatch: true))
            cursor = range.upperBound
        }
        if cursor < text.endIndex {
            segments.append(Segment(text: String(text[cursor...]), isMatch: false))
        }
        return segments
    }

    /// 是否存在命中：无命中时调用方可跳过富文本拼接
    static func contains(_ text: String, keywords: [String]) -> Bool {
        segments(of: text, keywords: keywords).contains(where: \.isMatch)
    }
}

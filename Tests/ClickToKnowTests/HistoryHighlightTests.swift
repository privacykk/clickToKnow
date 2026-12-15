import XCTest

@testable import ClickToKnow

/// 搜索关键词高亮（HistoryHighlight）：拆词口径与 HistoryFilter 一致，
/// 切分结果必须「拼回去等于原文」，否则列表行会出现丢字或错位。
final class HistoryHighlightTests: XCTestCase {
    /// 拆词：空白分隔、小写化、去重（与筛选的拆词规则保持一致）
    func test_keywordsSplitLowercaseAndDeduplicate() {
        // 关键词来自 Set，顺序不固定：两侧都排序后再比较
        XCTAssertEqual(
            HistoryHighlight.keywords(from: "  Helm  包管理 helm ").sorted(),
            ["helm", "包管理"].sorted()
        )
        XCTAssertTrue(HistoryHighlight.keywords(from: "   ").isEmpty)
        XCTAssertTrue(HistoryHighlight.keywords(from: "").isEmpty)
    }

    /// 无关键词 / 无命中：返回单个未命中片段，调用方可直接退回原文渲染
    func test_segmentsWithoutMatchStaySingleSegment() {
        XCTAssertEqual(
            HistoryHighlight.segments(of: "helm 包管理器", keywords: []),
            [HistoryHighlight.Segment(text: "helm 包管理器", isMatch: false)]
        )
        XCTAssertEqual(
            HistoryHighlight.segments(of: "helm 包管理器", keywords: ["不存在"]),
            [HistoryHighlight.Segment(text: "helm 包管理器", isMatch: false)]
        )
        XCTAssertTrue(HistoryHighlight.segments(of: "", keywords: ["helm"]).isEmpty)
        XCTAssertFalse(HistoryHighlight.contains("helm", keywords: ["pod"]))
    }

    /// 命中忽略大小写，但未命中部分必须保留原文大小写（不能被 lowercased 污染）
    func test_segmentsKeepOriginalCaseWhileMatchingCaseInsensitively() {
        let segments = HistoryHighlight.segments(of: "Helm is a Helm chart", keywords: ["helm"])
        XCTAssertEqual(
            segments,
            [
                HistoryHighlight.Segment(text: "Helm", isMatch: true),
                HistoryHighlight.Segment(text: " is a ", isMatch: false),
                HistoryHighlight.Segment(text: "Helm", isMatch: true),
                HistoryHighlight.Segment(text: " chart", isMatch: false),
            ]
        )
        XCTAssertEqual(segments.map(\.text).joined(), "Helm is a Helm chart", "拼回去必须等于原文")
    }

    /// 多关键词：各自成段；命中区间重叠 / 互相包含时合并成一段，不能切成碎片
    func test_segmentsMergeOverlappingKeywords() {
        let overlapping = HistoryHighlight.segments(of: "retention 配置", keywords: ["reten", "tention"])
        XCTAssertEqual(
            overlapping,
            [
                HistoryHighlight.Segment(text: "retention", isMatch: true),
                HistoryHighlight.Segment(text: " 配置", isMatch: false),
            ],
            "互相包含的关键词应合并成一段"
        )

        let separate = HistoryHighlight.segments(of: "helm 与 pod", keywords: ["pod", "helm"])
        XCTAssertEqual(
            separate,
            [
                HistoryHighlight.Segment(text: "helm", isMatch: true),
                HistoryHighlight.Segment(text: " 与 ", isMatch: false),
                HistoryHighlight.Segment(text: "pod", isMatch: true),
            ]
        )
        XCTAssertTrue(HistoryHighlight.contains("helm 与 pod", keywords: ["POD"]))
    }

    /// 中文与多字节字符：切分不破坏字符边界，拼回去仍等于原文
    func test_segmentsKeepMultibyteCharactersIntact() {
        let text = "欝字🙂释义"
        let segments = HistoryHighlight.segments(of: text, keywords: ["🙂"])
        XCTAssertEqual(segments.map(\.text).joined(), text)
        XCTAssertEqual(segments.filter(\.isMatch).map(\.text), ["🙂"])
    }
}

import AppKit

/// 翻译结果的「原文 + 译文」上下对照排版（纯展示，不进缓存 / 历史）。
///
/// 长文本或整篇文章翻译时，只留译文会丢掉对照语境；这里把选中原文放在译文上方。
/// 历史记录与缓存只存译文，原文在展示时由本次选区（或历史词条）补回——
/// 因此本文件不改变任何请求与缓存语义，开关切换也不需要清缓存。
enum TranslationPresentation {
    /// 原文块开始展示的最小字符数（按 grapheme）。
    /// 短词 / 短句的原文本就在弹窗标题行可见，再占一段只是重复；
    /// 含换行（段落、文章）时不受字数限制，因为对照价值来自结构。
    static let originalDisplayMinLength = 30

    /// 是否展示原文：开关打开 + 本次确实是 LLM 翻译 + 原文达到长文本门槛。
    /// 走系统词典的结果不是翻译，不能贴「译文」标签冒充。
    static func showsOriginal(
        enabled: Bool, style: ExplanationStyle, usesLLM: Bool, original: String
    ) -> Bool {
        guard enabled, style == .translation, usesLLM else { return false }
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return trimmed.contains(where: \.isNewline) || trimmed.count >= originalDisplayMinLength
    }

    /// 原文块：小号「原文」标签 + 次要色正文 + 一个空行，与下方译文拉开层次。
    /// 只构造一次（AppDelegate 在查询开始时缓存），流式增量不重复排版长原文。
    static func originalBlock(_ original: String) -> NSAttributedString {
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = NSMutableAttributedString()
        output.append(NSAttributedString(string: "原文", attributes: captionAttributes))
        output.append(NSAttributedString(string: "\n", attributes: captionAttributes))
        output.append(NSAttributedString(string: trimmed, attributes: originalAttributes))
        output.append(NSAttributedString(string: "\n\n", attributes: originalAttributes))
        return output
    }

    /// 组合展示：可选前置说明（历史来源提示）→ 原文块 →「译文」标签 → 译文正文。
    static func compose(
        originalBlock: NSAttributedString,
        translation: NSAttributedString,
        prefix: NSAttributedString? = nil
    ) -> NSAttributedString {
        let output = NSMutableAttributedString()
        if let prefix {
            output.append(prefix)
            output.append(NSAttributedString(string: "\n\n", attributes: captionAttributes))
        }
        output.append(originalBlock)
        output.append(NSAttributedString(string: "译文", attributes: captionAttributes))
        output.append(NSAttributedString(string: "\n", attributes: captionAttributes))
        output.append(translation)
        return output
    }

    /// 「原文 / 译文」标签：比正文小一号、次要色，承担分区作用但不抢正文
    private static var captionAttributes: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: CTKFont.badge, weight: .semibold),
            .foregroundColor: NSColor.tertiaryLabelColor,
        ]
    }

    /// 原文正文：与正文同字号但用次要色——对照时视线仍落在下方译文上
    private static var originalAttributes: [NSAttributedString.Key: Any] {
        [
            .font: NSFont.systemFont(ofSize: MarkdownRenderer.fontSize),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
    }
}
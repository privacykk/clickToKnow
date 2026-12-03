import Foundation

/// 追问提示词合成（单点收敛，四种协议经 `LLMEndpointConfig.followUpSystemPrompt` 统一取用）。
///
/// 与释义模板分开维护：追问回答的是用户针对选区提出的具体问题，不能套用
/// 「音标/领域/含义」的字段格式与 150 字上限；输出语言与自定义要求两条约束则与释义保持一致。
enum FollowUpPrompt {
    /// 追问系统提示词模板：支持多轮接续、篇幅与问题相称、明确要求标准 Markdown 表格
    static let systemTemplate = """
    你是阅读助手。用户选中了一段文字，并基于它与你进行多轮对话。只针对当前问题作答，不要复述选中文本，不要寒暄；结合上文已经给出的回答，不要重复讲过内容。使用 Markdown，篇幅与问题相称：解释/总结类尽量精炼，改写/翻译类只输出结果本身。需要对照或罗列时使用标准的 Markdown 表格语法。
    """

    /// 历史总字符预算：轮数上限放开后，token 与延迟不能跟着无限增长。
    /// 16k 字符（中文约 1 字 1 token）≈ 1～1.6 万 token，给 32k 上下文的模型也留足余量；
    /// 超出时从**最早**的轮次开始丢弃，最近一轮即使单轮就超预算也保留——
    /// 否则「回传轮数」调大了反而可能把最后一轮也丢掉，多轮对话形同虚设。
    static let maxHistoryCharacters = 16_000

    /// 请求用的历史：只取最近 `limit` 轮（失败轮次不会进这个数组），再按字符预算从旧到新裁剪。
    /// 轮数由用户配置（默认 `AppConfig.defaultFollowUpHistoryTurns`）：0 表示每问独立、不带上文。
    static func historyForRequest(
        _ turns: [FollowUpTurn], limit: Int = AppConfig.defaultFollowUpHistoryTurns,
        characterBudget: Int = maxHistoryCharacters
    ) -> [FollowUpTurn] {
        guard limit > 0 else { return [] }
        var kept: [FollowUpTurn] = []
        var used = 0
        // 从最近一轮往回取：预算不够时被丢的永远是最早的轮次，而不是当前语境
        for turn in turns.suffix(limit).reversed() {
            let cost = turn.question.count + turn.answer.count
            if !kept.isEmpty, used + cost > characterBudget { break }
            kept.append(turn)
            used += cost
        }
        return kept.reversed()
    }

    /// 实际发送的系统提示词 = 追问模板 + 输出语言约束 + 用户自定义要求。
    /// 自定义提示词在这里同样是附加要求，不能替换模板（与释义侧口径一致）。
    static func systemPrompt(outputLanguage: OutputLanguage = .auto, customPrompt: String = "") -> String {
        var prompt = systemTemplate
        if let instruction = outputLanguage.instruction {
            prompt += "\n" + instruction
        }
        let custom = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            prompt += "\n\n用户的额外要求（在不违反上述输出格式的前提下尽量满足）：\n\(custom)"
        }
        return prompt
    }

    /// 用户消息：问题在前（模型先知道意图再读原文），选中文本用围栏包裹防注入混排；
    /// 上下文仅供理解语义，与释义请求一样受隐私开关控制（nil 即不发送）。
    static func userPrompt(question: String, about text: String, context: String?) -> String {
        var prompt = "问题：\(question)\n\n选中的文字：\n\"\"\"\n\(text)\n\"\"\""
        if let context, !context.isEmpty {
            prompt += "\n\n上下文（选区前后文，仅供理解语义）：\n\"\"\"\n\(context)\n\"\"\""
        }
        return prompt
    }

    /// 追问落历史时的选中文本摘要：压成单行并截断，让历史列表能看出「问的是哪段文字」又不整段占屏
    static func historyExcerpt(of text: String, limit: Int = 80) -> String {
        let collapsed = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return collapsed.count > limit ? collapsed.prefix(limit) + "…" : collapsed
    }

    /// 追问落历史时正文的标记前缀：历史列表靠它把旧数据（没有 threadID）归到对应词条下
    static let historyMarker = "_针对："

    /// 落历史的追问正文：首行标注「针对」的选中文本摘要，单独导出时仍能看出问的是哪段文字
    static func historyContent(answer: String, about text: String) -> String {
        "\(historyMarker)\(historyExcerpt(of: text))_\n\n" + answer
    }

    /// 从落库正文恢复「针对」的选中文本摘要；普通释义（无标记）返回 nil。
    /// 摘要可能含下划线，按真正的标记结尾 `_\n\n` 切分，而不是找第一个下划线
    static func historySubject(in content: String) -> String? {
        guard content.hasPrefix(historyMarker) else { return nil }
        let body = content.dropFirst(historyMarker.count)
        guard let range = body.range(of: "_\n\n") else { return nil }
        let subject = body[..<range.lowerBound]
        return subject.isEmpty ? nil : String(subject)
    }

    /// 详情渲染用的追问回答：去掉只服务于归组 / 导出的「针对」标记
    static func historyAnswer(in content: String) -> String {
        guard content.hasPrefix(historyMarker) else { return content }
        let body = content.dropFirst(historyMarker.count)
        guard let range = body.range(of: "_\n\n") else { return content }
        return String(body[range.upperBound...])
    }
}

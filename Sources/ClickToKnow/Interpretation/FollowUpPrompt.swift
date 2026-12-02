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

    /// 回传模型的最大历史轮数：再多也只是线性抬 token 与延迟，最近几轮已覆盖对话语境
    static let maxHistoryTurns = 8

    /// 请求用的历史：只取最近 `maxHistoryTurns` 轮（失败轮次不会进这个数组）
    static func historyForRequest(_ turns: [FollowUpTurn]) -> [FollowUpTurn] {
        Array(turns.suffix(maxHistoryTurns))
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
}

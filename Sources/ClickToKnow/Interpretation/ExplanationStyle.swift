import Foundation

/// 释义输出语言。`auto` 沿用各模板自身的语言规则（技术/通用为中文、翻译为双向互译）；
/// 显式语言对翻译模板是「目标语言」，对其余模板是「释义正文语言」。
/// rawValue 一旦发布不得修改（UserDefaults 持久化，且参与缓存键与历史指纹）。
enum OutputLanguage: String, CaseIterable, Identifiable {
    case auto, simplifiedChinese, english, japanese

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "跟随模板"
        case .simplifiedChinese: return "简体中文"
        case .english: return "English"
        case .japanese: return "日本語"
        }
    }

    /// 追加到非翻译模板系统提示词末尾的语言约束；auto 不追加。
    /// 翻译模板不走这里（目标语言直接写进翻译指令，见 `ExplanationStyle.systemPrompt`）。
    var instruction: String? {
        guard self != .auto else { return nil }
        return "无论词条与上下文为何种语言，释义正文一律使用\(title)输出；专有名词、代码与术语原文可保留。"
    }
}

enum ExplanationStyle: String, CaseIterable, Identifiable {
    case technical, general, translation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .technical: return "技术文档"
        case .general: return "通用阅读"
        case .translation: return "翻译"
        }
    }

    var prompt: String {
        switch self {
        case .technical: return LLMProviderSupport.systemPrompt
        case .general:
            return "解释选中的词语或短句，结合所给上下文选择最贴切的含义。使用中文，先给含义，再给一个简短用例。使用 Markdown，避免寒暄。"
        case .translation:
            return "仅翻译选中的文字。非中文翻译为简体中文，中文翻译为英语。根据上下文判断语义，保留专有名词、代码和原有结构。只输出翻译结果。"
        }
    }

    func userPrompt(term: String, context: String?) -> String {
        switch self {
        case .technical:
            return LLMProviderSupport.userPrompt(term: term, context: context)
        case .general, .translation:
            let request = self == .translation ? "请翻译选中文本" : "请解释选中文本"
            var prompt = "\(request)：\"\(term)\""
            if let context, !context.isEmpty {
                prompt += "\n\n上下文（仅供理解语义）：\n\"\"\"\n\(context)\n\"\"\""
            }
            return prompt
        }
    }

    /// 实际发送的系统提示词 = 模板 + 输出语言约束 + 用户自定义要求。
    /// 各协议 Provider 统一经 `LLMEndpointConfig.systemPrompt` 取用，保证行为一致。
    /// - 翻译模板 + 显式语言：目标语言直接替换模板里的双向互译规则；
    /// - 其余模板 + 显式语言：在模板末尾追加正文语言约束；
    /// - 自定义提示词是**附加要求**而非替换模板，保住输出格式契约（Markdown、篇幅）。
    func systemPrompt(outputLanguage: OutputLanguage = .auto, customPrompt: String = "") -> String {
        var prompt: String
        if self == .translation, outputLanguage != .auto {
            prompt = "仅翻译选中的文字。将选中文本翻译为\(outputLanguage.title)。根据上下文判断语义，保留专有名词、代码和原有结构。只输出翻译结果。"
        } else {
            prompt = self.prompt
            if let instruction = outputLanguage.instruction {
                prompt += "\n" + instruction
            }
        }
        let custom = customPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            prompt += "\n\n用户的额外要求（在不违反上述输出格式的前提下尽量满足）：\n\(custom)"
        }
        return prompt
    }
}

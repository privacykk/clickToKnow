import Foundation

/// 追问面板上的快捷提示词：按钮文案 + 实际发给模型的指令。
/// 文案只负责短、可扫读；提示词才是发送内容，两者分离才能让按钮简洁而指令完整。
struct FollowUpShortcut: Codable, Equatable, Identifiable {
    /// 唯一标识；编辑弹窗以此区分「改了哪一条」，避免同名文案互相覆盖
    var id: UUID
    /// 按钮文案（如「解释这段内容」）
    var title: String
    /// 点击按钮后填入输入框的指令
    var prompt: String

    init(id: UUID = UUID(), title: String, prompt: String) {
        self.id = id
        self.title = title
        self.prompt = prompt
    }

    /// 首次使用（用户尚未自定义）时展示的默认四条，与产品截图一致
    static let defaultShortcuts: [FollowUpShortcut] = [
        FollowUpShortcut(
            title: "解释这段内容", prompt: "请解释这段内容：先一句话说明主旨，再逐点解释其中的关键概念。"
        ),
        FollowUpShortcut(title: "翻译这段内容", prompt: "请翻译这段内容：非中文译为简体中文，中文译为英语。只输出译文。"),
        FollowUpShortcut(title: "总结这段内容", prompt: "请用三句话总结这段内容的要点。"),
        FollowUpShortcut(title: "改写这段文字", prompt: "请改写这段文字，使表达更清晰简洁，保持原意。只输出改写后的版本。"),
    ]
}

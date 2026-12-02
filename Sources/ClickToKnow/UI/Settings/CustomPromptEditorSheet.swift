import SwiftUI

/// 自定义提示词编辑弹窗：释义偏好里的多行文本编辑统一走这里，
/// 与 API 配置编辑同一交互约定（列表页只展示摘要，字段编辑进弹窗）。
/// 草稿为本地 @State，点「保存」才写 AppConfig——沿用按次读取即生效机制，无需重启。
@MainActor
struct CustomPromptEditorSheet: View {
    /// 保存成功回调（弹窗自行关闭），父视图据此刷新摘要与提示
    private let onSaved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    /// 清空草稿的二次确认（清除类动作统一红色 + 确认）
    @State private var confirmingClear = false

    init(onSaved: @escaping () -> Void) {
        self.onSaved = onSaved
        _draft = State(initialValue: AppConfig.shared.customPrompt)
    }

    /// 超出上限时禁止保存（AppConfig 写入侧还会截断兜底）
    private var isOverLimit: Bool { draft.count > AppConfig.customPromptLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: CTKSpacing.l) {
            Text("自定义提示词")
                .font(.headline)
            Text("作为额外要求附加在所选释义模板之后，不会替换模板。例如：面向初学者解释，多给一个例句。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            TextEditor(text: $draft)
                .font(.body)
                .frame(height: 120)
                .overlay(RoundedRectangle(cornerRadius: CTKRadius.small).stroke(.quaternary))

            HStack(spacing: 10) {
                Text("\(draft.count) / \(AppConfig.customPromptLimit)")
                    .font(.caption)
                    .foregroundStyle(isOverLimit ? Color.red : Color.secondary)
                if isOverLimit {
                    Text("超出字数上限，请精简后保存")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                Spacer()
                Button(role: .destructive) { confirmingClear = true } label: {
                    Label("清空", systemImage: "trash")
                }
                .destructiveActionStyle()
                .disabled(draft.isEmpty)
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    AppConfig.shared.customPrompt = draft
                    onSaved()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isOverLimit)
            }
        }
        .padding(20)
        // 与 API 配置 / 追问快捷词弹窗统一 520 宽
        .frame(width: 520)
        .confirmationDialog(
            "清空自定义提示词？",
            isPresented: $confirmingClear
        ) {
            Button("清空", role: .destructive) { draft = "" }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空并保存后，下次查询恢复模板默认行为。")
        }
    }
}
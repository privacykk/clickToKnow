import SwiftUI

/// 追问快捷提示词编辑弹窗：列表增删改排序，与 API 配置编辑同一交互约定。
/// 草稿为本地 @State，点「保存」才写 AppConfig；校验失败在弹窗内红字提示，不关闭。
@MainActor
struct FollowUpShortcutsEditorSheet: View {
    /// 行草稿：与持久化模型分离，取消时不留痕
    private struct Draft: Identifiable {
        let id = UUID()
        var title: String
        var prompt: String
    }

    /// 保存成功回调（弹窗自行关闭），父视图据此刷新摘要与提示
    private let onSaved: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [Draft]
    /// 校验错误（红）；保存成功提示由父页面给
    @State private var validationMessage: String?

    init(onSaved: @escaping (Bool) -> Void) {
        self.onSaved = onSaved
        _drafts = State(initialValue: AppConfig.shared.followUpShortcuts.map {
            Draft(title: $0.title, prompt: $0.prompt)
        })
    }

    private var isFull: Bool { drafts.count >= AppConfig.followUpShortcutsLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: CTKSpacing.l) {
            Text("追问快捷提示词")
                .font(.headline)
            Text("显示在「对选中内容提问」面板里：点一下把提示词填入输入框，可再修改后发送。最多 \(AppConfig.followUpShortcutsLimit) 条。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if drafts.isEmpty {
                Text("暂无快捷提示词。点「添加」新建，或「恢复默认」。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            }
            ForEach($drafts) { $draft in
                row($draft)
            }

            HStack(spacing: 10) {
                Button { drafts.append(Draft(title: "", prompt: "")) } label: {
                    Label("添加", systemImage: "plus")
                }
                .neutralActionStyle()
                .disabled(isFull)
                .help(isFull ? "已达上限 \(AppConfig.followUpShortcutsLimit) 条" : "新建一条快捷提示词")
                Button { drafts = FollowUpShortcut.defaultShortcuts.map { Draft(title: $0.title, prompt: $0.prompt) } } label: {
                    Label("恢复默认", systemImage: "arrow.counterclockwise")
                }
                .neutralActionStyle()
                .help("把下面的列表替换为内置的默认四条（保存后生效）")
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }

            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        // 与 API 配置 / 自定义提示词弹窗统一 520 宽：去掉两侧 20 内边距后仍有约 260pt 留给提示词列，
        // 160pt 文案列 + 排序/删除按钮放得下，占位提示不换行
        .frame(width: 520)
    }

    /// 单行：按钮文案 + 提示词 + 排序/删除
    private func row(_ draft: Binding<Draft>) -> some View {
        let index = drafts.firstIndex { $0.id == draft.wrappedValue.id }
        return HStack(alignment: .top, spacing: CTKSpacing.m) {
            TextField("按钮文案", text: draft.title)
                .frame(width: 160)
                .help("面板上显示的按钮文字")
            TextField("提示词（填入输入框的内容）", text: draft.prompt, axis: .vertical)
                .lineLimit(1...3)
                .help("点击按钮后填入提问输入框的内容")
            VStack(spacing: CTKSpacing.xs) {
                Button { move(index, by: -1) } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.plain)
                    .disabled(index == nil || index == 0)
                    .help("上移")
                Button { move(index, by: 1) } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.plain)
                    .disabled(index == nil || index == drafts.count - 1)
                    .help("下移")
            }
            Button(role: .destructive) { if let index { drafts.remove(at: index) } } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.red)
            .help("删除该条（取消弹窗可撤销）")
        }
    }

    private func move(_ index: Int?, by offset: Int) {
        guard let index, drafts.indices.contains(index), drafts.indices.contains(index + offset) else { return }
        drafts.swapAt(index, index + offset)
    }

    /// 保存前校验：文案与提示词都必填、文案不重复；通过后整体写入（规范化交给 AppConfig）
    private func save() {
        let titles = drafts.map { $0.title.trimmingCharacters(in: .whitespaces) }
        if let index = titles.firstIndex(where: { $0.isEmpty }) {
            validationMessage = "第 \(index + 1) 条的按钮文案为空，请填写或删除该条。"
            return
        }
        if let index = drafts.firstIndex(where: { $0.prompt.trimmingCharacters(in: .whitespaces).isEmpty }) {
            validationMessage = "第 \(index + 1) 条的提示词为空，请填写或删除该条。"
            return
        }
        let duplicates = Set(titles.filter { title in titles.filter { $0 == title }.count > 1 })
        if !duplicates.isEmpty {
            validationMessage = "按钮文案重复：\(duplicates.sorted().joined(separator: "、"))"
            return
        }
        let shortcuts = drafts.map { FollowUpShortcut(title: $0.title, prompt: $0.prompt) }
        AppConfig.shared.followUpShortcuts = shortcuts
        onSaved(shortcuts.isEmpty)
        dismiss()
    }
}

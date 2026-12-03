import SwiftUI

/// 数值输入解析（与视图分离，便于不启动 GUI 的单测覆盖收敛规则）。
enum NumericInput {
    /// 提交时把用户输入收敛成合法配置值：
    /// 空串 / 非数字保留原值（不把 0 或默认值悄悄写回去），越界取最近的边界。
    static func committedValue(from text: String, current: Int, range: ClosedRange<Int>) -> Int {
        guard let parsed = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return current }
        return min(max(parsed, range.lowerBound), range.upperBound)
    }
}

/// 可手输的数值设置行：标题 + 输入框 + 单位 + 步进器。
///
/// 之前只有 Stepper：把「回传对话轮数」从 8 调到 100 要点 92 下，交互不可用。
/// 这里把输入框与步进器并排——键入后按 ⏎ 或失焦提交，步进器只服务 ±step 的微调。
/// 提交才写配置：输入中途的空串 / 半截数字不会触发持久化，也避免上下文长度那种
/// 「每敲一个键就广播清缓存」的副作用。
struct NumericSettingField: View {
    let title: String
    /// 单位（如「轮」「字」），仅展示
    let unit: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step: Int = 1

    /// 输入框的文本缓冲；与 `value` 只在提交/步进时同步
    @State private var text: String
    @FocusState private var isFocused: Bool

    init(title: String, unit: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int = 1) {
        self.title = title
        self.unit = unit
        self._value = value
        self.range = range
        self.step = step
        self._text = State(initialValue: String(value.wrappedValue))
    }

    var body: some View {
        HStack(spacing: CTKSpacing.m) {
            Text(title)
            Spacer()
            TextField("", text: $text)
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 72)
                .focused($isFocused)
                .onSubmit(submitAndResignFocus)
                .onChange(of: isFocused) { focused in
                    // 点别处 / 切 Tab 也算「输完了」，不能要求用户一定按 ⏎
                    if !focused { commit() }
                }
            Text(unit)
                .foregroundStyle(.secondary)
            Stepper("", value: stepperBinding, in: range, step: step)
                .labelsHidden()
        }
        .onChange(of: value) { newValue in
            // 外部改动（切页重新读取、程序化收敛）同步回输入框；正在编辑时不打断用户
            guard !isFocused else { return }
            text = String(newValue)
        }
    }

    /// 步进器直接改值并同步文本；边界由 Stepper 的 `in:` 约束
    private var stepperBinding: Binding<Int> {
        Binding(
            get: { value },
            set: { newValue in
                value = newValue
                text = String(newValue)
            }
        )
    }

    private func commit() {
        value = NumericInput.committedValue(from: text, current: value, range: range)
        text = String(value)
    }

    /// ⏎ 提交后主动收焦点：只写值不收焦点的话，输入框会一直停在编辑态
    /// （焦点环 + 全选高亮挂着），看起来像「还没生效」。
    /// 收焦点必须推迟到下一轮 runloop：此刻键事件仍在字段编辑器里，
    /// 同一轮改 `isFocused` 会被后续的字段编辑状态覆盖回去。
    private func submitAndResignFocus() {
        commit()
        DispatchQueue.main.async { isFocused = false }
    }
}

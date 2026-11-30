import SwiftUI

/// 设置中心统一的按钮语义配色：颜色跟着动作性质走，让用户一眼分清
/// 「哪个是主操作、哪个随便点、哪个要小心」——
/// - 主动作（保存 / 启用 / 添加）：系统强调色实心 `.borderedProminent`
/// - 中性动作（取消 / 跳转 / 测试 / 拉取）：`.bordered` 描边
/// - 修复 / 授权（恢复异常状态）：橙色实心，醒目但不是危险
/// - 危险动作（清除 / 删除）：红色描边，且必须搭配二次确认框
extension Button {
    /// 修复 / 授权类主动作：橙色实心（覆盖安装后最需要的动作）
    func repairActionStyle() -> some View {
        buttonStyle(.borderedProminent).tint(.orange)
    }

    /// 危险动作：红色描边。调用方必须配套 confirmationDialog 二次确认。
    func destructiveActionStyle() -> some View {
        buttonStyle(.bordered).tint(.red)
    }

    /// 中性动作：描边按钮，与主操作拉开视觉层级
    func neutralActionStyle() -> some View {
        buttonStyle(.bordered)
    }
}
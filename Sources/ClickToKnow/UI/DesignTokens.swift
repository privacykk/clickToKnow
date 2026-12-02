import AppKit
import SwiftUI

/// 界面设计常量：字号 / 间距 / 圆角 / 颜色 / 动画 / 时长集中在此，
/// 设置页、历史窗口与 AppKit 面板共用同一份数值，改样式只改一处。
///
/// 只收录在多个文件里重复出现的值；只出现一次的字面量留在原地，
/// 不为它硬造 token（否则 token 名会变成「换个地方写字面量」）。

/// 字号（pt）。SwiftUI 侧用 `.font(.system(size:))`，AppKit 侧用 `NSFont.systemFont(ofSize:)`。
enum CTKFont {
    /// 弹窗 / 面板标题（半粗）
    static let title: CGFloat = 15
    /// 正文
    static let body: CGFloat = 14
    /// 次要说明文字
    static let secondary: CGFloat = 12
    /// 徽标 / 胶囊小字
    static let badge: CGFloat = 11
    /// 结论卡 / 空态图标
    static let cardIcon: CGFloat = 24
    /// 快捷键页当前绑定（大号）
    static let hotkeyLarge: CGFloat = 22
    /// 快捷键页待应用 / 状态页热键（小号）
    static let hotkeySmall: CGFloat = 15

    /// AppKit 用的 NSFont（常规字重）
    static func nsFont(_ size: CGFloat) -> NSFont { NSFont.systemFont(ofSize: size) }
}

/// 圆角半径（pt）
enum CTKRadius {
    /// 卡片 / 弹窗容器
    static let card: CGFloat = 12
    /// 输入框 / 按钮 / 搜索框
    static let control: CGFloat = 8
    /// 列表行 / 来源徽标
    static let small: CGFloat = 6
}

/// 间距（pt）：padding / HStack·VStack spacing 的统一档位。
/// 只替换与档位数值完全相等的字面量；不在档位内的值（如 20）保留原值不硬凑。
enum CTKSpacing {
    /// 极小间隙：图标与文字、行内元素微调
    static let xs: CGFloat = 2
    /// 小间隙：胶囊内图标与文字
    static let s: CGFloat = 4
    /// 常规间隙：表单行内、按钮组
    static let m: CGFloat = 8
    /// 中等间隙：卡片内边距、分组间距
    static let l: CGFloat = 12
    /// 大间隙：区块间距
    static let xl: CGFloat = 16
    /// 超大间隙：详情页外边距
    static let xxl: CGFloat = 24
}

/// 颜色（SwiftUI `Color`，需要 NSColor 的地方自行映射）
enum CTKColor {
    /// 告警横幅底色（橙）
    static let warningBackground = Color.orange.opacity(0.12)
    /// 悬停行 / 胶囊的浅底
    static let hoverFill = Color.primary.opacity(0.05)
    /// 选中行底色
    static let selectedFill = Color.accentColor.opacity(0.18)
    /// 收藏星标色：与 ResultPopover 的 `NSColor.systemYellow` 用同一份系统动态色（随明暗外观变化），
    /// 不用 `Color.yellow`（固定色值，暗色模式下偏亮且与弹窗不一致）
    static let favorite = Color(NSColor.systemYellow)
}

/// 动画时长（秒）
enum CTKAnimation {
    static let quick: Double = 0.15
    static let normal: Double = 0.2
}

/// 行为时长
enum CTKDuration {
    /// 历史窗口底部提示的停留时间
    static let notice: TimeInterval = 3
    /// 历史搜索防抖
    static let searchDebounce: TimeInterval = 0.15
    /// 释义弹窗「已复制」反馈的恢复时间
    static let copiedFeedback: TimeInterval = 1.5
}

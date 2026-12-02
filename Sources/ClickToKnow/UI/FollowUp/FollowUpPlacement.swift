import AppKit

/// 面板定位算法（纯函数，单测覆盖）：优先贴在释义弹窗右侧顶对齐，放不下改到左侧，
/// 再放不下落到下方；三种情况最后整体 clamp 进屏幕可视区。
enum FollowUpPlacement {
    /// 面板与释义弹窗的间距、与屏幕边缘的留白
    static let gap: CGFloat = 12
    static let screenInset: CGFloat = 8

    static func origin(size: NSSize, anchor: NSRect, screen: NSRect) -> NSPoint {
        var x = anchor.maxX + gap
        var y = anchor.maxY - size.height
        if x + size.width > screen.maxX - screenInset {
            x = anchor.minX - gap - size.width
        }
        if x < screen.minX + screenInset {
            x = anchor.minX
            y = anchor.minY - gap - size.height
        }
        x = min(x, screen.maxX - size.width - screenInset)
        y = min(y, screen.maxY - size.height - screenInset)
        x = max(x, screen.minX + screenInset)
        y = max(y, screen.minY + screenInset)
        return NSPoint(x: x, y: y)
    }
}

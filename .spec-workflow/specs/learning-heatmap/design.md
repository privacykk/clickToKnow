# Design Document — 学习活跃度热力图

## Overview

本设计复用 `HistoryStore.entries` 与历史窗口现有通知链路，增加一个纯值统计模型和一个 SwiftUI 页面。数据只读，不写 SQLite，不增加配置项，也不引入第三方图表库。

## Architecture

```text
HistoryStore.entries
        │（HistoryView.reload 唯一入口）
        ▼
HistoryActivity（纯 Foundation，一次性派生）
        │ days / weeks / months / summary / recordsByDay
        ▼
HeatmapView（年度导航 + 网格 + 摘要 + 日清单）
        │ onOpenEntry
        ▼
HistoryView（清筛选 → 未筛选 HistoryListing 找线程 → 手动 selection）
```

## 数据模型

新增 `UI/History/HistoryActivity.swift`：

- `Day`：本地自然日起点、活动次数、强度等级、是否未来日期；以 `Date` 作为稳定 id。
- `Week`：7 个位置，年初/年末不足一周的位置使用 nil 占位，保证列对齐。
- `MonthLabel`：月份标题及所在周列下标。
- `Summary`：总活动数、活跃天数、最长连续天数、单日最高活动数。
- `HistoryActivity`：输入 entries/year/calendar/now，一次遍历建立按日索引，再生成最多 53 周和摘要；提供 `entries(on:)` 新到旧读取。

生产日历使用 `Calendar.current` 的时区与区域，并固定 `firstWeekday = 2`。测试注入 Gregorian + GMT，避免宿主时区影响断言。统计只遍历一次 entries，后续仅处理当年最多 366 天。

## 页面布局

新增 `UI/History/HeatmapView.swift`：

1. 顶部：标题、保留数据说明、上一年/下一年按钮和年份。
2. 摘要：四张等宽卡片。
3. 图表：星期标签 + 横向 ScrollView；周列使用固定宽度与间距，每月标签按周列定位。
4. 图例：复用相同颜色映射。
5. 日清单：固定标题、日期、数量和记录行；记录行是 Button，便于键盘与辅助功能操作。

有效日期格使用 Button，保证 focus 与 accessibility；未来日期和年初/年末空白只使用占位视图。单元格用系统强调色不同透明度，零活动用系统控件底色，选中用强调色描边。

## 历史窗口集成

`HistoryView` 持有页面枚举和 `@State` 当前页，分段 Picker 固定在正文顶部；实机发现 AppKit 壳窗口的 `.principal` 工具项不渲染，因此不依赖工具栏桥接提供页面入口。主体按页显示现有 `NavigationSplitView` 或 `HeatmapView`。侧栏、导出、清空与 ⌘F 仅在历史页出现。

两个页面共享 HistoryView 已有的 entries、加载/阻塞状态及 `reload()`，HeatmapView 不直接访问 `HistoryStore.shared`，避免第二份数据副本与重复通知订阅。

## 日记录跳转

HeatmapView 通过闭包把 `HistoryEntry` 回传 HistoryView。HistoryView 以全部 entries 创建未筛选 `HistoryListing`，查找 `thread.entries` 含目标 id 的线程：

1. 取消搜索防抖并清关键词、来源和收藏筛选。
2. 重建未筛选 listing。
3. 手动写 `selection = thread.id` 并切回历史页。
4. 让既有列表滚动/详情逻辑继续工作，不引入第二套选中机制。

## 状态与边界

- 空库：显示空态，不显示误导性的全年零活跃摘要。
- 加载：显示进度，不提前把未知数据当零。
- 阻塞：显示错误与“重新加载”，调用 `HistoryStore.retryPreparation()`。
- 当前年未来日期：占位、无次数、不可点击。
- 数据变化：保持当前年份；选中日仍存在则保留，否则按当前年/往年默认规则校正。
- 窗口尺寸：沿用现有 900×580 和最小尺寸，通过双向滚动适配，不改窗口契约。

## 测试策略

纯逻辑全部放入 HistoryActivityTests，不启动 NSApplication。GUI 验收覆盖分段切换、年度导航、最近周定位、日清单跳转、新增/删除刷新、亮暗色、窗口缩放、键盘和 VoiceOver。

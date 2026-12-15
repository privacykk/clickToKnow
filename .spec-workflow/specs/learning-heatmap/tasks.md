# Tasks Document — 学习活跃度热力图

> 对应 R1 统计 / R2 热力图 / R3 详情跳转 / R4 状态与验证。

## 写范围

| 任务 | 文件 | 说明 |
| --- | --- | --- |
| T1 | `UI/History/HistoryActivity.swift`（新增） | 年度统计、周/月布局、强度与摘要 |
| T2 | `Tests/ClickToKnowTests/HistoryActivityTests.swift`（新增） | 纯模型边界测试 |
| T3 | `UI/History/HeatmapView.swift`（新增） | 年度热力图与日记录清单 |
| T4 | `UI/History/HistoryView.swift` | 页面切换、共享状态、详情跳转 |
| T5 | `README.md`、`AGENTS.md`、本目录 | 功能与长期约束同步 |

**零改动清单：** `HistoryDatabase.swift`、`HistoryStore.swift`、`HistoryEntry.swift`、`HistoryWindowController.swift`、`HistoryFilter.swift`、缓存与指纹版本。

## 执行步骤

- [x] T1：实现一次性派生的 `HistoryActivity`，固定周一与五档强度。
- [x] T2：覆盖同日累计、时区、周布局、跨年、闰年、未来日期、摘要和日记录排序。
- [x] T3：实现年度导航、摘要卡、热力网格、图例、状态与日清单。
- [x] T4：接入历史窗口分段切换与共享刷新，完成追问所属线程跳转。
- [x] T5：更新用户文档与项目约束，运行构建、全量测试和本机打包。

## 自动化验证记录

- `swift build`：通过。
- `swift test`：563 项测试、0 失败，1 项性能基准默认跳过；本轮新增 10 项测试。
- `git diff --check`：无问题。
- `ARCHS=arm64 ./Scripts/package.sh`：通过，使用本机固定签名身份「ClickToKnow Local Signing」，DMG 校验通过。
- 分发件：`dist/ClickToKnow-0.2.1-20261215-133537.dmg` 与 `dist/ClickToKnow-0.2.1-20261215-133537.zip`。
- 入口回归：实机发现 `.principal` 分段控件未渲染，已改为正文顶部固定切换器并重新通过上述构建、测试与打包。
- 修复包已覆盖安装并重启，运行版本核对为 `0.2.1-20261215-133537`；以下实机验收仍待用户确认。

## 实机验收清单

1. 菜单栏“历史记录…”打开后可切到“学习热力图”，⌘Y 行为不变。
2. 当前年定位最近日期；年度前后切换、闰年和未来日期表现正确。
3. 新增释义/追问、删除词条、清空历史后计数与清单即时刷新。
4. 历史搜索、来源和收藏筛选不改变热力图；点击日记录能回到正确线程。
5. 空库、加载失败、亮暗色、窗口缩放、双向滚动、键盘与 VoiceOver 正常。

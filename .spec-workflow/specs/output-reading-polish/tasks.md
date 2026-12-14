# Tasks Document — 输出期交互与翻译原文对照

> 对应需求见 `requirements.md`（R1 输出期不误关 / R2 原文对照 / R3 验证）。两项都是“展示层”改动，零网络、零缓存语义变化。

## 写范围边界

| 任务 | 文件 | 说明 |
| --- | --- | --- |
| T1 | `UI/ResultPopover.swift` | 输出中标记 + `shouldDismiss` 纯判定；`showLoading` 置真、`show` / `close` 置假 |
| T2 | `Config/AppConfig.swift` | `showsTranslationOriginal`（默认 true，纯 UI 开关不广播） |
| T3 | `UI/TranslationPresentation.swift`（新增） | 长文本门槛判定、原文块、原文/译文/历史提示组合排版 |
| T4 | `App/AppDelegate.swift` | 查询开始时算一次原文块；缓存命中 / 流式 / 最终结果 / 历史复用四条路径接入 |
| T5 | `UI/Settings/LLMSettingsTabView.swift` | 释义偏好新增「翻译时显示原文」开关与说明 |
| T6 | `Tests/ClickToKnowTests/PopoverDismissPolicyTests.swift`、`TranslationPresentationTests.swift`（新增） | 纯判定与展示规则单测 |
| T8 | `UI/History/HistoryListing.swift`、`UI/History/HistoryView.swift` | 长文本词条：紧凑标题 + 可折叠原文块 + 复制原文 |
| T9 | `Tests/ClickToKnowTests/HistoryListingTests.swift` | 长文本标题规则的单测 |
| T7 | `README.md`、`AGENTS.md`、`docs/optimization-backlog.md`、本目录 | 文档收尾 |

**零改动清单：** `InterpretationCache` / `QueryFingerprint`（不进键、不升版本）、`HistoryStore`（仍只存译文）、Provider 层（不新增请求参数）、`MarkdownRenderer` / `MarkdownDocument`（只被复用，不改语义）。

## 契约常量

```swift
// 输出中标记（ResultPopover 私有状态，由 showLoading / show / close 维护）
isReceivingOutput: Bool

// 点外部关闭纯判定（nonisolated static，单测直接调用）
ResultPopover.shouldDismiss(
    isPinned: Bool, isReceivingOutput: Bool, companionHoldsOpen: Bool,
    clickedWindowNumber: Int, panelWindowNumber: Int, companionWindowNumbers: [Int]
) -> Bool

// 原文对照
TranslationPresentation.originalDisplayMinLength = 30   // 或含换行
"showsTranslationOriginal"                              // Bool，默认 true，不广播
```

## 执行记录

1. **T1**：`ResultPopover` 新增 `isReceivingOutput`；`showLoading` 置真、`show`（结果 / 失败提示 / 历史复用）与 `close` 置假；点外部判定抽成 `shouldDismiss` 纯函数，输出中直接不关，`Esc` 与关闭按钮不受影响。
2. **T2**：`AppConfig.showsTranslationOriginal` 默认 `true`；写入只落 UserDefaults，不广播（与 `showsFollowUpPrompt` 同属纯 UI 开关）。
3. **T3**：`TranslationPresentation`：`showsOriginal(enabled:style:usesLLM:original:)` 四条件判定（翻译模板 + LLM + 开关 + ≥30 字或含换行）；`originalBlock` 生成「原文」标签 + 次要色正文；`compose` 按「前缀说明 → 原文 → 译文」排序。
4. **T4**：`AppDelegate.handleSelectedText` 查询开始时算一次 `showsOriginal` / `originalBlock`，后续缓存命中、流式增量、最终结果与历史复用共用；`show` 改为接收已排版的 `display`，复制 / 朗读仍读 `result`（只含译文）。
5. **T5**：释义偏好「输出语言」下方新增开关，帮助文案说明门槛与「短词由标题行承担」。
6. **T6**：`PopoverDismissPolicyTests`（6 项）与 `TranslationPresentationTests`（含配置键 3 项，共 8 项），全量 `swift test` **500 项通过**（1 项性能基准默认跳过）。
7. **T8**：`HistoryListing.Thread` 新增 `hasLongTitle`（含换行或 > 80 字）/ `compactTitle`（首行、空白压缩、80 字 + …）；历史详情标题与列表行标题改用紧凑预览，长文本完整原文收进「原文」块（默认 `lineLimit(4)`、展开状态按记录 id 记忆、可「复制原文」）；删除提示也用紧凑标题。
8. **T9**：`HistoryListingTests` 新增 4 项（短标题/80 字边界、超长单行压缩与省略号、多行取首行、Thread 派生属性）。全量 `swift test` **504 项通过**（1 项性能基准默认跳过）。
9. **T7**：README / AGENTS / 本地清单 / 本目录同步；重新打包覆盖安装。

## 实机验收清单

1. 长文翻译输出中点击别的窗口：弹窗保留、内容继续流式增长；结果落地后再点外部才关闭。
2. 加载态（非流式）点外部同样不关闭；`Esc` / 关闭按钮仍能立即取消。
3. 翻译一段长文：上方「原文」、下方「译文」，可滚动；短词翻译不出现原文块。
4. 关闭「翻译时显示原文」后，下一次翻译恢复只显示译文。
5. 历史里复用一条翻译记录：来源提示、原文、译文顺序正确；复制按钮只得到译文。
6. 钉住与追问面板常驻的既有豁免未受影响。
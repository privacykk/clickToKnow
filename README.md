# ClickToKnow

macOS 全局划词释义工具：选中文字 → 按快捷键 → 就地弹出**领域感知**释义（判断技术语境，`helm` 给 K8s 包管理器而非"舵"）。

## 常用命令

| 目的 | 命令 | 产物 / 说明 |
|---|---|---|
| 开发运行 | `swift run` | 见下文「运行」 |
| 单元测试 | `swift test` | 见下文「测试」 |
| 打包分发 | `./Scripts/package.sh` | `dist/ClickToKnow-<版本>.dmg` 和 `dist/ClickToKnow-<版本>.zip`，详见下文「打包与分发」 |
| 固定签名身份（一次性） | `./Scripts/make_signing_cert.sh` | 生成「ClickToKnow Local Signing」证书，覆盖安装不再丢辅助功能授权 |
| 卸载清理 | `./Scripts/uninstall.sh`（`--dry-run` 预演 / `--purge` 连历史数据库与 `.env` 一起删） | 移除 .app、配置 plist、全部配置的钥匙串密钥；默认保留历史数据库与备份，详见下文「卸载」 |

## 功能

- 全局快捷键（默认 `⌥⌘K`，**可自定义**）抓取前台应用选中文本
- **设置与状态中心**：状态总览、大模型、快捷键、隐私四个页签。状态总览可打开 GitHub 最新版本页面
- **授权失效能识别并一键修复**：覆盖安装换掉签名后，系统设置里条目仍在却失效（显示未授权），状态页/菜单栏点「修复授权」重建授权记录，不必手动移除条目再重新添加
- 无 AI Key 时用 macOS 系统词典兜底（`DCSCopyTextDefinition`）；Ollama 等**免密钥本地服务**填好 Base URL 与 Model 即可直接使用
- 配 Key 后调用 LLM 做领域感知释义，支持四种 API 协议：OpenAI Chat Completions（通义千问 / DeepSeek / 月之暗面 / Ollama …）、OpenAI Responses、Anthropic Messages、Gemini API；可保存**多套 API 配置**并一键切换，内置供应商预设、**模型目录拉取**与**连接测试**
- API Key 保存到**钥匙串**（全部配置聚合为一条条目，重装后**一次授权全部恢复**，不必挨个配置授权）。写入失败时可选择仅本次运行使用，退出后失效。
- NSPanel 悬浮窗就地展示：不抢焦点、半透明材质卡片跟随系统亮暗外观、顶部词条标题行（词条 + 来源徽标）、点击外部 / 超时 / `Esc` 关闭，关闭时自动取消在途请求；鼠标悬停期间暂停倒计时（长释义不会读到一半被关掉）；顶部握把或卡片空白处可**拖动移位**，拖动后流式内容只向下增长、不再被拉回选区
- **取词失败可见反馈**：未授权 / 安全输入态（密码框）/ 黑名单应用 / 空选择 / 超时分别给出可操作提示，不再静默无反应
- **结果操作**：弹窗可复制释义、朗读词条、钉住、收藏和重试。启用历史时可在历史页筛选收藏
- **对选中内容提问**（默认关闭，在「大模型 → 释义偏好」开启）：释义弹窗工具栏出现「提问」按钮，点开一个贴在弹窗旁的小面板，可就当前选中文本继续追问（解释 / 翻译 / 总结 / 改写…），回答流式显示，`⏎` 发送、`⇧⏎` 换行、`Esc` 关闭。面板可按住标题或卡片空白拖动；**默认常驻**（问完点别处不消失，可在「大模型 → 释义偏好 → 追问面板常驻」关掉，恢复点击外部即关）。面板上的**快捷提示词按钮可自定义**（文案 + 实际发送的提示词，最多 8 条，设置页弹窗增删改排序）。仅走大模型时可用（系统词典回答不了问题）；追问沿用释义的输出语言与自定义提示词约束；上下文同样受「发送选区前后文」隐私开关控制。每次追问回传最近 0–9999 轮已往问答（默认 8 轮，**可手输**，0 = 每问独立），并受 16000 字符预算保护：超出时从最早轮次丢弃、最近一轮始终保留，token 不会随设置值膨胀；可在「大模型 → 释义偏好」调整。追问结果写入生词本（标题为问题），但**不参与缓存与历史复用**，不会污染词条释义
- **释义模板**：技术文档、通用阅读和中英翻译适用于四种大模型协议；技术模板按音标/拼音（中文仅多音字/生僻字）、领域、含义、相关术语四字段逐字段限长输出；**输出语言**可选跟随模板 / 简体中文 / English / 日本語（对翻译模板即目标语言），还可附加**自定义提示词**（额外要求，不替换模板，上限 500 字）
- **AX 直读为主路径**：不碰剪贴板、对禁复制应用有效，弹窗贴选区（而非鼠标）展示，选区前后文随查询发送（LLM 领域判断更准），**前后文长度可配**（隐私页 0–2000 字，默认各 200 字）；未实现 AX 的应用自动回退模拟 ⌘C
- **SSE 流式输出**：四种协议均支持边收边显示。代理仅支持整包响应时，可在「大模型」关闭流式输出
- **进程内查询缓存**：同一词条（含供应商 + 模型指纹）重复查询零延迟零费用
- **历史记录（生词本）**：查询自动落盘到本机 **SQLite**（`history.sqlite3`，默认保留 500 条，可选 100 / 500 / 1,000 / 5,000），菜单栏「历史记录…」或快捷键 `⌘Y` 打开，按日分组浏览（日期色带标题：每个日期一个色相、带条数与折叠箭头，点击可折叠/展开，悬停小手光标），支持关键词搜索（`⌘F` 聚焦）、来源筛选与收藏星标筛选；同一词条的多轮追问**归入该词条一行**（行内显示「N 轮追问」，旧数据按正文「针对」标记自动归组），详情页展示释义卡片与完整追问对话，可单独收藏 / 删除词条或某一轮追问；单条删除与清空确认，可按当前筛选导出 CSV / Anki TSV。旧版 `history.json` 在升级时一次性导入并归档，不丢记录
- **历史复用**：内存缓存未命中时，条件完全一致（词条、前后文、来源、端点、模型、释义模板、输出语言、自定义提示词）的本地历史释义直接显示并标注「来自本地历史」，不再请求网络；「重新查询」绕过两层缓存。删除 / 清空历史会同时让对应内存缓存失效
- **存储可见可控**：隐私设置显示历史数据库位置、记录数、实际占用与备份占用，可「在 Finder 中显示」；区分「清空记录」与「回收磁盘空间」（`VACUUM`），可单独清理迁移备份与损坏备份
- **隐私设置**：查询可切换为仅用系统词典，也可关闭读取及发送选区前后文、停止记录历史或清空历史（可只清非收藏、调整保留条数、回收磁盘空间）。禁止取词的应用支持**直接选择 .app**（读显示名与 Bundle ID，列表优先显示可读名称），也可手填 Bundle ID；内置密码管理应用始终受保护
- 菜单栏**暂停取词**开关（投屏 / 演示 / 输密码场景）与**开机自启**开关（SMAppService，打包为 .app 后生效）
- **程序坞图标可隐藏**：「快捷键」页「在程序坞中显示应用图标」关掉后，应用不再占用程序坞与 ⌘Tab，只留菜单栏图标（设置 / 历史记录 / 退出都在那里），切换立即生效、无需重启
- 分级日志（os.Logger，`log show --predicate 'subsystem == "ClickToKnow"'`）与**诊断信息导出**（状态页，脱敏）
- 选词抓取后自动恢复用户原有剪贴板（⌘C 兜底路径）；安全输入态（密码框聚焦）主动跳过抓取；**交付前再复核一次**：等待期间切换应用、进入安全输入或把目标加入禁止名单，本次结果都不交付
- 剪贴板兜底期间用户自己按了 ⌘C：区分合成复制与手动复制，不把用户刚复制的内容当选词查询，也不覆盖它
- 加载态不排自动关闭倒计时：慢速流式查询（30–40 秒持续返回增量）不会被 25 秒兜底关掉并取消请求；手动关闭仍然立即取消

## 运行

```bash
swift run
```

> 构建依赖 Xcode 的 SwiftUI 宏插件。若 `xcode-select` 指向 CommandLineTools，会报
> `external macro implementation type 'SwiftUIMacros.StateMacro' could not be found`；
> 先 `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` 再运行即可
> （`Scripts/package.sh` 已自动切换）。

启动即打开「设置与状态中心」主窗口，默认 Dock 与菜单栏（放大镜图标）同时存在。关闭窗口后点 Dock 图标或菜单栏「设置…」可重新唤起。不想让应用一直占着 Dock，可在「快捷键」页关掉「在程序坞中显示应用图标」，之后只能从菜单栏图标进入。启动时若未授权，会引导到「系统设置 → 隐私与安全 → 辅助功能」勾选本程序。授权结果在「状态总览」页实时可见。

## 测试

```bash
swift test
```

覆盖键码翻译、密钥掩码、预设反查、快捷键持久化与连接测试分类（网络经 URLProtocol mock，不发真实请求）；密钥隔离与回退归属、缓存键（来源 / 上下文 / 大小写）、查询代际失效、流式增量合并、自动关闭悬停冻结、取词事务（互斥释放时机 / 目标切换）、错误正文脱敏均由可注入替身覆盖，不触碰真实钥匙串、剪贴板与辅助功能授权。追问功能覆盖配置持久化与广播边界、提示词合成、四种协议的追问请求体（整包 / SSE）与装配、面板定位与「按住不关闭」状态机；历史线程归组（显式 `threadID`、旧数据标记兜底、删除级联）与 v1 → v2 结构升级亦有覆盖。

## 打包与分发

一条命令将 **DMG / zip 双格式分发件**输出到 `dist/`。打包所用的 `.app` 在临时目录中组装并于脚本退出时清理。

```bash
./Scripts/package.sh          # → dist/ClickToKnow-<版本>.dmg（拖入 Applications 安装布局）
                              #   dist/ClickToKnow-<版本>.zip
```

脚本完成：release 构建（默认 arm64 + x86_64 双架构 lipo 合并，`ARCHS=arm64` 可只出单架构）→ bundle 组装（`Info.plist`、程序化生成的图标）→ 代码签名 → `ditto` 压缩 zip → `hdiutil` 生成 DMG（内含 Applications 快捷方式，打开即可拖拽安装）。`VERSION` / `BUNDLE_ID` / `SIGN_IDENTITY` / `NOTARIZE` / `ARCHS` 等均可用环境变量覆盖（见脚本头部注释）。

### 两种分发形态

| 形态 | 命令 | 用户体验 |
|---|---|---|
| Ad-hoc 签名（默认，无需账号） | `./Scripts/package.sh` | 首次打开需手动放行一次（见下方安装说明） |
| Developer ID + 公证（需 Apple 开发者账号） | `SIGN_IDENTITY="Developer ID Application: 姓名 (TEAMID)" NOTARIZE=1 ./Scripts/package.sh` | 双击直接安装，无任何提示 |

公证前需一次性存储凭据：`xcrun notarytool store-credentials notarytool --apple-id you@example.com --team-id TEAMID`。

### 本机固定签名身份（解决覆盖安装后辅助功能授权失效）

系统把辅助功能授权按**代码签名要求（csreq）**记录：ad-hoc 签名的要求就是二进制 cdhash，每重新打包一次 cdhash 就变一次，于是系统设置列表里还留着 ClickToKnow 条目、开关甚至仍是勾选态，但 `AXIsProcessTrusted()` 返回 false——只能移除后重新添加才会重新写入授权。

一次性生成一张本机自签名证书即可根治（证书不变 → 授权要求不变 → 覆盖安装无需重授权）：

```bash
./Scripts/make_signing_cert.sh   # 生成并信任「ClickToKnow Local Signing」（可能需要输入登录密码）
./Scripts/package.sh             # 之后自动使用该身份签名
```

> 该证书只在本机受信任：自己覆盖安装后**辅助功能授权**完全免重授；分发给他人仍需「仍要打开」放行（想彻底免提示只能用 Developer ID + 公证）。
> 已安装的旧 ad-hoc 版本换签名后需要重新授权**一次**，此后辅助功能授权不再失效。
>
> **钥匙串里的 API 密钥是另一套机制**：macOS 按二进制 cdhash 划分钥匙串条目的访问分区，本机自签名证书没有 Team ID，无法让分区跨版本稳定，因此**每次重新打包覆盖安装后都要再授权一次**（选「始终允许」）。授权入口有三处：菜单栏图标下拉的「API 密钥：需要授权访问钥匙串」、状态总览和大模型页的「授权访问密钥」。想彻底免除需用 Developer ID 证书签名（分区变为稳定的 Team ID）。

### 用户安装说明（ad-hoc 签名版）

1. 打开 `ClickToKnow-0.2.1.dmg`，把 `ClickToKnow.app` 拖入「Applications」（zip 版则解压后拖入）
2. **打开应用**。从项目的 GitHub Release 下载并确认来源后，若 macOS 提示无法验证开发者，到「系统设置 → 隐私与安全性」点「仍要打开」。
3. **全局划词**。按应用引导到「系统设置 → 隐私与安全性 → 辅助功能」启用 ClickToKnow。覆盖安装后如显示授权失效，可在「状态总览」点「修复授权」。
4. **大模型密钥**。每次升级（重新打包）后 macOS 都会要求重新授权一次钥匙串访问。若看到「需要授权访问钥匙串」，点菜单栏图标的「API 密钥：需要授权访问钥匙串」、或「大模型」页顶部横幅 / 「状态总览」的「授权访问密钥 / 一键授权密钥」。应用会先弹出一则操作指引，点「去授权」后在系统弹窗中选**「始终允许」**并输入登录密码，即可一次恢复全部配置；只点「允许」仅本次有效，下次启动仍会再问。授权前仍可使用系统词典。

### 卸载

直接把 `.app` 拖入废纸篓会**留下残留**：配置 plist、钥匙串里的 API Key（**每个 API 配置一条**，不是一条）、历史数据库 `history.sqlite3` 及其备份、辅助功能授权条目都不会随之删除。完整卸载方式二选一：

**一键脚本**（仓库内）：

```bash
./Scripts/uninstall.sh           # 默认：卸载应用与凭据，保留历史数据库与 ~/.clicktoknow
./Scripts/uninstall.sh --purge   # 彻底卸载：连历史数据库 / 备份与 ~/.clicktoknow 一起删
./Scripts/uninstall.sh --dry-run # 预演：逐条打印将执行的操作（含钥匙串目标账号），零副作用
```

`--all` 是 `--purge` 的旧名，仍然可用。

脚本的执行顺序是固定的（钥匙串必须在删 `.app` **之前**处理，条目的访问控制只信任原应用）：

1. 退出运行中的进程
2. 从 `defaults export ClickToKnow` 解析 `apiProfiles`，把每个配置的 `profile-<uuid>` 钥匙串条目**逐个删除并复验**，再删单配置时代的遗留账号 `apiKey`；解析不出配置时降级为只清遗留账号
3. 清 UserDefaults domain（`ClickToKnow` 与 `com.clicktoknow.app`）
4. 移除传统 `~/Library/LaunchAgents` 里的同名条目（本应用用 `SMAppService`，通常没有）
5. 删除 `.app`
6. 默认**保留** `~/Library/Application Support/ClickToKnow`（`history.sqlite3` 历史数据库、`history.migrated.json` 迁移备份、`history.corrupt-*.json` 损坏备份）与 `~/.clicktoknow`（`.env`）；`--purge` 才会删除整个数据目录

`--dry-run` 只打印：不会调用 `security` 写操作、不会 `defaults delete`、不会 `rm`。

脚本无法代劳、会列在结尾手动清单里的两项：

- **辅助功能授权**：TCC 数据库受 SIP 保护，无法脚本化删除（见下）
- **开机自启**：`SMAppService` 注册项没有公开 CLI 可注销（`sfltool dumpbtm` 需 root）。最干净的做法是卸载前先在 App 菜单里取消勾选「开机自启」；否则到 **系统设置 → 通用 → 登录项与扩展** 移除条目

**手动卸载**（仅有 DMG/zip 的用户，终端逐条执行）：

```bash
osascript -e 'tell application "ClickToKnow" to quit'   # 或先手动退出
# 钥匙串：每个 API 配置一条（account = profile-<uuid>），外加可能的遗留 account = apiKey
# 在「钥匙串访问」搜索 ClickToKnow 可看到全部条目；逐个删（省略 -a 时若匹配多条会报错）
security delete-generic-password -s ClickToKnow -a profile-<uuid>
security delete-generic-password -s ClickToKnow -a apiKey
defaults delete ClickToKnow            # 配置 suite（快捷键/凭据归属/API 配置列表）
defaults delete com.clicktoknow.app    # 系统自动写入的窗口状态等
rm -rf /Applications/ClickToKnow.app
rm -rf ~/Library/Application\ Support/ClickToKnow   # 历史数据库 history.sqlite3 与备份（想留就跳过这行）
rm -rf ~/.clicktoknow                  # 若按 README 创建过 .env
```

最后到 **系统设置 → 隐私与安全 → 辅助功能** 移除残留的 ClickToKnow 条目（TCC 数据库受 SIP 保护，无法脚本化删除；不删也无害，重装时会重新匹配）。

## 配置

菜单栏 → 「设置…」打开设置与状态中心：

| Tab | 内容 |
|---|---|
| 状态总览 | 顶部一句话结论（可用 / 差哪一步）+ 直达按钮；辅助功能权限（1s 实时刷新 + 直达系统设置）、快捷键绑定与注册状态、释义来源（可用 / 已配置但缺密钥 / 未配置）、API Key 掩码与来源、版本 / 可执行路径 |
| 大模型 | 「当前使用」结论卡 + 多套 API 配置列表（圆圈切换启用 / 点行或编辑弹窗修改 / 删除需确认），四种 API 协议（OpenAI Chat Completions / OpenAI Responses / Anthropic Messages / Gemini API），供应商预设一键填充，模型目录拉取选择，连接测试（成功返回耗时，失败分类展示原因），保存后立即生效。释义偏好：输出语言、自定义提示词（弹窗编辑）、「允许对选中内容提问」开关、追问面板常驻开关、追问回传轮数（可手输 0–9999，默认 8，按 16000 字符预算截断）与追问快捷提示词（弹窗增删改排序） |
| 快捷键 | 点击录制新热键（需至少含 ⌘ / ⌥ / ⌃ 之一）后先展示待应用组合、确认才生效；冲突自动回滚原绑定，支持恢复默认 `⌥⌘K`；「在程序坞中显示应用图标」开关（关掉后只剩菜单栏图标） |
| 隐私 | 仅用系统词典、向大模型发送选区前后文与**前后文字符数**（0–2000，默认各 200 字，0 = 不发送）、历史保存 / 复用 / 保留条数 / 清理、禁止取词的应用 |

### API Key

密钥读取优先级：**环境变量 → 钥匙串 → 遗留 UserDefaults 明文**（启动时自动迁移至钥匙串，幂等）。

#### `.env` 文件注入（优先级最高）

`.env` 已被 git 忽略，不会提交：

```bash
cp .env.example .env
# 编辑 .env，填入 CLICKTOKNOW_API_KEY=sk-...
```

> 注意：打包成 `.app` 从 Finder 双击启动时，进程**不继承 shell 环境变量**，且工作目录不是项目根，会读不到项目根 `.env`。此时可改用 `~/.clicktoknow/.env`（Home 目录下，打包后仍可定位），或在设置窗口「大模型」页填 Key（写入钥匙串）。

#### 设置窗口填写

API Key 保存在钥匙串（service=`ClickToKnow`），每套配置使用独立条目。应用启动和刷新状态时静默检查。需要授权时，可以在 API 配置编辑页点「授权访问密钥」或「测试连接」。如果钥匙串写入失败，可选择「仅本次运行使用」。旧版保存在本地的密钥可通过「迁移旧密钥到钥匙串」迁移，成功后清除旧明文。状态页使用掩码展示可读密钥（如 `sk-a••••3456`）。

### Base URL / Model

「大模型」页点「添加 API 配置…」打开编辑弹窗，选择供应商预设（DeepSeek / 通义千问 / 月之暗面 / 智谱清言 / OpenAI / Anthropic / Google Gemini / Ollama 本地）一键填充，也可选「自定义」手填。API 协议随预设自动切换；每套配置独立保存（密钥按配置隔离存钥匙串），已配置的 API 展示在列表中，点圆圈切换启用、点行（或右侧箭头）打开编辑弹窗，删除前需确认。Model 可手填、按预设推荐选择，或点「拉取模型」从端点拉取目录（Gemini 自动过滤不支持 generateContent 的模型）。保存前建议点「测试连接」验证：以表单当前值发一次最小对话请求，成功显示耗时，失败按网络不可达 / 401 密钥无效 / 404 模型或路径不存在等分类提示。编辑已有配置时可选「仅保存」（不切换当前使用）或「保存并启用」。以 DeepSeek 为例：

| 项 | 值 |
|---|---|
| Base URL | `https://api.deepseek.com` |
| Model | `deepseek-chat` |

## 架构

```
Sources/ClickToKnow/
├── ClickToKnowApp.swift        入口（按配置选 regular / accessory 激活策略，启动即展示主窗口）
├── App/                        AppDelegate / 菜单栏（动态状态 + 暂停/自启/历史入口）/ 设置窗口壳 / 系统设置直达
├── Selection/                  全局快捷键（配置化 + 热重注册）+ AX 直读（异步 + messaging timeout）+ ⌘C 抓词事务（兜底，互斥持有到快照恢复完成）+ 键码翻译
├── Interpretation/             系统词典 + 四种 API 协议（流式 / 整包）+ 追问（FollowUpAsking）+ 模型目录拉取 + 连接测试 + 查询缓存
├── Config/                     UserDefaults 配置（多 API 配置 + 应用黑名单 + 追问开关与快捷词）/ 钥匙串密钥存储（按配置隔离）/ 供应商预设 / 分级日志（os.Logger）
├── Status/                     运行时状态聚合（AppStatusModel）+ 辅助功能授权三态 + 历史存储（HistoryStore / HistoryDatabase / HistoryMigration）
└── UI/                         NSPanel 结果操作栏 + 追问面板（FollowUpPanel，可激活输入的伴随窗口）+ 共享 Markdown 解析 + SwiftUI 设置页 + 历史记录窗口（搜索 / 收藏 / 筛选 / 导出）
Packaging/                      Info.plist 模板 + 应用图标（Scripts/make_icon.swift 程序化生成）
Scripts/                        package.sh 一键打包（默认 universal binary）/ make_signing_cert.sh 本机固定签名身份 / uninstall.sh 卸载清理 / make_icon.swift 图标生成
Tests/ClickToKnowTests/         纯逻辑单测 + URLProtocol mock 集成测试（含 SSE 流式与历史导出用例）
```

## 已知限制

- 开发模式（`swift run`）重新编译后可能需要重新授予辅助功能权限和钥匙串访问权限。本机打包可用 `./Scripts/make_signing_cert.sh` 生成固定签名身份，减少升级时的重复授权。
- 系统设置里「条目还在却显示未授权」是 ad-hoc 签名换版后的典型症状：状态总览会标为「授权已失效」并提供「修复授权」（重置 TCC 条目 + 重新弹授权），无需再手动移除条目后重新添加。
- 默认打包产物为 universal binary（arm64 + x86_64）；只需单架构可 `ARCHS=arm64 ./Scripts/package.sh`（构建更快、产物更小）。
- 弹窗是 `nonactivating` 面板，不抢焦点，因此 `Esc` 关闭依赖**全局**监视器；macOS 不允许全局监视器消费事件，所以按下 `Esc` 时原应用也会收到这次按键（例如在全屏视频里 Esc 会同时退出全屏）。不使用「全局事件拦截（CGEventTap）」是刻意的：那会吞掉其他应用的 `Esc`，属于明显的系统级行为回归。

## 后续（阶段 3）

- 双击 / 拖选自动触发
- 自定义提示词与输出语言
- Sparkle 自动更新（需签名与 appcast 托管）
- 生词标签与复习
- DMG 自定义背景与图标布局

import XCTest

@testable import ClickToKnow

/// 第三步：按查询指纹复用本地历史。
/// 断言重点是「条件不同不串用」「删除/清空后不再命中」「迁移记录无指纹不参与」。
@MainActor
final class HistoryReuseTests: XCTestCase {
    private var directory: URL!
    private var store: HistoryStore!
    /// 固定配置 id，避免每次 UUID 不同导致指纹漂移
    private let profileID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClickToKnowReuse-\(UUID().uuidString)", isDirectory: true)
        store = HistoryStore(directory: directory, autostart: false)
        store.prepareSynchronously()
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        store = nil
        directory = nil
        super.tearDown()
    }

    private func fingerprint(
        _ term: String, context: String? = nil, source: Interpretation.Source = .llm,
        baseURL: String = "https://api.example.com/v1", model: String = "deepseek-chat",
        style: ExplanationStyle = .technical
    ) -> String {
        QueryFingerprint.make(
            term: term, context: context, source: source, baseURL: baseURL, model: model,
            apiProtocol: .openAICompatible, profileID: profileID, explanationStyle: style
        )
    }

    private func addEntry(_ term: String, content: String, fingerprint: String?) -> HistoryEntry.ID {
        store.add(
            Interpretation(term: term, content: content, source: .llm),
            model: "deepseek-chat", fingerprint: fingerprint
        )
    }

    /// 与测试指纹口径一致的查询快照：走 LLM，历史归属模型名为 deepseek-chat。
    /// 快照是纯值（`AppConfig.llmStatus` 是静态纯函数），构造它不会碰真实配置与钥匙串。
    private func makeSnapshot() -> QuerySnapshot {
        QuerySnapshot(
            profileID: profileID, apiProtocol: .openAICompatible,
            baseURL: "https://api.example.com/v1", model: "deepseek-chat", apiKey: "sk-test"
        )
    }

    // MARK: - 指纹本身

    func test_fingerprintStableAndCoversEveryDimension() {
        let base = fingerprint("helm")

        XCTAssertEqual(base, fingerprint("helm"), "同一条件必须得到同一指纹（跨进程可用）")
        XCTAssertNotEqual(base, fingerprint("helm", context: "k8s 上下文"), "上下文不同不得复用")
        XCTAssertNotEqual(base, fingerprint("helm", model: "gpt-4o"), "模型不同不得复用")
        XCTAssertNotEqual(base, fingerprint("helm", source: .systemDictionary), "词典释义不得当大模型结果复用")
        XCTAssertNotEqual(base, fingerprint("helm", style: .translation), "释义模板不同不得复用")
        XCTAssertNotEqual(base, fingerprint("helm", baseURL: "https://other.example.com/v1"), "端点不同不得复用")
        XCTAssertNotEqual(base, fingerprint("Helm"), "大小写有意义的词条不得合并")
    }

    /// 端点写法差异（大小写、尾斜杠）与缓存键一致，视为同一条件
    func test_fingerprintNormalizesBaseURL() {
        XCTAssertEqual(
            fingerprint("helm", baseURL: "https://API.example.com/v1/"),
            fingerprint("helm", baseURL: "https://api.example.com/v1")
        )
    }

    /// 指纹是摘要，不含词条与上下文原文（历史里只存这个摘要即可判等）
    func test_fingerprintDoesNotLeakContent() {
        let fp = fingerprint("绝密词条", context: "这是一段不该出现在指纹里的上下文")
        XCTAssertFalse(fp.contains("绝密"))
        XCTAssertFalse(fp.contains("上下文"))
        XCTAssertTrue(fp.hasPrefix("v\(QueryFingerprint.version)-"))
    }

    // MARK: - 历史复用

    func test_reusesNewestMatchingEntry() {
        let fp = fingerprint("helm")
        addEntry("helm", content: "旧释义", fingerprint: fp)
        addEntry("helm", content: "新释义", fingerprint: fp)

        XCTAssertEqual(store.reusableEntry(fingerprint: fp)?.content, "新释义")
        XCTAssertEqual(store.reusableEntryCount, 1, "同一指纹只保留最新一条")
    }

    func test_differentFingerprintIsMiss() {
        addEntry("helm", content: "包管理器", fingerprint: fingerprint("helm"))
        XCTAssertNil(store.reusableEntry(fingerprint: fingerprint("helm", model: "其他模型")))
    }

    func test_migratedEntryWithoutFingerprintIsNotReusable() {
        addEntry("helm", content: "迁移来的记录", fingerprint: nil)
        XCTAssertNil(store.reusableEntry(fingerprint: fingerprint("helm")))
        XCTAssertEqual(store.reusableEntryCount, 0)
        XCTAssertEqual(store.entries.count, 1, "记录仍可浏览")
    }

    /// 删除记录后不再命中，并广播被删指纹供内存缓存失效
    func test_deleteInvalidatesReuse() {
        let fp = fingerprint("helm")
        let id = addEntry("helm", content: "包管理器", fingerprint: fp)
        XCTAssertNotNil(store.reusableEntry(fingerprint: fp))

        var notified: (fingerprints: [String], ids: [HistoryEntry.ID])?
        let token = NotificationCenter.default.addObserver(
            forName: HistoryStore.didRemoveHistoryNotification, object: store, queue: nil
        ) { notification in
            notified = (
                notification.userInfo?["fingerprints"] as? [String] ?? [],
                notification.userInfo?["ids"] as? [HistoryEntry.ID] ?? []
            )
        }
        defer { NotificationCenter.default.removeObserver(token) }

        store.remove(id: id)

        XCTAssertNil(store.reusableEntry(fingerprint: fp), "删除后不得再复用")
        XCTAssertEqual(notified?.fingerprints, [fp])
        XCTAssertEqual(notified?.ids, [id])
    }

    /// 清空历史后全部失效，且被删指纹一并广播（内存缓存也要清）
    func test_clearInvalidatesReuse() {
        let first = fingerprint("helm")
        let second = fingerprint("ingress")
        addEntry("helm", content: "a", fingerprint: first)
        addEntry("ingress", content: "b", fingerprint: second)

        var notified: [String] = []
        let token = NotificationCenter.default.addObserver(
            forName: HistoryStore.didRemoveHistoryNotification, object: store, queue: nil
        ) { notification in
            notified = notification.userInfo?["fingerprints"] as? [String] ?? []
        }
        defer { NotificationCenter.default.removeObserver(token) }

        store.removeAll()

        XCTAssertNil(store.reusableEntry(fingerprint: first))
        XCTAssertNil(store.reusableEntry(fingerprint: second))
        XCTAssertEqual(Set(notified), Set([first, second]))
    }

    /// 自动裁剪（保留条数）淘汰的记录同样失效
    func test_trimInvalidatesReuse() {
        let fp = fingerprint("helm")
        addEntry("helm", content: "包管理器", fingerprint: fp)
        for index in 0..<4 {
            addEntry("term-\(index)", content: "x", fingerprint: fingerprint("term-\(index)"))
        }
        XCTAssertNotNil(store.reusableEntry(fingerprint: fp))

        store.applyRetentionLimit(2)

        XCTAssertNil(store.reusableEntry(fingerprint: fp), "被裁掉的记录不得再复用")
        XCTAssertEqual(store.reusableEntryCount, 2)
    }

    /// 重启后仍能复用（指纹不依赖进程内 hash）
    func test_reuseSurvivesRestart() {
        let fp = fingerprint("helm")
        addEntry("helm", content: "包管理器", fingerprint: fp)
        store.flush()

        let reopened = HistoryStore(directory: directory, autostart: false)
        reopened.prepareSynchronously()

        XCTAssertEqual(reopened.reusableEntry(fingerprint: fp)?.content, "包管理器")
    }

    // MARK: - 内存缓存联动

    func test_cacheEntriesEvictedByFingerprint() {
        let cache = InterpretationCache()
        func key(_ term: String) -> InterpretationCache.Key {
            InterpretationCache.key(
                term: term, context: nil, source: .llm,
                baseURL: "https://api.example.com/v1", model: "deepseek-chat",
                apiProtocol: .openAICompatible, profileID: profileID
            )
        }
        let keep = key("ingress")
        let drop = key("helm")
        cache.put(keep, Interpretation(term: "ingress", content: "b", source: .llm))
        cache.put(drop, Interpretation(term: "helm", content: "a", source: .llm))

        cache.removeEntries(matchingFingerprints: [QueryFingerprint.make(from: drop)])

        XCTAssertNil(cache.get(drop), "删除历史后对应内存缓存必须失效")
        XCTAssertEqual(cache.get(keep)?.content, "b")
    }

    /// 复用开关默认开启；关掉后隐私设置广播（AppDelegate 据此清空当前会话缓存）
    func test_reuseTogglePersists() throws {
        let suite = "ClickToKnowReuseTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore())

        XCTAssertTrue(config.reusesQueryHistory, "默认开启复用")
        config.reusesQueryHistory = false
        XCTAssertFalse(config.reusesQueryHistory)
        XCTAssertFalse(AppConfig(defaults: defaults, secrets: TestHelpers.InMemorySecretStore()).reusesQueryHistory, "重启后保留")
    }

    // MARK: - 内存缓存命中的历史归属（直接驱动 AppDelegate 生产分支）

    /// 同一词条两次内存缓存命中：历史只增一行，第二次拿到的仍是第一次那条记录的 id。
    /// 驱动的是 `AppDelegate.resolveCacheHitHistory` 本体（生产分支唯一的历史归属决策点），
    /// 不再在测试里复写一份同源判定。
    func test_repeatedCacheHitKeepsSingleHistoryRow() {
        let appDelegate = AppDelegate()
        let fp = fingerprint("helm")
        let cached = Interpretation(term: "helm", content: "包管理器", source: .llm)

        let first = appDelegate.resolveCacheHitHistory(
            cached, snapshot: makeSnapshot(), fingerprint: fp, recordsQueryHistory: true, store: store
        )
        let second = appDelegate.resolveCacheHitHistory(
            cached, snapshot: makeSnapshot(), fingerprint: fp, recordsQueryHistory: true, store: store
        )

        XCTAssertFalse(first.reusesExistingRecord, "首次命中时还没有可复用记录，必须写新行")
        XCTAssertTrue(second.reusesExistingRecord, "第二次命中必须复用原记录，而不是再写一行")
        XCTAssertEqual(second.historyID, first.historyID, "两次命中的收藏按钮必须指向同一条记录")
        XCTAssertEqual(store.entries.count, 1, "同一词条两次内存缓存命中，历史只增一行")
    }

    /// M1：复用已有记录时必须回填 `currentReuseSourceID`。
    /// `observeHistoryRemovals` 靠它认出「正在展示的这条被删了」——漏回填时弹窗会继续展示
    /// 已删除的释义、收藏按钮点击后静默消失、追问挂靠的 threadID 指向已删记录。
    /// 反向也要锁住：写新记录时不得残留上一轮的复用来源 id。
    func test_cacheHitReuseBackfillsReuseSourceID() throws {
        let appDelegate = AppDelegate()
        let fp = fingerprint("helm")
        let cached = Interpretation(term: "helm", content: "包管理器", source: .llm)

        let written = appDelegate.resolveCacheHitHistory(
            cached, snapshot: makeSnapshot(), fingerprint: fp, recordsQueryHistory: true, store: store
        )
        XCTAssertNil(appDelegate.currentReuseSourceID, "写新记录时不得残留复用来源 id")

        let reused = try XCTUnwrap(store.reusableEntry(fingerprint: fp))
        let hit = appDelegate.resolveCacheHitHistory(
            cached, snapshot: makeSnapshot(), fingerprint: fp, recordsQueryHistory: true, store: store
        )

        XCTAssertTrue(hit.reusesExistingRecord)
        XCTAssertEqual(hit.historyID, reused.id)
        XCTAssertEqual(written.historyID, reused.id, "第二次命中复用的就是第一次写下的那条")
        XCTAssertEqual(
            appDelegate.currentReuseSourceID, reused.id,
            "复用来源 id 必须回填，否则历史窗口删掉这条记录时弹窗不会失效"
        )
    }

    /// 复用已有记录时收藏作用在原记录上：不新增历史行，也不更新 queriedAt。
    /// 末尾的对照组走真实写入路径（新记录插到最前），证明上面的断言不是恒真。
    func test_favoriteOnReusedEntryTargetsOriginalRecord() throws {
        let appDelegate = AppDelegate()
        let fp = fingerprint("helm")
        let originalID = addEntry("helm", content: "包管理器", fingerprint: fp)
        let originalDate = try XCTUnwrap(store.entries.first).date
        XCTAssertEqual(store.toggleFavorite(id: originalID), true)

        let hit = appDelegate.resolveCacheHitHistory(
            Interpretation(term: "helm", content: "包管理器", source: .llm),
            snapshot: makeSnapshot(), fingerprint: fp, recordsQueryHistory: true, store: store
        )
        let hitID = try XCTUnwrap(hit.historyID)

        XCTAssertTrue(hit.reusesExistingRecord)
        XCTAssertEqual(hitID, originalID, "复用命中的必须是原记录（id 与 isFavorite 必须同源）")
        XCTAssertTrue(hit.isFavorite, "按钮初始态要能读到原记录的真实收藏态")
        XCTAssertEqual(store.toggleFavorite(id: hitID), false, "再点一次取消收藏，作用在同一记录上")
        XCTAssertEqual(store.entries.count, 1, "复用不得新增历史行")
        XCTAssertEqual(try XCTUnwrap(store.entries.first).date, originalDate, "复用不更新 queriedAt")

        // 对照组：换成没有可复用记录的指纹就真的走写入路径——新记录插到最前、id 不同于原记录。
        // 复用分支若误调了 `add`，上面「行数不变 / 时间不变」两条断言就会被它推翻。
        let written = appDelegate.resolveCacheHitHistory(
            Interpretation(term: "ingress", content: "入口", source: .llm),
            snapshot: makeSnapshot(), fingerprint: fingerprint("ingress"),
            recordsQueryHistory: true, store: store
        )
        XCTAssertFalse(written.reusesExistingRecord)
        XCTAssertEqual(store.entries.first?.id, written.historyID, "写入路径必须把新记录插到最前")
        XCTAssertNotEqual(written.historyID, originalID)
    }

    /// 关掉「保存查询历史」时缓存命中分支必须早退：不查也不写，收藏按钮不出现，
    /// 也不得把已有记录当成正在展示的复用来源
    func test_cacheHitSkipsHistoryWhenRecordsQueryHistoryDisabled() {
        let appDelegate = AppDelegate()
        let fp = fingerprint("helm")
        _ = addEntry("helm", content: "包管理器", fingerprint: fp)

        let hit = appDelegate.resolveCacheHitHistory(
            Interpretation(term: "helm", content: "包管理器", source: .llm),
            snapshot: makeSnapshot(), fingerprint: fp, recordsQueryHistory: false, store: store
        )

        XCTAssertNil(hit.historyID, "关掉保存历史时收藏按钮不得出现")
        XCTAssertFalse(hit.isFavorite)
        XCTAssertFalse(hit.reusesExistingRecord)
        XCTAssertNil(appDelegate.currentReuseSourceID, "不得把已有记录当成正在展示的复用来源")
        XCTAssertEqual(store.entries.count, 1, "既不查也不写：历史行数不变")
    }

    /// store 自身不做指纹去重（重复 add 会多出一行）：
    /// 「不重复写」只能由调用方在写入前先查索引，这也是缓存命中路径必须先查的原因
    func test_storeDoesNotDeduplicateOnItsOwn() {
        let fp = fingerprint("helm")
        _ = addEntry("helm", content: "包管理器", fingerprint: fp)
        _ = addEntry("helm", content: "包管理器", fingerprint: fp)

        XCTAssertEqual(store.entries.count, 2, "store 不自带去重：去重责任在调用方")
        XCTAssertEqual(store.reusableEntry(fingerprint: fp)?.id, store.entries.first?.id, "索引仍指向最新一条")
    }

    /// 追问记录指纹留空：既不进复用索引，也不会顶替同词条的释义记录
    /// （否则缓存命中去重会挑到追问那条，收藏与挂靠都会落到错误记录上）
    func test_followUpEntryWithoutFingerprintDoesNotShadowRootRecord() {
        let fp = fingerprint("helm")
        let rootID = addEntry("helm", content: "包管理器", fingerprint: fp)
        store.add(
            Interpretation(term: "它怎么用？", content: "_针对：helm_ 先安装再 init", source: .llm),
            model: "deepseek-chat", fingerprint: nil, threadID: rootID
        )

        XCTAssertEqual(store.entries.count, 2)
        XCTAssertEqual(store.reusableEntry(fingerprint: fp)?.id, rootID, "追问记录不得顶替词条记录")
        XCTAssertEqual(store.reusableEntryCount, 1, "追问记录不进复用索引")
    }
}
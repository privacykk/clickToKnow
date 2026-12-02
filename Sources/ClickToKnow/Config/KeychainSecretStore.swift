import Foundation
import Security

/// 聚合密钥包编解码：所有配置的密钥合并进一条钥匙串条目（account → 密钥 的 JSON）。
/// 抽成纯函数便于单测覆盖往返与损坏数据路径。
enum SecretBundleCodec {
    static func encode(_ entries: [String: String]) -> Data? {
        try? JSONEncoder().encode(entries)
    }

    /// 损坏 / 非 JSON 数据返回 nil；空值条目直接过滤（与「不存在」同义）
    static func decode(_ data: Data) -> [String: String]? {
        guard let entries = try? JSONDecoder().decode([String: String].self, from: data) else { return nil }
        return entries.filter { !$0.value.isEmpty }
    }

    /// 旧独立条目并入聚合条目：聚合里已有的值更新（后写入的优先），旧值只补缺
    static func merging(_ legacy: [String: String], into entries: [String: String]) -> [String: String] {
        legacy.merging(entries) { _, new in new }
    }

    /// 从钥匙串属性枚举结果里筛出旧独立条目的 account：排除聚合条目自身。
    /// 迁移只读这些 account 的数据，聚合条目不被重读，避免同一条目二次弹授权窗。
    static func legacyAccounts(inAttributes items: [[String: Any]], excluding bundleAccount: String) -> [String] {
        items.compactMap { item in
            guard let account = item[kSecAttrAccount as String] as? String,
                  account != bundleAccount else { return nil }
            return account
        }
    }
}

/// macOS 登录钥匙串。后台读取静默执行，显式授权可重试不可访问的条目。
///
/// 所有 account 的密钥聚合存储在**一条**钥匙串条目（`bundleAccount`）里：
/// 系统授权弹窗按条目弹出，「始终允许」只对当前条目生效——旧版按 profile 分条目存储时，
/// 重装后 N 个配置要挨个授权 N 次；聚合后授权一次即对全部配置生效。
/// 升级前的独立条目在首次显式授权 / 写入时一次性收编进聚合条目并删除。
///
/// 覆盖安装后仍需重新授权一次，属系统机制而非缺陷：条目 ACL 除了「受信任应用」还有一层
/// 「分区列表」，自签名证书没有 Team ID，securityd 把调用者分区记为二进制 cdhash，重新打包即变。
/// 「始终允许」会把当前 cdhash 追加进条目；`SecItemUpdate` 不改分区、非创建者连删除都被拒
/// （errSecInvalidOwnerEdit），Data Protection 钥匙串又要求 Apple 签发证书的 entitlement，
/// 因此程序无法代为免除，只能引导用户授权（见 `AppStatusModel.authorizeAPIKeys`）。
enum KeychainSecretStore {
    static let service = "ClickToKnow"
    /// 聚合条目的 account（不对外作为 SecretStoring 的 account 使用）
    static let bundleAccount = "secret-bundle"

    private static let lock = NSLock()
    private static var cache: [String: SecretRead] = [:]
    /// 聚合条目内容缓存：状态页秒级轮询不必反复查 securityd
    private static var bundleCache: BundleRead?

    /// 成员 account 索引（只存 account 名，不含密钥，落 UserDefaults）。
    /// 聚合条目不可读时据此区分「从未存过」（.missing）与「需要授权」（.inaccessible），
    /// 避免新建的无密钥配置被误报成「需要授权」。
    private static let indexKey = "keychainBundleAccounts"
    private static let defaults = UserDefaults(suiteName: "ClickToKnow") ?? .standard

    private enum BundleRead {
        case value([String: String])
        case missing
        case inaccessible

        /// 带关联值的枚举无法合成 Equatable，缓存判定单独给一个口径
        var isInaccessible: Bool {
            if case .inaccessible = self { return true }
            return false
        }
    }

    static func read(account: String, allowInteraction: Bool) -> SecretRead {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[account], !allowInteraction || cached != .inaccessible {
            return cached
        }

        let result: SecretRead
        if allowInteraction {
            result = readItem(account: account, allowInteraction: true)
        } else {
            result = readSilently(account: account)
        }
        cache[account] = result
        return result
    }

    private static func readSilently(account: String) -> SecretRead {
        // 现有条目在传统文件型钥匙串，使用它的交互开关。与其余钥匙串调用共用锁。
        var wasAllowed = DarwinBoolean(false)
        guard SecKeychainGetUserInteractionAllowed(&wasAllowed) == errSecSuccess,
              SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return .inaccessible }
        defer { _ = SecKeychainSetUserInteractionAllowed(wasAllowed.boolValue) }
        return readItem(account: account, allowInteraction: false)
    }

    private static func readItem(account: String, allowInteraction: Bool) -> SecretRead {
        let index = loadIndex()
        switch readBundle(allowInteraction: allowInteraction) {
        case .value(var entries):
            // 显式授权时顺带收编升级前的独立条目（一次性迁移），此后授权只面对聚合条目
            if allowInteraction, mergeLegacyItems(into: &entries) {
                _ = writeBundle(entries)
            }
            refreshIndexAndCache(entries: entries, previousIndex: index)
            if let value = entries[account] { return .value(value) }
            // 聚合条目里没有：回退查旧独立条目（静默路径尚未迁移 / 全新 account）
            return readLegacyItem(account: account)
        case .missing:
            if allowInteraction {
                var entries: [String: String] = [:]
                if mergeLegacyItems(into: &entries), !entries.isEmpty, writeBundle(entries) {
                    refreshIndexAndCache(entries: entries, previousIndex: index)
                    return entries[account].map(SecretRead.value) ?? .missing
                }
            }
            return readLegacyItem(account: account)
        case .inaccessible:
            if index.contains(account) { return .inaccessible }
            // 非成员：可能从未存过密钥，查旧条目确认「不存在」，不误报需要授权
            return readLegacyItem(account: account)
        }
    }

    /// 读聚合条目。损坏数据按「不存在」处理：后续保存会重建，好过永久卡在不可读。
    private static func readBundle(allowInteraction: Bool) -> BundleRead {
        if let cached = bundleCache, !allowInteraction || !cached.isInaccessible {
            return cached
        }
        var query = baseQuery(account: bundleAccount)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        let read: BundleRead
        if status == errSecItemNotFound {
            read = .missing
        } else if status == errSecSuccess, let data = result as? Data {
            if let entries = SecretBundleCodec.decode(data) {
                read = .value(entries)
            } else {
                Log.config.error("聚合钥匙串条目数据损坏，按不存在处理（等待重建）")
                read = .missing
            }
        } else {
            read = .inaccessible
        }
        bundleCache = read
        return read
    }

    /// 收编升级前按 account 独立存储的旧条目：并入聚合条目后删除旧条目，
    /// 防止聚合条目日后被外部删除时旧值复活。仅在显式授权路径调用——
    /// 读取旧条目内容可能触发系统授权弹窗（每个旧条目一次，属一次性迁移成本）。
    ///
    /// 先只枚举属性、确认存在旧条目后才读数据：属性读取不触发授权弹窗。
    /// 若直接 matchAll + returnData，查询会连聚合条目自身的数据也重读一遍，
    /// 用户点「允许」（一次性授权）后同一条目会再弹一次窗——授权两次事故根因。
    private static func mergeLegacyItems(into entries: inout [String: String]) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { return false }
        let legacyAccounts = SecretBundleCodec.legacyAccounts(inAttributes: items, excluding: bundleAccount)
        guard !legacyAccounts.isEmpty else { return false }
        var changed = false
        for account in legacyAccounts {
            // 读不到 / 空值的旧条目跳过（与「不存在」同义），不删除
            guard case .value(let value) = readLegacyItem(account: account) else { continue }
            if entries[account] == nil {
                entries[account] = value
            }
            let deleteStatus = SecItemDelete(baseQuery(account: account) as CFDictionary)
            if deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound {
                changed = true
            } else {
                Log.config.warning("迁移旧钥匙串条目后删除失败（OSStatus \(deleteStatus)）")
            }
        }
        return changed
    }

    private static func writeBundle(_ entries: [String: String]) -> Bool {
        guard let data = SecretBundleCodec.encode(entries) else { return false }
        let query = baseQuery(account: bundleAccount)
        var item = query
        item[kSecValueData as String] = data
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else {
            Log.config.error("聚合钥匙串条目写入失败（OSStatus \(status)）")
            bundleCache = nil
            return false
        }
        bundleCache = .value(entries)
        return true
    }

    /// 索引与逐 account 缓存随聚合条目内容同步：授权成功一次，全部配置的缓存一起转正，
    /// 其余配置不必再各自触发授权弹窗。
    private static func refreshIndexAndCache(entries: [String: String], previousIndex: Set<String>) {
        storeIndex(Set(entries.keys))
        for (account, value) in entries {
            cache[account] = .value(value)
        }
        for account in previousIndex where entries[account] == nil {
            cache[account] = .missing
        }
    }

    private static func readLegacyItem(account: String) -> SecretRead {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { return .inaccessible }
        return value.isEmpty ? .missing : .value(value)
    }

    /// 写入和删除只由设置页的显式操作触发，因此可让系统请求授权。
    static func save(_ value: String, account: String) -> Bool {
        guard !value.isEmpty, account != bundleAccount else { return false }
        lock.lock()
        defer { lock.unlock() }

        var entries: [String: String]
        switch readBundle(allowInteraction: true) {
        case .value(let existing): entries = existing
        case .missing: entries = [:]
        case .inaccessible:
            Log.config.error("钥匙串写入失败：聚合条目不可访问")
            return false
        }
        let index = loadIndex()
        entries[account] = value
        guard writeBundle(entries) else { return false }
        // 清掉升级前的独立条目，避免旧值在聚合条目被外部删除后复活
        _ = SecItemDelete(baseQuery(account: account) as CFDictionary)
        refreshIndexAndCache(entries: entries, previousIndex: index)
        return true
    }

    static func delete(account: String) -> Bool {
        guard account != bundleAccount else { return false }
        lock.lock()
        defer { lock.unlock() }
        // 旧独立条目先删：存在却删不掉时旧值可能复活，必须如实报失败
        let legacyStatus = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound else {
            Log.config.error("钥匙串删除失败（OSStatus \(legacyStatus)）")
            return false
        }
        let index = loadIndex()
        switch readBundle(allowInteraction: true) {
        case .value(var entries):
            entries.removeValue(forKey: account)
            if entries.isEmpty {
                let status = SecItemDelete(baseQuery(account: bundleAccount) as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    Log.config.error("聚合钥匙串条目删除失败（OSStatus \(status)）")
                    return false
                }
                bundleCache = .missing
            } else {
                guard writeBundle(entries) else { return false }
            }
            refreshIndexAndCache(entries: entries, previousIndex: index)
        case .missing:
            // 聚合条目已被外部删除：索引作废，成员一律按不存在处理
            refreshIndexAndCache(entries: [:], previousIndex: index)
        case .inaccessible:
            if index.contains(account) { return false }
        }
        cache[account] = SecretRead.missing
        return true
    }

    private static func loadIndex() -> Set<String> {
        Set(defaults.stringArray(forKey: indexKey) ?? [])
    }

    private static func storeIndex(_ accounts: Set<String>) {
        defaults.set(accounts.sorted(), forKey: indexKey)
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
}
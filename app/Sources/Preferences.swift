import Foundation

/// 偏好设置。多显示器之后，「刷新率」「是否启用 HiDPI」这两类都对单块屏有意义，
/// 因此按物理屏身份（UUID 字符串）分别持久化，键名形如 `refreshRate.<uuid>`。
///
/// 身份不能换成 CGDirectDisplayID：拔插一次就变，偏好会跟着丢。
enum Preferences {
    private static let legacyRestoreKey = "restoreHiDPIOnLaunch"
    private static let everEnabledKey = "hasEverEnabledHiDPI"
    private static let refreshRatePrefix = "refreshRate."
    private static let nativeRefreshRatePrefix = "nativeRefreshRate."
    private static let enabledPrefix = "enabled."
    private static let namePrefix = "displayName."
    private static let mainIdentityKey = "mainDisplayIdentity"
    private static let layoutOrderKey = "layoutOrder"
    private static let nativeSizePrefix = "nativeSize."
    private static let nativeLogicalSizePrefix = "nativeLogicalSize."

    /// 偏好域。v0.1.0 起随应用改名改为 `local.hidpi2k`，旧域由迁移搬到新域。
    private static let domainName = "local.hidpi2k"

    /// 改名前的偏好域。
    ///
    /// 它同时是旧版 CLI 守护进程的 LaunchAgent 标签，两者只是字符串相同：
    /// 这里搬的是偏好，`LegacyCleanup` 删的是守护进程，不要合并成一个常量。
    private static let legacyDomainName = "local.hidpi4k"

    private static var didMigrateLegacyDomain = false

    /// 面板刷新率读不出来时用的保守档位。
    /// 早期默认值是 144（按开发机面板定的），多屏下不能拿它当所有屏的默认档。
    static let fallbackRefreshRate: Double = 60

    /// 偏好域。盐值分配需要扫描全部键，因此暴露出去。
    ///
    /// 首次访问时顺带完成旧域迁移，任何调用点都不会读到空域 —— 迁移晚于第一次读取
    /// 会让盐值与槽位重新分配，每块屏都会向 WindowServer 注册一个新的 UUID 与 ICC。
    static var store: UserDefaults {
        migrateLegacyDomainIfNeeded()
        return UserDefaults(suiteName: domainName) ?? .standard
    }

    /// 把旧域的全部键值搬到新域，然后删除旧域。
    ///
    /// 直接操作 `persistentDomain`，不经过 `store`，否则会在迁移里递归调用自己。
    /// 新域已有内容时不搬：那说明当前版本已经写过偏好，旧域只当作残留清掉。
    static func migrateLegacyDomainIfNeeded() {
        guard !didMigrateLegacyDomain else { return }
        didMigrateLegacyDomain = true

        let defaults = UserDefaults.standard
        guard let legacy = defaults.persistentDomain(forName: legacyDomainName),
              !legacy.isEmpty else { return }

        let target = UserDefaults(suiteName: domainName) ?? defaults
        let existing = target.persistentDomain(forName: domainName) ?? [:]
        if existing.isEmpty {
            for (key, value) in legacy {
                target.set(value, forKey: key)
            }
            target.synchronize()
            Log.info("HiDPI 2K: 已把 %d 项偏好从 %@ 迁移到 %@",
                     legacy.count, legacyDomainName, domainName)
        } else {
            Log.info("HiDPI 2K: 新偏好域已有内容，跳过迁移，仅清理旧域 %@", legacyDomainName)
        }

        defaults.removePersistentDomain(forName: legacyDomainName)
    }

    // MARK: - 按显示器身份

    /// 这块屏上次是否处于 HiDPI。启动恢复时只恢复这些屏。
    static func isEnabled(_ identity: String) -> Bool {
        store.bool(forKey: enabledPrefix + identity)
    }

    static func setEnabled(_ enabled: Bool, for identity: String) {
        store.set(enabled, forKey: enabledPrefix + identity)
    }

    /// 所有选择过 HiDPI 的显示器身份。
    static var enabledIdentities: [String] {
        store.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(enabledPrefix) }
            .filter { store.bool(forKey: $0) }
            .map { String($0.dropFirst(enabledPrefix.count)) }
    }

    /// 启动时是否恢复 HiDPI。语义是「有任一块屏选择过 HiDPI」，因此由按屏记录推导，
    /// 不再单独存一个开关 —— 否则会出现「开关是开着的，但没有屏该恢复」的状态。
    static var restoreHiDPIOnLaunch: Bool {
        !enabledIdentities.isEmpty
    }

    /// 物理屏换了显示器 UUID：把按身份记录的偏好复制到新身份上。
    ///
    /// 系统偶尔会给同一块面板重新分配 UUID（实测 U2515H 在 `A6A30596` 与 `A24D4067`
    /// 之间换过一次，两次的 EDID 完全相同）。身份是各级偏好键的一部分，不搬的话这块屏
    /// 会被当成从没配置过的屏：盐值重新分配（等于换一个虚拟屏身份，多一份 UUID 与 ICC）、
    /// 启动恢复失效、布局记录里找不到它。
    ///
    /// 旧身份的值保留不删：系统把 UUID 换回去时还能接着用同一份配置，不必重新分配盐值。
    static func migrateIdentity(from old: String, to new: String) {
        guard !old.isEmpty, !new.isEmpty, old != new else { return }
        let store = store

        for prefix in [enabledPrefix, refreshRatePrefix, nativeRefreshRatePrefix,
                       namePrefix, nativeSizePrefix, nativeLogicalSizePrefix] {
            guard let value = store.object(forKey: prefix + old) else { continue }
            if store.object(forKey: prefix + new) == nil {
                store.set(value, forKey: prefix + new)
            }
        }

        let order = layoutOrder
        if order.contains(old) {
            layoutOrder = order.map { $0 == old ? new : $0 }
        }
        if mainDisplayIdentity == old {
            mainDisplayIdentity = new
        }
    }

    // MARK: - 刷新率

    // 两条路径各存一套档位，键名不同：
    //
    // - `refreshRate.<身份>`：虚拟屏声明的刷新率。它写进虚拟屏的模式表，受本实现
    //   的档位列表约束，与面板原生分辨率的能力无关。
    // - `nativeRefreshRate.<身份>`：系统原生档位的刷新率。它是系统设置，可用档位由
    //   当前生效的那一档决定，同一块面板在不同逻辑尺寸下的可选档位并不相同。
    //
    // 不能共用一份：两者可用集合不同，共用会让「原生下选 120」把虚拟屏也钉到 120，
    // 或者反过来让原生模式收到一个它这一档根本没有的档位。

    /// 虚拟屏路径选定的刷新率。从未设置过时返回 nil，由调用方按面板当前刷新率推导档位。
    static func refreshRate(for identity: String) -> Double? {
        let hz = store.double(forKey: refreshRatePrefix + identity)
        return hz > 0 ? hz : nil
    }

    static func setRefreshRate(_ hz: Double, for identity: String) {
        store.set(hz, forKey: refreshRatePrefix + identity)
    }

    /// 系统原生档位选定的刷新率。从未设置过时返回 nil，由调用方按当前模式推导。
    static func nativeRefreshRate(for identity: String) -> Double? {
        let hz = store.double(forKey: nativeRefreshRatePrefix + identity)
        return hz > 0 ? hz : nil
    }

    static func setNativeRefreshRate(_ hz: Double, for identity: String) {
        store.set(hz, forKey: nativeRefreshRatePrefix + identity)
    }

    // MARK: - 显示器名称

    /// 这块屏上次已知的名字。
    ///
    /// 需要缓存的原因：物理屏镜像到虚拟屏之后就不再是 `NSScreen`，而显示器名只有
    /// `NSScreen.localizedName` 一个来源。不缓存的话，HiDPI 一开菜单里就只剩
    /// 「显示器 3」这类编号，用户分不清哪块是哪块。
    static func displayName(for identity: String) -> String? {
        let name = store.string(forKey: namePrefix + identity)
        return (name?.isEmpty ?? true) ? nil : name
    }

    static func setDisplayName(_ name: String, for identity: String) {
        store.set(name, forKey: namePrefix + identity)
    }

    // MARK: - 桌面布局

    /// 应该作为主屏的那块物理屏身份。
    ///
    /// 建立虚拟屏后 WindowServer 会重新排一次桌面，谁也没规定主屏还是原来那块 ——
    /// 实测新接入的虚拟屏会占住原点，原来的主屏被推到左边。因此必须在启用前
    /// 记下原生状态下的主屏是谁，镜像建好后再按这个身份把原点摆回去。
    static var mainDisplayIdentity: String? {
        get {
            let value = store.string(forKey: mainIdentityKey)
            return (value?.isEmpty ?? true) ? nil : value
        }
        set {
            if let newValue {
                store.set(newValue, forKey: mainIdentityKey)
            } else {
                store.removeObject(forKey: mainIdentityKey)
            }
        }
    }

    /// 原生状态下的左右顺序（左到右的物理屏身份列表）。
    ///
    /// 只记住主屏不够：其他屏回到哪个位置同样要按用户的排列来，不能按创建顺序随手摆。
    static var layoutOrder: [String] {
        get { store.stringArray(forKey: layoutOrderKey) ?? [] }
        set { store.set(newValue, forKey: layoutOrderKey) }
    }

    // MARK: - 原生分辨率

    /// 这块屏的原生像素尺寸。
    ///
    /// 用来判断「这块面板最高能跑多少刷新率」：很多面板只在降分辨率时提供更高档位，
    /// 例如 U2515H 在 2560 × 1440 只有 60 Hz，降到 1280 × 1024 才有 75 Hz。
    /// 菜单只能列出原生分辨率下真实存在的档位，否则会给出选了也没用的选项。
    ///
    /// 必须在物理屏尚未镜像时记录：镜像之后它报告的模式是虚拟屏的，读不到自己的原生尺寸。
    static func nativeSize(for identity: String) -> (width: Int, height: Int)? {
        let raw = store.string(forKey: nativeSizePrefix + identity) ?? ""
        let parts = raw.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]),
              w > 0, h > 0 else { return nil }
        return (w, h)
    }

    static func setNativeSize(width: Int, height: Int, for identity: String) {
        store.set("\(width)x\(height)", forKey: nativeSizePrefix + identity)
    }

    /// 这块屏在系统原生档位上选定的逻辑尺寸（看起来像的尺寸）。
    ///
    /// 长睡眠唤醒后 WindowServer 会把面板退回原始分辨率，原生档位不会自动回来。
    /// 只记「启用过 HiDPI」不够：用户可能选的是 2048 × 1152 而不是默认的 1920 × 1080，
    /// 唤醒后要切回同一个尺寸。
    static func nativeLogicalSize(for identity: String) -> (width: Int, height: Int)? {
        let raw = store.string(forKey: nativeLogicalSizePrefix + identity) ?? ""
        let parts = raw.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]),
              w > 0, h > 0 else { return nil }
        return (w, h)
    }

    static func setNativeLogicalSize(width: Int, height: Int, for identity: String) {
        store.set("\(width)x\(height)", forKey: nativeLogicalSizePrefix + identity)
    }

    // MARK: - 旧版本遗留

    /// v1.0 存的是全局开关。升级后要把它补记到具体某块屏上，之后即可丢弃。
    static var legacyRestoreFlag: Bool {
        store.bool(forKey: legacyRestoreKey)
    }

    /// 迁移只能做一次：不清掉的话，用户把全部屏切回原生后旧开关又会让启动恢复重新生效。
    static func consumeLegacyRestoreFlag() {
        store.set(false, forKey: legacyRestoreKey)
    }

    /// 是否曾经成功启用过 HiDPI（用于判断「深度卸载」时的提示措辞）
    static var hasEverEnabledHiDPI: Bool {
        get { store.bool(forKey: everEnabledKey) }
        set { store.set(newValue, forKey: everEnabledKey) }
    }

    /// 删除全部偏好（深度卸载用）。旧域一并删掉，改名前的残留不该留在系统里。
    static func wipe() {
        store.removePersistentDomain(forName: domainName)
        UserDefaults.standard.removePersistentDomain(forName: domainName)
        UserDefaults.standard.removePersistentDomain(forName: legacyDomainName)
    }

    /// 偏好域名称，卸载脚本要删
    static var domain: String { domainName }
}

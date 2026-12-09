import Foundation

enum Preferences {
    private static let restoreKey = "restoreHiDPIOnLaunch"
    private static let everEnabledKey = "hasEverEnabledHiDPI"
    private static let refreshRateKey = "refreshRate"
    private static let domainName = "local.hidpi4k"

    /// 默认刷新率：面板原生 144Hz，实测与物理屏完全一致
    static let defaultRefreshRate: Double = 144

    private static var store: UserDefaults {
        UserDefaults(suiteName: domainName) ?? .standard
    }

    /// 下次启动是否自动恢复 HiDPI
    static var restoreHiDPIOnLaunch: Bool {
        get { store.bool(forKey: restoreKey) }
        set { store.set(newValue, forKey: restoreKey) }
    }

    /// 是否曾经成功启用过 HiDPI（用于判断「深度卸载」时的提示措辞）
    static var hasEverEnabledHiDPI: Bool {
        get { store.bool(forKey: everEnabledKey) }
        set { store.set(newValue, forKey: everEnabledKey) }
    }

    /// 虚拟屏刷新率。没存过就返回默认值。
    static var refreshRate: Double {
        get {
            let v = store.double(forKey: refreshRateKey)
            return v > 0 ? v : defaultRefreshRate
        }
        set { store.set(newValue, forKey: refreshRateKey) }
    }

    /// 删除全部偏好（深度卸载用）
    static func wipe() {
        store.removePersistentDomain(forName: domainName)
        UserDefaults.standard.removePersistentDomain(forName: domainName)
    }

    /// 偏好域名称，卸载脚本要删
    static var domain: String { domainName }
}

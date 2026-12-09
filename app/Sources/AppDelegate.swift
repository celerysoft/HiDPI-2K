import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusBar: StatusBarController!
    private let controller = VirtualDisplayController()

    private static let loginFingerprintKey = "loginItemFingerprint"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 顺序有讲究：先让改名前那个实例退出，再搬偏好，最后才建菜单读偏好。
        LegacyCleanup.terminatePreviousInstance()
        // 必须在建菜单之前：菜单要读按屏偏好，读到空域会当成「从未启用过」。
        // `Preferences.store` 里也有一次兜底调用，这里显式写出来是为了让顺序一目了然。
        Preferences.migrateLegacyDomainIfNeeded()
        statusBar = StatusBarController(controller: controller)
        registerLoginItem()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // 正常退出时也把虚拟屏释放掉，屏幕立刻回原生
        controller.shutdown()
    }

    /// 注册为登录项（macOS 13+ 官方 API，用户可在系统设置里看到并关闭）。
    ///
    /// 这里不能简单地「已注册就跳过」：本 App 是 ad-hoc 签名的开发工具，每次 build
    /// 都会产生新的签名。BTM 的登录项记录和签名绑定，签名一变旧记录就失效 ——
    /// 但 `SMAppService.status` 依旧返回 `.enabled`，看起来正常，实际开机根本不启动。
    /// 所以额外记录一份构建指纹，指纹变了就重新登记一次。
    private func registerLoginItem() {
        let service = SMAppService.mainApp
        let store = UserDefaults(suiteName: Preferences.domain) ?? .standard
        let current = Self.bundleFingerprint()
        let recorded = store.string(forKey: Self.loginFingerprintKey)

        if service.status == .enabled && recorded == current {
            return
        }

        do {
            if service.status == .enabled {
                // 旧记录指向的是上一份构建，先摘掉再登记
                try service.unregister()
            }
            try service.register()
            store.set(current, forKey: Self.loginFingerprintKey)
            Log.info("HiDPI 2K: 登录项已注册（指纹 %@）", current)
        } catch {
            Log.info("HiDPI 2K: 注册登录项失败 \(error.localizedDescription)")
        }
    }

    /// 构建指纹：可执行文件的大小 + 修改时间。
    /// ad-hoc 重签名一定会改变二进制内容，这个组合足够识别「换了一份构建」。
    private static func bundleFingerprint() -> String {
        guard let exe = Bundle.main.executableURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: exe.path) else {
            return "unknown"
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size)-\(Int(mtime))"
    }
}

import AppKit
import Foundation

/// 清理早期版本留下的痕迹：CLI 守护进程，以及改名前的 App 与日志。
/// App 自带虚拟屏能力，不需要外部守护进程；两者同时运行会各建一块虚拟屏。
enum LegacyCleanup {

    /// 旧版 CLI 守护进程的 LaunchAgent 标签。
    ///
    /// 与 `Preferences.legacyDomainName` 是同一个字符串，但用途不同：
    /// 这里要找的是要删掉的守护进程，不是要搬的偏好。两者不要合并。
    private static let legacyAgentLabel = "local.hidpi4k"

    /// 改名前的应用名与日志名，只在安装、卸载时清理。
    static let previousAppName = "HiDPI"

    /// 改名前的 bundle id，用来认出仍在运行的旧实例。
    private static let previousBundleID = "local.hidpi4k"

    /// 停掉仍在运行的改名前的实例。
    ///
    /// 两个实例同时持有虚拟屏时，彼此都会把对方的虚拟屏当成物理屏（已由控制器按名字排除），
    /// 用户也会看到两组图标。这里只负责让它退出，不等待 —— 收尾靠控制器的排除逻辑。
    static func terminatePreviousInstance() {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == previousBundleID }
        for app in running {
            Log.info("HiDPI 2K: 停掉仍在运行的改名前实例（pid %d）", app.processIdentifier)
            app.terminate()
        }
    }

    private static var agentPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(legacyAgentLabel).plist")
    }

    private static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/HiDPI4K")
    }

    private static var legacyLog: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/hidpi4k.log")
    }

    /// 启动时调用：若发现旧版守护进程在跑，就把它停掉并删除。
    static func migrateIfNeeded() {
        let fm = FileManager.default
        let hasAgent = fm.fileExists(atPath: agentPlist.path)
        let hasSupport = fm.fileExists(atPath: supportDir.path)
        guard hasAgent || hasSupport else { return }

        bootoutAgent()
        try? fm.removeItem(at: agentPlist)
        try? fm.removeItem(at: supportDir)
        try? fm.removeItem(at: legacyLog)

        Log.info("HiDPI 2K: 已清理旧版 CLI 守护进程")
    }

    /// 深度卸载时也要清一遍（防止用户重装过旧版）
    static func removeAll() {
        bootoutAgent()
        let fm = FileManager.default
        try? fm.removeItem(at: agentPlist)
        try? fm.removeItem(at: supportDir)
        try? fm.removeItem(at: legacyLog)
    }

    private static func bootoutAgent() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["bootout", "gui/\(getuid())/\(legacyAgentLabel)"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }
}

import Foundation

/// 清理早期 CLI 版本（LaunchAgent 守护进程）留下的痕迹。
/// App 自带虚拟屏能力，不需要外部守护进程；两者同时运行会各建一块虚拟屏。
enum LegacyCleanup {

    private static let agentLabel = "local.hidpi4k"

    private static var agentPlist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(agentLabel).plist")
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

        Log.info("HiDPI: 已清理旧版 CLI 守护进程")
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
        process.arguments = ["bootout", "gui/\(getuid())/\(agentLabel)"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }
}

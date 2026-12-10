import AppKit
import ServiceManagement

/// 深度卸载：把机器恢复到安装前的状态。
///
/// 这套方案本身几乎没有系统级落点（没有驱动、没改 /Library、没动 SIP），
/// 所以需要删的就四样：App 本体、登录项、偏好域，以及历史遗留的
/// ColorSync 描述文件（旧版本换身份号造成的，不删会一直拖慢 colorsyncd）。
enum Uninstaller {

    /// `restoreOriginalResolution` 为真时，卸载前把跑在系统原生 HiDPI 上的屏切回原始
    /// 分辨率。虚拟屏路径由 `shutdown()` 自动恢复；原生档位是系统设置，删掉 App 不会
    /// 改回来，才需要这一项。
    static func performAndQuit(controller: VirtualDisplayController,
                               restoreOriginalResolution: Bool) {
        // 1. 先释放虚拟屏，让屏幕立刻回到原始分辨率
        controller.shutdown()

        // 1.1 系统原生档位要显式改回。等一会儿再读：虚拟屏刚释放时
        //     WindowServer 还没把物理屏摆回桌面，此刻读到的模式表属于虚拟屏。
        if restoreOriginalResolution {
            Thread.sleep(forTimeInterval: 0.8)
            controller.restoreOriginalResolution()
        }

        // 2. 注销登录项
        do {
            try SMAppService.mainApp.unregister()
        } catch {
            Log.info("HiDPI 2K: 注销登录项失败 \(error.localizedDescription)")
        }

        // 3. 清掉旧版 CLI 残留（如果用户装过）
        LegacyCleanup.removeAll()

        // 4. 删除偏好域
        Preferences.wipe()

        // 5. 清掉 /Library/ColorSync 里本 App 遗留的描述文件。
        //    这一步需要管理员权限，所以放在最后 —— 前面的清理已经完成了，
        //    即使用户取消授权，App 本身也已经被正确卸载。
        pruneColorSyncProfiles()

        // 6. App 不能删自己，交给一个临时脚本等进程退出后再删
        removeSelfAndExit()

        NSApp.terminate(nil)
    }

    /// 删掉 `/Library/ColorSync/Profiles/Displays` 里本 App 生成的描述文件。
    ///
    /// 这些 ICC 是 WindowServer 给每个虚拟显示器身份注册的，系统从不回收。
    /// 旧版本每次重建虚拟屏都换身份号，两天能堆两百个，ColorSync 每次启动都要
    /// 重新注册一遍，CPU 直接打满。卸载时必须一起清掉，否则等于没卸干净。
    ///
    /// 删除前先 `chflags nouchg`：旧版本提供过冻结全部描述文件的功能，被冻结（uchg）的
    /// 文件 `find -delete` 删不掉，结果是「提示成功但文件还在」。
    ///
    /// 解冻范围是目录下全部 `*.icc`，不只是本 App 造的那些：旧版本的冻结项作用于全部
    /// 描述文件，只解自己那几个的话，卸载后系统里还留着别人被冻结的文件，
    /// 校色软件会莫名其妙写不进去，用户也找不到原因。深度卸载的语义是恢复安装前状态。
    private static func pruneColorSyncProfiles() {
        guard ColorSyncHygiene.staleProfileCount() > 0 else { return }

        let script = """
        do shell script "/usr/bin/find /Library/ColorSync/Profiles/Displays -maxdepth 1 -name '*.icc' -exec /usr/bin/chflags nouchg {} + 2>/dev/null; /usr/bin/find /Library/ColorSync/Profiles/Displays -maxdepth 1 -name 'HiDPI *.icc' -delete 2>/dev/null; /usr/bin/killall -9 colorsyncd colorsync.displayservices colorsync.useragent 2>/dev/null; /bin/echo ok" with administrator privileges with prompt "解除色彩描述文件冻结并清理 HiDPI 遗留文件"
        """

        var errorInfo: NSDictionary?
        _ = NSAppleScript(source: script)?.executeAndReturnError(&errorInfo)

        if let errorInfo {
            let message = (errorInfo[NSAppleScript.errorMessage] as? String) ?? "未知错误"
            Log.info("HiDPI 2K: 清理 ColorSync 描述文件失败 \(message)")
        } else {
            Log.info("HiDPI 2K: 已解除冻结并清理 ColorSync 描述文件")
        }
    }

    private static func removeSelfAndExit() {
        guard let bundlePath = Bundle.main.bundlePath as String?,
              bundlePath.hasSuffix(".app") else { return }

        let pid = ProcessInfo.processInfo.processIdentifier

        // 改名前的产物：应用本体与日志。旧版可能还在跑，先按路径停掉再删，
        // 否则进程会带着已删除的 inode 继续活着，虚拟屏也留着不放。
        let previousApp = "/Applications/\(LegacyCleanup.previousAppName).app"
        let logsDir = ("~/Library/Logs" as NSString).expandingTildeInPath
        let previousLogs = [Log.previousFileName, Log.previousFileName + ".old"]
            .map { "\(logsDir)/\($0)" }
            .map(shellQuote)
            .joined(separator: " ")

        let script = """
        #!/bin/bash
        # 等本进程真正退出（最多 10 秒）
        for i in $(seq 1 100); do
            if ! kill -0 \(pid) 2>/dev/null; then break; fi
            sleep 0.1
        done
        pkill -f \(shellQuote(previousApp + "/Contents/MacOS/")) 2>/dev/null || true
        rm -rf \(shellQuote(previousApp))
        rm -f \(shellQuote(bundlePath))
        rm -f \(shellQuote("\(logsDir)/\(Log.fileName)")) \(shellQuote("\(logsDir)/\(Log.fileName).old")) \(previousLogs)
        """

        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hidpi2k-uninstall-\(pid).sh")

        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: scriptURL.path
            )
        } catch {
            Log.info("HiDPI 2K: 写卸载脚本失败 \(error.localizedDescription)")
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [scriptURL.path]
        // 脱离本进程，避免被一起终止
        try? process.run()
    }

    private static func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

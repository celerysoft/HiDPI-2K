import Foundation

/// 检测并清理本 App 历史上遗留的 ColorSync 描述文件，并提供锁定能力。
///
/// 背景：每次 WindowServer 见到一个新的虚拟显示器身份，就会往
/// /Library/ColorSync/Profiles/Displays 注册一份 `HiDPI <宽>x<高>-<UUID>.icc`。
/// 这些文件不会自动回收。数量攒到几百个后，colorsyncd 每次启动都要全部重注册一遍，
/// 会把 CPU 吃满甚至导致整机冻死（这正是旧版本换 serialNum 造成的后果）。
///
/// 新版本已经让身份号保持稳定，但 colorsyncd 仍会周期性重建目录里的描述文件。
/// 双外接屏实测下这个循环会让 colorsync.useragent 持续占满一个核，只有把这些文件
/// 设为 uchg（immutable）才能止住 —— 于是有了 `lockAll`。
///
/// 注意：新建虚拟屏会注册一份**未锁定**的 ICC，所以锁过之后再启用新身份，循环会复发，
/// 需要再锁一次。菜单据此按「当前未锁定数量」显示这一项。
enum ColorSyncHygiene {

    private static let profilesDir = URL(fileURLWithPath: "/Library/ColorSync/Profiles/Displays")

    /// 超过这个数量就在菜单里提示清理
    static let warnThreshold = 20

    private static let namePrefix = "HiDPI "
    private static let nameSuffix = ".icc"

    /// 本 App 遗留的描述文件名称（`HiDPI <w>x<h>-<UUID>.icc` / `HiDPI 4K-<UUID>.icc`）
    static func isOurs(_ name: String) -> Bool {
        name.hasPrefix(namePrefix) && name.hasSuffix(nameSuffix)
    }

    /// 当前残留数量。目录不可读（未授权）时返回 0，不打扰用户。
    static func staleProfileCount() -> Int {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: profilesDir.path) else {
            return 0
        }
        return items.filter(isOurs).count
    }

    /// 是否需要提示清理
    static var needsCleanup: Bool {
        staleProfileCount() > warnThreshold
    }

    /// 目录里还没有设置 uchg 的 `.icc` 数量。
    ///
    /// 统计全部描述文件而不只是本 App 造的那些：重建循环对所有文件都成立，
    /// 只锁一部分的话剩下的仍会被周期性改写。
    /// 目录不可读或没有文件时返回 0。
    static func unlockedProfileCount() -> Int {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: profilesDir.path) else {
            return 0
        }
        return items.filter { $0.hasSuffix(nameSuffix) }
            .filter { !isImmutable(profilesDir.appendingPathComponent($0).path) }
            .count
    }

    private static func isImmutable(_ path: String) -> Bool {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return (attrs?[.immutable] as? NSNumber)?.boolValue ?? false
    }

    /// 目录里已设置 uchg 的 `.icc` 数量。为 0 时菜单不必提供解锁项。
    static func lockedProfileCount() -> Int {
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: profilesDir.path) else {
            return 0
        }
        return items.filter { $0.hasSuffix(nameSuffix) }
            .filter { isImmutable(profilesDir.appendingPathComponent($0).path) }
            .count
    }

    /// 用管理员权限把全部 `.icc` 设为 uchg，并重启 ColorSync 服务。
    ///
    /// 锁定的代价是「之后一切写入都被拒绝」，包括硬件校色产生的更新 ——
    /// 所以菜单里必须把这个后果告诉用户，校色前要手动 `chflags nouchg` 解锁。
    ///
    /// - Parameter completion: 主线程回调，参数为仍未被冻结的文件数与错误信息（成功为 nil）
    static func lockAll(completion: @escaping (_ remaining: Int, _ error: String?) -> Void) {
        let script = """
        do shell script "/usr/bin/chflags uchg /Library/ColorSync/Profiles/Displays/*.icc 2>/dev/null; /usr/bin/killall -9 colorsyncd colorsync.displayservices colorsync.useragent 2>/dev/null; /bin/echo ok" with administrator privileges with prompt "锁定色彩描述文件，阻止 ColorSync 反复重建"
        """

        runAdmin(script: script, remaining: unlockedProfileCount, completion: completion)
    }

    /// 用管理员权限把全部 `.icc` 的 uchg 解掉。
    ///
    /// 解锁之后系统会重新开始重建这些文件，`colorsync.useragent` 也会被 fsevents 重新拉起。
    /// 这是硬件校色与「想恢复到系统默认行为」时必须付出的代价，菜单里要写明。
    ///
    /// - Parameter completion: 主线程回调，参数为仍处于锁定状态的文件数与错误信息（成功为 nil）
    static func unlockAll(completion: @escaping (_ remaining: Int, _ error: String?) -> Void) {
        let script = """
        do shell script "/usr/bin/chflags nouchg /Library/ColorSync/Profiles/Displays/*.icc 2>/dev/null; /usr/bin/killall -9 colorsyncd colorsync.displayservices colorsync.useragent 2>/dev/null; /bin/echo ok" with administrator privileges with prompt "解除色彩描述文件锁定"
        """

        runAdmin(script: script, remaining: lockedProfileCount, completion: completion)
    }

    /// 执行一段需要管理员权限的脚本，并在服务重启后回报剩余数量。
    ///
    /// ColorSync 服务被 kill 之后要过一小会儿才能读回真实状态，这里等 1.2 秒再统计，
    /// 否则会把「还没来得及更新」误报成没成功。
    private static func runAdmin(script: String,
                                 remaining: @escaping () -> Int,
                                 completion: @escaping (Int, String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var errorInfo: NSDictionary?
            let result = NSAppleScript(source: script)?.executeAndReturnError(&errorInfo)

            Thread.sleep(forTimeInterval: 1.2)
            let count = remaining()

            DispatchQueue.main.async {
                if let errorInfo {
                    let message = (errorInfo[NSAppleScript.errorMessage] as? String)
                        ?? (errorInfo[NSAppleScript.errorBriefMessage] as? String)
                        ?? "未知错误"
                    completion(count, message)
                } else if result?.stringValue == "ok" {
                    completion(count, nil)
                } else {
                    completion(count, "操作未完成（可能已取消授权）")
                }
            }
        }
    }

    /// 用管理员权限删除残留描述文件，并重启 ColorSync 服务让它重新生成干净的。
    ///
    /// 删除前必须先 `chflags nouchg`：`find -delete` 对 uchg 文件只会静默失败，
    /// 锁过的机器上「清理成功」却一个文件都没少。
    ///
    /// - Parameter completion: 主线程回调，参数为清理后的剩余数量与错误信息（成功为 nil）
    static func prune(completion: @escaping (_ remaining: Int, _ error: String?) -> Void) {
        // 只删本 App 造的那些，别碰系统自带和用户自装的色彩配置
        let script = """
        do shell script "/usr/bin/find /Library/ColorSync/Profiles/Displays -maxdepth 1 -name 'HiDPI *.icc' -exec /usr/bin/chflags nouchg {} + 2>/dev/null; /usr/bin/find /Library/ColorSync/Profiles/Displays -maxdepth 1 -name 'HiDPI *.icc' -delete 2>/dev/null; /usr/bin/killall -9 colorsyncd colorsync.displayservices colorsync.useragent 2>/dev/null; /bin/echo ok" with administrator privileges with prompt "清理 HiDPI 残留的色彩描述文件"
        """

        DispatchQueue.global(qos: .userInitiated).async {
            var errorInfo: NSDictionary?
            let result = NSAppleScript(source: script)?.executeAndReturnError(&errorInfo)

            let remaining = staleProfileCount()

            DispatchQueue.main.async {
                if let errorInfo {
                    let message = (errorInfo[NSAppleScript.errorMessage] as? String)
                        ?? (errorInfo[NSAppleScript.errorBriefMessage] as? String)
                        ?? "未知错误"
                    completion(remaining, message)
                } else if result?.stringValue == "ok" {
                    completion(remaining, nil)
                } else {
                    completion(remaining, "清理未完成（可能已取消授权）")
                }
            }
        }
    }
}

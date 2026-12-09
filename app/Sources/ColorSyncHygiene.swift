import Foundation

/// 检测并清理本 App 历史上遗留的 ColorSync 描述文件。
///
/// 背景：每次 WindowServer 见到一个新的虚拟显示器身份，就会往
/// /Library/ColorSync/Profiles/Displays 注册一份 `HiDPI <宽>x<高>-<UUID>.icc`。
/// 这些文件不会自动回收。数量攒到几百个后，colorsyncd 每次启动都要全部重注册一遍，
/// 会把 CPU 吃满甚至导致整机冻死（这正是旧版本换 serialNum 造成的后果）。
///
/// 新版本已经让身份号保持稳定，不会再产生新垃圾；但老机器上已经堆下的那些需要清一次。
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

    /// 用管理员权限删除残留描述文件，并重启 ColorSync 服务让它重新生成干净的。
    ///
    /// - Parameter completion: 主线程回调，参数为清理后的剩余数量与错误信息（成功为 nil）
    static func prune(completion: @escaping (_ remaining: Int, _ error: String?) -> Void) {
        // 只删本 App 造的那些，别碰系统自带和用户自装的色彩配置
        let script = """
        do shell script "/usr/bin/find /Library/ColorSync/Profiles/Displays -maxdepth 1 -name 'HiDPI *.icc' -delete 2>/dev/null; /usr/bin/killall -9 colorsyncd colorsync.displayservices colorsync.useragent 2>/dev/null; /bin/echo ok" with administrator privileges with prompt "清理 HiDPI 残留的色彩描述文件"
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

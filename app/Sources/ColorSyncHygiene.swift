import Foundation

/// 检测并清理本 App 历史上遗留的 ColorSync 描述文件。
///
/// 背景：每次 WindowServer 见到一个**新的**虚拟显示器身份，就会往
/// /Library/ColorSync/Profiles/Displays 注册一份 `HiDPI <宽>x<高>-<UUID>.icc`。
/// 这些文件不会自动回收。旧版本每次重建虚拟屏都换身份号，两天能堆两百多个，
/// colorsyncd 每次启动都要全部重注册一遍，会把 CPU 吃满甚至冻死整机。
///
/// 新版本让身份号保持稳定，同一块屏在创建与重建之间复用同一个 UUID，
/// 实测反复切换不再产生新的 ICC 与 UUID（记录见 AGENTS.md）。
/// 清理入口因此只服务于旧版本遗留的文件，以及极少数换身份槽位后新增的那几份。
///
/// 早期版本还提供过 `chflags uchg` 冻结全部描述文件的功能，用来压住
/// colorsyncd 的周期性重建。实测那只是把写入开销挡在门外：真正的瓶颈是
/// /Library/Caches/ColorSync/com.apple.colorsync.devices 里累积的幽灵设备条目，
/// 每轮 XPC 请求都要整份重新解析。注册表瘦身后重建循环的开销可以忽略，
/// 冻结已无必要，该功能已移除。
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
    /// 删除前先 `chflags nouchg`：旧版本冻结过的文件 `find -delete` 删不掉，
    /// 「清理成功」却一个文件都没少。现在本 App 不再加这个标记，
    /// 这一步只用于清理旧版本留下的冻结。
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

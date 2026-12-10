import Foundation

/// 菜单里的状态文案。
///
/// 只有一层：每块屏的名字下面各挂一行说明（走哪条路径、逻辑尺寸、刷新率）。
/// 早前菜单顶部还有一行总概述，屏名下面已经写清了同样的信息，属于重复，
/// 且「N 块屏 · HiDPI 已启用」读起来别扭，已移除。屏幕状态的汇总现在只出现在
/// 状态栏图标的小圆点与悬浮提示里。
///
/// 用词固定为三套，不共用「原生」一词：
/// - 原始：显示器自己的像素分辨率
/// - 系统 HiDPI：macOS 自带的 HiDPI 档位，App 退出后仍生效
/// - 虚拟屏：本 App 创建并镜像的虚拟屏，App 退出即消失
enum StatusRowText {

    /// 一块屏当前的路径。
    enum Path: Equatable {
        case original
        case systemHiDPI
        case virtualDisplay
    }

    struct Screen {
        let name: String
        let path: Path
        /// 当前生效的逻辑尺寸
        let width: Int
        let height: Int
        /// 当前刷新率，未知时为 0
        let hz: Double

        init(name: String, path: Path, width: Int = 0, height: Int = 0, hz: Double = 0) {
            self.name = name
            self.path = path
            self.width = width
            self.height = height
            self.hz = hz
        }
    }

    // MARK: - 每块屏的说明行

    /// 某块屏的说明行。
    ///
    /// 三种路径同一种句式：`<路径> · <逻辑尺寸> · <刷新率>`，
    /// 方便竖着扫读时直接比对哪块屏走的是哪条路。
    ///
    /// 不再追加「退出后仍生效」「退出即恢复」：本 App 没有退出菜单项，用户关不掉它，
    /// 这类后缀读起来是噪音。两条路径退出后的差别写在 README 与说明窗口里。
    static func screenLine(_ screen: Screen) -> String {
        let size = screen.width > 0 && screen.height > 0
            ? "\(screen.width) × \(screen.height)"
            : "尺寸未知"
        let hz = screen.hz > 0 ? String(format: " · %.0f Hz", screen.hz) : ""

        switch screen.path {
        case .original:
            return "原始 \(size)\(hz)"
        case .systemHiDPI:
            return "系统 HiDPI · \(size)\(hz)"
        case .virtualDisplay:
            return "虚拟屏 · \(size)\(hz)"
        }
    }

    /// 悬浮提示用的逐屏明细。
    static func tooltip(screens: [Screen]) -> String {
        guard !screens.isEmpty else { return "未检测到显示器" }
        return screens.map { "\($0.name)：\(screenLine($0))" }.joined(separator: "；")
    }
}

import Foundation

/// 菜单里的状态文案。
///
/// 分成两层：第一行只做总概述（几块屏、几块在跑 HiDPI），每块屏的名字下面
/// 各挂一行说明（走哪条路径、逻辑尺寸、刷新率）。第一行不再堆路径与尺寸，
/// 因为一行里混三类信息读不明白；细节放在它所属的那块屏旁边，指代才清晰。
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

    // MARK: - 第一行：总概述

    /// 菜单第一行。
    ///
    /// 只说「几块屏里有几块在跑 HiDPI」。「未检测到显示器」必须与「全部原始分辨率」
    /// 分开：前者是硬件没识别到，后者是 HiDPI 没开，处理方式完全不同。
    static func summaryLine(screens: [Screen]) -> String {
        guard !screens.isEmpty else { return "未检测到显示器" }

        let hiDPI = screens.filter { $0.path != .original }.count
        if hiDPI == 0 {
            return "\(screens.count) 块屏 · HiDPI 未启用"
        }
        if hiDPI == screens.count {
            return "\(screens.count) 块屏 · HiDPI 已启用"
        }
        return "\(screens.count) 块屏 · \(hiDPI) 块 HiDPI"
    }

    // MARK: - 第二层：每块屏的说明行

    /// 某块屏的说明行。
    ///
    /// 三种路径同一种句式：`<路径> · <逻辑尺寸> · <刷新率>`，
    /// 方便竖着扫读时直接比对哪块屏走的是哪条路。
    ///
    /// 这一句必须出现在用户看得见的地方：系统 HiDPI 与虚拟屏退出 App 后的结果相反，
    /// 少了它，用户会以为「关了 App 就回到原始分辨率」，而系统 HiDPI 下并非如此。
    static func screenLine(_ screen: Screen) -> String {
        let size = screen.width > 0 && screen.height > 0
            ? "\(screen.width) × \(screen.height)"
            : "尺寸未知"
        let hz = screen.hz > 0 ? String(format: " · %.0f Hz", screen.hz) : ""

        switch screen.path {
        case .original:
            return "原始 \(size)\(hz)"
        case .systemHiDPI:
            return "系统 HiDPI · \(size)\(hz) · 退出后仍生效"
        case .virtualDisplay:
            return "虚拟屏 · \(size)\(hz) · 退出即恢复"
        }
    }

    /// 悬浮提示用的逐屏明细。
    static func tooltip(screens: [Screen]) -> String {
        guard !screens.isEmpty else { return "未检测到显示器" }
        return screens.map { "\($0.name)：\(screenLine($0))" }.joined(separator: "；")
    }
}

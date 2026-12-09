import Foundation

/// 刷新率档位。
///
/// 早期版本认为「虚拟屏刷新率必须比物理屏略低」，因此只声明了 60/120。实测推翻了这个前提：
/// 虚拟屏声明 144Hz 后镜像链路里物理屏与虚拟屏双双报 144.00Hz，与 144Hz 面板完全一致。
/// 限制从来不在硬件，只是模式表里没写那一档。
enum RefreshRates {

    /// 菜单里可供选择的档位（由高到低）。
    /// 唯一事实来源在 ObjC 桥接层 —— 建屏时声明进模式表的必须是同一份列表，
    /// 否则菜单会列出系统根本没声明的档位。
    static var selectable: [Double] {
        VDBSupportedRefreshRates().map(\.doubleValue)
    }

    static func label(_ hz: Double) -> String {
        String(format: "%.0f Hz", hz)
    }
}

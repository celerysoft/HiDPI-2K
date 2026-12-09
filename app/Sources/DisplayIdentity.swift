import Foundation

/// 物理屏标识到「身份盐值」的映射。
///
/// 为什么需要它：虚拟屏身份由 (vendorID, productID, serialNum) 决定，而 serialNum 只能
/// 从帧缓冲几何尺寸推导。两台 2560 × 1440 的显示器会得到同样的 3840 × 2160 帧缓冲，
/// 于是算出同一个 serialNum —— WindowServer 会把两块虚拟屏当成同一块，第二块建不起来。
///
/// 做法：按物理屏 UUID 分配一个 0…63 的整数，混入 serialNum 推导（见 VirtualDisplayBridge.m）。
/// * 同一块屏跨重启、跨拔插都取到同一个值，身份才稳定；
/// * 分配时取「当前未被占用的最小整数」，所以盐值总量上限只有 64 个，
///   不会像旧版那样每次创建都换一个身份、无限堆积 UUID 与 ICC；
/// * 记录放在与刷新率偏好同一个域（`local.hidpi4k`）里，深度卸载一并清掉。
enum DisplayIdentity {

    /// 盐值可用区间，与桥接层的 kSaltCount 一致。
    static let saltRange: ClosedRange<UInt32> = 0...63

    private static let prefix = "identitySalt."

    /// 取这块物理屏的盐值，没有就分配一个并持久化。
    static func salt(for identity: String) -> UInt32 {
        let store = Preferences.store
        let key = prefix + identity

        if store.object(forKey: key) != nil {
            let stored = store.integer(forKey: key)
            if let value = UInt32(exactly: stored), saltRange.contains(value) {
                return value
            }
            // 域被外部改坏（例如手工写入越界值）就当作没分配过，重新走一遍分配
        }

        let assigned = allocate(used: usageCounts(in: store))
        store.set(Int(assigned), forKey: key)
        Log.info("HiDPI 2K: 为物理屏 %@ 分配身份盐值 %u", identity, assigned)
        return assigned
    }

    /// 物理屏换了显示器 UUID：把盐值记录复制到新身份上。
    ///
    /// 必须跟着搬，否则新身份会分配一个新盐值，等于给同一块屏换一个虚拟屏身份 ——
    /// 系统会为它注册新的显示器 UUID 与 ICC 描述文件，正是身份复用要避免的开销。
    /// 旧身份的记录保留，系统把 UUID 换回去时仍取到同一个盐值。
    static func migrate(from old: String, to new: String) {
        guard !old.isEmpty, !new.isEmpty, old != new else { return }
        let store = Preferences.store
        guard let value = store.object(forKey: prefix + old) else { return }
        if store.object(forKey: prefix + new) == nil {
            store.set(value, forKey: prefix + new)
        }
    }

    /// 每个盐值当前被几块屏占用。用计数而不是集合，是为了在 64 个都被占满时还能挑出最空闲的。
    private static func usageCounts(in store: UserDefaults) -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for key in store.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let value = store.integer(forKey: key)
            guard value >= 0, saltRange.contains(UInt32(value)) else { continue }
            counts[value, default: 0] += 1
        }
        return counts
    }

    private static func allocate(used: [Int: Int]) -> UInt32 {
        for candidate in 0...63 where used[candidate] == nil {
            return UInt32(candidate)
        }
        // 64 个盐值全被占用：理论上需要同时接 64 块以上显示器才会走到这里。
        // 退化为「占用最少的那个」，两块屏共用盐值时最多是身份撞车（建屏失败后换槽位重试），
        // 不会让身份数量失控 —— 这正是这条约束要守住的东西。
        var best = 0
        var bestCount = Int.max
        for candidate in 0...63 {
            let count = used[candidate] ?? 0
            if count < bestCount {
                bestCount = count
                best = candidate
            }
        }
        Log.info("HiDPI 2K: 身份盐值已用满 64 个，复用盐值 %d（%d 块屏共用）", best, bestCount + 1)
        return UInt32(best)
    }
}

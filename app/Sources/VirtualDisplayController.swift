import AppKit
import CoreGraphics

/// 虚拟屏的两种目标状态
enum DisplayState {
    case native       // 原生 2560×1440
    case hidpi        // 3840×2160 帧缓冲，看起来 1920×1080

    var label: String {
        switch self {
        case .native: return "2560 × 1440"
        case .hidpi:  return "1920 × 1080 (HiDPI)"
        }
    }
}

/// 菜单需要的一块在线物理屏的信息。
///
/// 菜单不直接接触 DisplayUnit：单元的生命周期由控制器掌握，菜单只读一份摘要，
/// 再用 identity 把动作投回去。
struct DisplaySummary {
    let identity: String
    let displayID: CGDirectDisplayID
    let name: String
    let state: DisplayState
    /// 虚拟屏实际刷新率，未启用时为 0
    let refreshRate: Double
    /// 选定 / 即将使用的刷新率（没启用虚拟屏时也能读）
    let preferredRefreshRate: Double
    /// 这块面板在原生分辨率下能跑的最高刷新率。菜单只列出不超过它的档位。
    let maxRefreshRate: Double
    /// 系统原生 HiDPI 能力。屏幕正在镜像时为空 —— 那一刻的模式表属于镜像主屏，
    /// 拿它判断这块面板能不能原生 HiDPI 会得出错误结论。
    let native: NativeHiDPI.Capability?
}

protocol VirtualDisplayControllerDelegate: AnyObject {
    /// 状态或刷新率变化，需要刷新菜单
    func displayControllerDidUpdate(_ controller: VirtualDisplayController)
    /// 出现需要用户知道的问题。identity 指出是哪块屏出的问题，nil 表示无从归属。
    func displayController(_ controller: VirtualDisplayController,
                           didFailWith message: String,
                           identity: String?)
}

// MARK: - CoreGraphics 重配置回调

/// 必须是非捕获的全局函数，才能作为 C 函数指针交给 CG。
private func hidpiDisplayReconfigCallback(_ display: CGDirectDisplayID,
                                          _ flags: CGDisplayChangeSummaryFlags,
                                          _ userInfo: UnsafeMutableRawPointer?) {
    guard let userInfo else { return }
    let controller = Unmanaged<VirtualDisplayController>
        .fromOpaque(userInfo).takeUnretainedValue()
    controller.handleDisplayReconfiguration(flags)
}

/// 虚拟屏的协调者：持有进程级资源，把每块物理屏交给一个 DisplayUnit 管理。
///
/// 职责边界：
/// - 进程级资源在这里 —— 显示变化回调、探活子进程、兜底巡检、电源与会话状态；
/// - 每块屏自己的虚拟屏、镜像关系、修复预算在 DisplayUnit；
/// - 菜单只与控制器交互，不直接看见 DisplayUnit。
///
/// 多显示器下每块在线物理屏各有一套单元，互不影响：一块屏的修复预算耗尽只让它自己停手，
/// 其余屏继续自愈（见 `DisplayUnit.isHalted`）。
///
/// 关键约束（都是实测踩出来的）：
/// - 本进程的 CoreGraphics 连接在别人改过显示配置后会读到**过期状态**，
///   所以判断真实拓扑必须另起一个短命子进程（`--check`）去问 WindowServer；
/// - 修复动作必须是**有上限**的：每重建一次虚拟屏就有可能让系统分配新的显示器
///   UUID 与 ICC 描述文件，无上限重试会把系统拖死。
///
/// 单元字典的键是物理屏身份（UUID 字符串），不是 CGDirectDisplayID ——
/// 拔插一次 displayID 就会变，身份不会。
///
/// 本类的公开方法都要求在主线程调用：`NSScreen.screens` 与菜单操作都只能在主线程。
final class VirtualDisplayController: DisplayUnitHost {

    /// 低频兜底巡检间隔。事件回调已经覆盖绝大多数情况，这里只防漏。
    private static let safetyProbeInterval: TimeInterval = 15

    /// 事件抖动后的去抖延迟（WindowServer 一次切换会连发多个回调）
    private static let reconfigureDebounce: TimeInterval = 0.8

    /// 唤醒 / 解锁之后的静默期。WindowServer 把新拓扑落地要几秒，
    /// 这段时间的探活结果全是噪音，不能当成故障去修。
    private static let wakeSettleWindow: TimeInterval = 4

    weak var delegate: VirtualDisplayControllerDelegate?

    /// 全局动作闸门，单元通过 DisplayUnitHost 读取
    let gate = DisplaysGate()

    /// 当前受管的物理屏单元，键为物理屏身份
    private var units: [String: DisplayUnit] = [:]

    private(set) var lastError: String?

    private var safetyTimer: Timer?
    private var pendingCheck: DispatchWorkItem?
    private var probeInFlight = false
    private var isObserving = false

    /// 正在应用桌面排列。排列本身会触发显示配置回调，没有这个闸门会自激。
    private var isArranging = false
    private var arrangeWork: DispatchWorkItem?
    private var arrangeFallback: DispatchWorkItem?

    /// 锁屏 / 睡眠期间被搁置的状态切换，等解锁后再执行
    private var pendingStates: [String: DisplayState] = [:]

    /// 进入睡眠或屏幕关闭时，哪些屏正跑在系统原生 HiDPI 上、逻辑尺寸是多少。
    ///
    /// 长睡眠唤醒后 WindowServer 会把面板退回原始分辨率（实测两块 1440p 面板
    /// 都回到 2560 × 1440 1:1），原生档位是系统设置但不保证被沿用，需要自己补回。
    /// 只补沉睡之前确实在 HiDPI 的屏：用户手工在系统设置里改成 1:1 的屏不该被抢回来。
    private var nativeHiDPIAtSuspend: [String: (width: Int, height: Int)] = [:]

    /// 唤醒后补原生档位的待执行任务，重复进入睡眠时取消
    private var nativeRestoreWork: DispatchWorkItem?

    /// 等解锁的兜底轮询（防止漏掉解锁通知后一直不恢复）
    private var unlockWatch: DispatchWorkItem?

    /// 系统状态通知的 token，退出时注销
    private var systemObservers: [NSObjectProtocol] = []

    /// 可选刷新率档位（与建屏时使用的同一份列表）
    var availableRefreshRates: [Double] {
        RefreshRates.selectable
    }

    /// 总体状态：任一块屏处于 HiDPI 即为 HiDPI。
    var state: DisplayState {
        units.values.contains { $0.state == .hidpi } ? .hidpi : .native
    }

    /// 任一单元的实际刷新率（多屏取最高的一块）。菜单已改为逐屏展示，
    /// 这里留给需要单值的调用方。
    var refreshRate: Double {
        units.values.filter { $0.state == .hidpi }.map(\.refreshRate).max() ?? 0
    }

    /// 菜单数据源。按在线顺序列出全部物理屏，主屏排在最前。
    var displaySummaries: [DisplaySummary] {
        physicalDisplays().map { target in
            let unit = units[target.identity]
            // 原生 HiDPI 档位没有单元，不能只看单元状态：系统原生切过去之后
            // units 里没有这块屏的记录，状态会误判成原生。
            let native = nativeCapability(of: target.displayID)
            let state: DisplayState
            if let unit, unit.state == .hidpi {
                state = .hidpi
            } else if native?.isHiDPIActive == true {
                state = .hidpi
            } else {
                state = .native
            }
            return DisplaySummary(
                identity: target.identity,
                displayID: target.displayID,
                name: target.name,
                state: state,
                refreshRate: unit?.refreshRate
                    ?? (native?.isHiDPIActive == true ? Double(native?.currentRefreshRate ?? 0) : 0),
                // 待生效档位跟着当前路径走：原生档位与虚拟屏各有一套偏好，
                // 拿错一套会让菜单在另一条路径的档位上打勾。
                preferredRefreshRate: unit?.preferredRefreshRate
                    ?? (native?.isHiDPIActive == true
                        ? Double(preferredNativeRefreshRate(for: target.displayID,
                                                           identity: target.identity,
                                                           capability: native))
                        : virtualRefreshRate(for: target.displayID, identity: target.identity)),
                maxRefreshRate: maxRefreshRate(for: target.displayID, identity: target.identity),
                native: native
            )
        }
    }

    /// 这块屏的原生 HiDPI 能力。正在镜像时模式表属于镜像主屏，返回 nil。
    private func nativeCapability(of displayID: CGDirectDisplayID) -> NativeHiDPI.Capability? {
        guard displayID != kCGNullDirectDisplay,
              CGDisplayMirrorsDisplay(displayID) == kCGNullDirectDisplay else { return nil }
        return NativeHiDPI.capability(of: displayID)
    }

    deinit {
        stopObserving()
        stopWatchingSystemState()
    }

    // MARK: - 启动

    /// 应用启动时调用：清理旧版 CLI 守护进程，并恢复上次的状态
    func start() {
        LegacyCleanup.migrateIfNeeded()
        startWatchingSystemState()
        migrateLegacyPreferencesIfNeeded()

        guard Preferences.restoreHiDPIOnLaunch else {
            notifyUpdate()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            // 开机自动登录后如果立刻锁屏，这时候建屏必然失败，等解锁再来
            if self.gate.isSuspended {
                self.queuePendingRestore()
                Log.info("HiDPI 2K: 启动时处于锁屏，等解锁后再恢复")
                return
            }
            // 恢复之前先对齐单元：上次运行留下的孤儿虚拟屏对应的物理屏可能换了 UUID，
            // 不先认领就会给它再建一套虚拟屏
            self.reconcileUnits()
            self.restoreEnabledUnits()
        }
    }

    /// v1.0 只有一个全局「启动时恢复」开关，且只认领像素面积最大的一块屏。
    /// 升级后改为按屏记录，这里把旧开关补记到同一块屏上，避免升级后突然什么都不恢复。
    ///
    /// 只做一次：补记完就清掉旧开关。否则用户把全部屏切回原生后，旧开关会让
    /// 「启动时恢复」在下次开机时复活。
    private func migrateLegacyPreferencesIfNeeded() {
        guard Preferences.legacyRestoreFlag, Preferences.enabledIdentities.isEmpty else { return }
        guard let legacy = physicalDisplays().max(by: { $0.pixelArea < $1.pixelArea }) else {
            return
        }
        Preferences.setEnabled(true, for: legacy.identity)
        Preferences.consumeLegacyRestoreFlag()
        Log.info("HiDPI 2K: 迁移旧版本偏好，把「启动时恢复」记到 %@ 上", legacy.name)
    }

    /// 只恢复上次选择过 HiDPI 的那几块屏
    private func restoreEnabledUnits() {
        for target in physicalDisplays() where Preferences.isEnabled(target.identity) {
            apply(.hidpi, to: target, silentIfFailed: true)
        }
        notifyUpdate()
    }

    /// 把「本该恢复的屏」记进待办，解锁后再补上
    private func queuePendingRestore() {
        for target in physicalDisplays() where Preferences.isEnabled(target.identity) {
            pendingStates[target.identity] = .hidpi
        }
    }

    // MARK: - 切换

    /// 对一块屏切换状态。identity 来自菜单摘要，屏可能已经拔掉。
    func apply(_ newState: DisplayState, to identity: String, silentIfFailed: Bool = false) {
        guard !gate.isSuspended else {
            // 睡眠 / 锁屏期间改显示配置不会真正生效，先记下来，解锁后再做。
            // 选择同时落盘：中间若重启，这个决定不该丢。
            pendingStates[identity] = newState
            Preferences.setEnabled(newState == .hidpi, for: identity)
            notifyUpdate()
            return
        }

        guard let target = physicalDisplay(for: identity) else {
            // 这块屏已经不在线（菜单是上一秒构建的）：只落盘，等它回来再恢复
            Preferences.setEnabled(newState == .hidpi, for: identity)
            notifyUpdate()
            return
        }
        apply(newState, to: target, silentIfFailed: silentIfFailed)
    }

    /// 逐块屏启用 / 关闭，已处于目标状态的直接跳过，保持幂等。
    func applyToAll(_ newState: DisplayState) {
        guard !gate.isSuspended else {
            for target in physicalDisplays() {
                pendingStates[target.identity] = newState
                Preferences.setEnabled(newState == .hidpi, for: target.identity)
            }
            notifyUpdate()
            return
        }

        for target in physicalDisplays() where currentState(of: target) != newState {
            apply(newState, to: target)
        }
        notifyUpdate()
    }

    private func currentState(of target: PhysicalDisplay) -> DisplayState {
        if let unit = units[target.identity], unit.state == .hidpi { return .hidpi }
        if nativeCapability(of: target.displayID)?.isHiDPIActive == true { return .hidpi }
        return .native
    }

    /// 单块屏的实际切换。已处于目标状态时不重建 ——
    /// 重复点同一个菜单项会把虚拟屏销毁重建一次，每次都多一个显示器身份。
    private func apply(_ newState: DisplayState,
                       to target: PhysicalDisplay,
                       silentIfFailed: Bool = false) {
        switch newState {
        case .native:
            // 原生 HiDPI 档位没有单元：这种情况要把面板切回原生分辨率，
            // 只清偏好是不够的，屏幕会停在 1920 × 1080 的 HiDPI 上。
            if units[target.identity] == nil,
               nativeCapability(of: target.displayID)?.isHiDPIActive == true {
                restoreNativeResolution(of: target, silentIfFailed: silentIfFailed)
                Preferences.setEnabled(false, for: target.identity)
                notifyUpdate()
                return
            }

            guard let unit = units[target.identity] else {
                Preferences.setEnabled(false, for: target.identity)
                notifyUpdate()
                return
            }
            unit.rebind(displayID: target.displayID)
            guard unit.state != .native else {
                Preferences.setEnabled(false, for: target.identity)
                notifyUpdate()
                return
            }
            unit.apply(.native)
            syncObservation()
            Preferences.setEnabled(false, for: target.identity)
            notifyUpdate()
            // 虚拟屏释放后物理屏会自己回到桌面上，但落点由 WindowServer 决定。
            // 等它回来再把主屏与左右顺序摆正。
            scheduleArrange(delay: 1.5)

        case .hidpi:
            // 原生档位优先：不建屏、不镜像，也就没有虚拟屏带来的那一串约束。
            if applyPreferredNativeHiDPI(to: target, silentIfFailed: silentIfFailed) {
                notifyUpdate()
                return
            }

            // 建屏之前桌面还是原生的：只有这一刻能读出用户真正的主屏是谁。
            captureNativeLayoutIfNeeded()
            let unit = unit(for: target)
            guard unit.state != .hidpi else {
                notifyUpdate()
                return
            }
            unit.apply(.hidpi, silentIfFailed: silentIfFailed)
            notifyUpdate()
        }
    }

    // MARK: - 原生 HiDPI

    /// 默认目标逻辑尺寸。与虚拟屏方案一致，1440p 面板看起来像 1920 × 1080。
    private static let preferredNativeWidth = 1920
    private static let preferredNativeHeight = 1080

    /// 尝试用系统原生档位达成 HiDPI。返回 true 表示目标已达成，不需要建虚拟屏。
    ///
    /// 虚拟屏正在跑时不能直接切原生模式：物理屏此刻是镜像从属，改它自己的模式会被拒绝
    /// 或落到镜像主屏上。顺序是先释放虚拟屏，等它回到桌面，再切原生档位。
    private func applyPreferredNativeHiDPI(to target: PhysicalDisplay,
                                           silentIfFailed: Bool) -> Bool {
        guard let capability = nativeCapability(of: target.displayID),
              capability.isNativeAvailable else { return false }

        if capability.currentIsHiDPI,
           capability.currentWidth == Self.preferredNativeWidth,
           capability.currentHeight == Self.preferredNativeHeight {
            // 已经在目标档位上，重复点击不得重建任何东西。
            if let unit = units[target.identity], unit.state == .hidpi {
                unit.apply(.native)
                syncObservation()
            }
            Preferences.setEnabled(true, for: target.identity)
            Preferences.setNativeLogicalSize(width: Self.preferredNativeWidth,
                                             height: Self.preferredNativeHeight,
                                             for: target.identity)
            return true
        }

        Preferences.setEnabled(true, for: target.identity)

        if let unit = units[target.identity], unit.state == .hidpi || unit.bridge.isActive {
            unit.rebind(displayID: target.displayID)
            unit.apply(.native)
            syncObservation()
            // 释放是异步的：等虚拟屏消失、物理屏回到桌面再切原生模式。
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self else { return }
                self.switchToNative(preferredOn: target, silentIfFailed: silentIfFailed)
            }
            return true
        }

        return switchToNative(preferredOn: target, silentIfFailed: silentIfFailed)
    }

    /// 把面板切到默认的原生 HiDPI 档位，切不动就退回虚拟屏。
    @discardableResult
    private func switchToNative(preferredOn target: PhysicalDisplay,
                                silentIfFailed: Bool) -> Bool {
        // 释放虚拟屏之后 displayID 可能变，以最新的在线值为准。
        let displayID = physicalDisplay(for: target.identity)?.displayID ?? target.displayID
        guard displayID != kCGNullDirectDisplay else { return false }

        // 带上这块屏存下的档位。早前这里不传，`apply` 取了档位表里最高的一档，
        // 用户选的 60Hz 在启用后会被静默改成 144Hz。
        let hz = preferredNativeRefreshRate(for: displayID, identity: target.identity,
                                           target: (Self.preferredNativeWidth,
                                                    Self.preferredNativeHeight))
        let swapped = NativeHiDPI.apply(width: Self.preferredNativeWidth,
                                       height: Self.preferredNativeHeight,
                                       refreshRate: hz,
                                       to: displayID)
        if swapped {
            Log.info("HiDPI 2K: %@ 使用系统 HiDPI %d × %d @ %d Hz",
                     target.name, Self.preferredNativeWidth, Self.preferredNativeHeight, hz)
            Preferences.setNativeLogicalSize(width: Self.preferredNativeWidth,
                                             height: Self.preferredNativeHeight,
                                             for: target.identity)
            notifyUpdate()
            return true
        }

        if !silentIfFailed { Log.info("HiDPI 2K: %@ 的系统 HiDPI 档位切换失败，退回虚拟屏", target.name) }
        return false
    }

    /// 把面板切回原生分辨率（1:1 像素映射），并释放可能存在的虚拟屏。
    private func restoreNativeResolution(of target: PhysicalDisplay, silentIfFailed: Bool) {
        guard let capability = nativeCapability(of: target.displayID),
              let nativeSize = capability.nativeSize else { return }
        let applied = NativeHiDPI.applyLogical(width: nativeSize.width, height: nativeSize.height,
                                               hiDPI: false, to: target.displayID)
        if applied {
            Log.info("HiDPI 2K: %@ 切回原始分辨率 %d × %d", target.name, nativeSize.width, nativeSize.height)
        } else if !silentIfFailed {
            Log.info("HiDPI 2K: %@ 切回原始分辨率失败", target.name)
        }
    }

    /// 菜单选中某个原生档位（可以是 1344 × 756 之类非默认尺寸）。
    func applyNativeMode(width: Int, height: Int, to identity: String) {
        guard !gate.isSuspended else {
            // 睡眠与锁屏期间改显示配置不生效，与虚拟屏路径一致：先记意愿，不硬来。
            Preferences.setEnabled(true, for: identity)
            notifyUpdate()
            return
        }
        guard let target = physicalDisplay(for: identity) else {
            notifyUpdate()
            return
        }

        // 这块屏若在跑虚拟屏，先释放，再切原生档位。
        if let unit = units[identity], unit.state == .hidpi || unit.bridge.isActive {
            unit.rebind(displayID: target.displayID)
            unit.apply(.native)
            syncObservation()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self,
                      let current = self.physicalDisplay(for: identity) else { return }
                NativeHiDPI.apply(width: width, height: height,
                                  refreshRate: self.preferredNativeRefreshRate(
                                    for: current.displayID, identity: identity,
                                    target: (width, height)),
                                  to: current.displayID)
                self.notifyUpdate()
            }
            Preferences.setEnabled(true, for: identity)
            Preferences.setNativeLogicalSize(width: width, height: height, for: identity)
            notifyUpdate()
            return
        }

        NativeHiDPI.apply(width: width, height: height,
                          refreshRate: preferredNativeRefreshRate(for: target.displayID,
                                                                 identity: identity,
                                                                 target: (width, height)),
                          to: target.displayID)
        Preferences.setEnabled(true, for: identity)
        // 记下用户选的这一档，唤醒后补回同一个尺寸而不是默认的 1920 × 1080
        Preferences.setNativeLogicalSize(width: width, height: height, for: identity)
        notifyUpdate()
    }

    // MARK: - 桌面排列

    /// 记下原生状态下的主屏与左右顺序。
    ///
    /// 建立虚拟屏会把桌面重排一次，实测新接入的虚拟屏直接占住原点、把原来的主屏推到
    /// 左边。用户看到的就是「主屏跳到另一块屏上」。所以启用之前必须先存一份：
    /// 主屏是哪个身份，以及各屏从左到右排第几。
    ///
    /// 只在当前主屏是物理屏时记录。已经在 HiDPI 下时主屏是虚拟屏，此时记录会把
    /// 虚拟屏的身份写进偏好，反而覆盖掉正确的答案。
    private func captureNativeLayoutIfNeeded() {
        // 必须「一块屏都没在跑虚拟屏」时才记录：「全部启用」是逐块处理的，
        // 第一块建完屏之后桌面已经被重排过，此时再记就是把坏布局当成正确答案。
        guard !units.values.contains(where: { $0.state == .hidpi || $0.bridge.isActive }) else {
            return
        }
        let online = physicalDisplays()
        guard !online.isEmpty else { return }

        let mainID = CGMainDisplayID()
        guard let mainPhysical = online.first(where: { $0.displayID == mainID }) else { return }

        Preferences.mainDisplayIdentity = mainPhysical.identity
        // 从左到右：以原生状态下各屏的横坐标为准
        let order = online
            .sorted { CGDisplayBounds($0.displayID).origin.x < CGDisplayBounds($1.displayID).origin.x }
            .map(\.identity)
        Preferences.layoutOrder = order
        Log.info("HiDPI 2K: 记录原生布局，主屏 %@，顺序 %@",
                 mainPhysical.name, order.joined(separator: " → "))
    }

    /// 把桌面摆回用户原来的排列。
    ///
    /// 主屏那块屏放在原点，其余按记下的顺序依次向右排。这里只动镜像集合的主屏
    /// （`CGDisplayMirrorsDisplay` 为 0 的那些），从属屏跟着主屏走，单独设原点会失败。
    ///
    /// 排布已经正确时直接返回：每次重排都会触发一轮显示配置回调，白动一次就是
    /// 给自愈流程添噪音。
    private func arrangeLayout() {
        guard gate.allowsAction, !isArranging else { return }

        let targets = layoutTargets()
        guard !targets.isEmpty else { return }

        var plan: [(id: CGDirectDisplayID, origin: CGPoint)] = []
        var x: CGFloat = 0
        for target in targets {
            plan.append((target.displayID, CGPoint(x: x, y: 0)))
            x += CGDisplayBounds(target.displayID).width
        }

        let moved = plan.contains { entry in
            let current = CGDisplayBounds(entry.id).origin
            return abs(current.x - entry.origin.x) > 0.5 || abs(current.y - entry.origin.y) > 0.5
        }
        guard moved else { return }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
        isArranging = true

        var failed = false
        for entry in plan where CGConfigureDisplayOrigin(
            config, entry.id, Int32(entry.origin.x), Int32(entry.origin.y)
        ) != .success {
            failed = true
        }
        let done = CGCompleteDisplayConfiguration(config, .forSession)
        isArranging = false

        guard failed == false, done == .success else {
            Log.info("HiDPI 2K: 桌面排列未能应用（配置失败）")
            return
        }
        Log.info("HiDPI 2K: 已按 %@ 排列桌面", targets.map(\.name).joined(separator: " → "))
    }

    private struct LayoutTarget {
        let displayID: CGDirectDisplayID
        let identity: String
        let name: String
    }

    /// 参与排列的屏：所有镜像集合的主屏，按「主屏在前、其余按记录顺序」排好。
    private func layoutTargets() -> [LayoutTarget] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)

        // 虚拟屏 → 所属物理屏身份
        var identityOfDisplay: [CGDirectDisplayID: String] = [:]
        var nameOfDisplay: [CGDirectDisplayID: String] = [:]
        for unit in units.values where unit.virtualDisplayID != kCGNullDirectDisplay {
            identityOfDisplay[unit.virtualDisplayID] = unit.identity
            nameOfDisplay[unit.virtualDisplayID] = Preferences.displayName(for: unit.identity)
                ?? "显示器 \(unit.virtualDisplayID)"
        }
        // 处于 HiDPI 的单元，其物理屏是虚拟屏的从属屏，不参与排列。
        //
        // 不能只靠 `CGDisplayMirrorsDisplay` 判断：镜像刚建立或刚拆除的那一小段时间里，
        // 从属关系还没反映到查询结果上，物理屏会短暂报 mirror=0，被误当成独立屏摆一次，
        // 结果就是原点落到了从属屏身上、主屏又跑偏。自己的单元状态是确定的，用它。
        let slaveIDs = Set(units.values.filter { $0.state == .hidpi }.map(\.displayID))

        let names = screenNames()
        for target in physicalDisplays() where !slaveIDs.contains(target.displayID) {
            identityOfDisplay[target.displayID] = target.identity
            nameOfDisplay[target.displayID] = target.name
        }

        let order = Preferences.layoutOrder
        let mainIdentity = Preferences.mainDisplayIdentity
        let currentMainID = CGMainDisplayID()

        var targets: [LayoutTarget] = []
        for id in ids {
            // 从属屏跟着主屏走，不单独摆
            guard CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay,
                  !slaveIDs.contains(id) else { continue }
            guard let identity = identityOfDisplay[id] else { continue }
            targets.append(LayoutTarget(
                displayID: id,
                identity: identity,
                name: names[id] ?? nameOfDisplay[id] ?? "显示器 \(id)"
            ))
        }

        // 主屏排最前：优先用记下的身份，没有记录时尊重系统当前的主屏
        let preferredMain = mainIdentity.flatMap { identity in
            targets.first { $0.identity == identity }
        } ?? targets.first { $0.displayID == currentMainID }

        targets.sort { lhs, rhs in
            if let preferredMain {
                if lhs.displayID == preferredMain.displayID { return true }
                if rhs.displayID == preferredMain.displayID { return false }
            }
            let l = order.firstIndex(of: lhs.identity) ?? Int.max
            let r = order.firstIndex(of: rhs.identity) ?? Int.max
            if l != r { return l < r }
            return lhs.displayID < rhs.displayID
        }
        return targets
    }

    /// 去抖后重排。建屏、销毁、拔插都会连着触发好几次状态变化，
    /// 每次都排一遍会互相打断，等它们落定再动一次就够。
    ///
    /// 镜像还没建立时不能排：那一刻新建的虚拟屏还占着原点，WindowServer 随后会把
    /// 整个桌面按它重算一次，主屏就来回跳。等所有单元落定再动手。
    /// 等待另设超时兜底 —— 镜像失败时单元会一直停在「未落定」，不能因此永不排布。
    private func scheduleArrange(delay: TimeInterval = 0.4) {
        arrangeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.units.values.contains(where: \.isMidTransition) {
                self.scheduleArrangeFallback()
                return
            }
            self.arrangeLayout()
        }
        arrangeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 排布的超时兜底：等满 2 秒仍有人没落定，就按当前拓扑排一次。
    private func scheduleArrangeFallback() {
        arrangeFallback?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.arrangeLayout()
        }
        arrangeFallback = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    /// 这块屏在记录布局里的目标原点。
    ///
    /// 与 `arrangeLayout` 共用同一份顺序，但宽度取逻辑宽度而不是现场读数：
    /// 建镜像的那一刻桌面还没定型，`CGDisplayBounds` 读到的是中间态。
    func targetOrigin(for identity: String) -> CGPoint? {
        var x: CGFloat = 0
        for target in layoutTargets() {
            if target.identity == identity {
                return CGPoint(x: x, y: 0)
            }
            x += logicalWidth(of: target)
        }
        return nil
    }

    private func logicalWidth(of target: LayoutTarget) -> CGFloat {
        let bounds = CGDisplayBounds(target.displayID)
        if bounds.width > 1 { return bounds.width }
        // 刚建好的虚拟屏可能还没进 bounds 查询，按帧缓冲的一半算（HiDPI 的逻辑宽度）
        if let unit = units[target.identity], unit.state == .hidpi {
            return unit.framebufferSize.width / 2
        }
        return bounds.width
    }

    /// 取这块屏的单元，没有就建一个。已有单元只更新 displayID（`rebind`），
    /// 绝不为了刷新状态而销毁重建 —— 重建就是多一个显示器身份。
    private func unit(for target: PhysicalDisplay) -> DisplayUnit {
        if let existing = units[target.identity] {
            existing.rebind(displayID: target.displayID)
            return existing
        }

        let unit = DisplayUnit(
            displayID: target.displayID,
            identity: target.identity,
            panelKey: target.panelKey,
            salt: DisplayIdentity.salt(for: target.identity),
            framebufferSize: HiDPITarget.framebufferSize,
            refreshRate: virtualRefreshRate(for: target.displayID, identity: target.identity),
            host: self
        )
        units[target.identity] = unit
        Log.info("HiDPI 2K: 新建显示单元 %@（盐值 %u，刷新率 %.0fHz）",
                 target.name, unit.salt, unit.preferredRefreshRate)
        return unit
    }

    // MARK: - 物理屏枚举

    private struct PhysicalDisplay {
        let displayID: CGDirectDisplayID
        let identity: String
        /// 面板签名，系统换掉显示器 UUID 后仍能认出这是同一块屏
        let panelKey: String?
        let name: String
        let pixelArea: Int
    }

    /// 全部在线物理屏，主屏排在最前。
    ///
    /// 排除本进程创建的虚拟屏，但**不**排除别人的镜像从属屏 —— 物理屏即使正作为
    /// 镜像目标，也要能被识别成它自己，否则插拔后会找不到它。
    ///
    /// 必须在主线程调用（读 `NSScreen.screens`）。
    private func physicalDisplays() -> [PhysicalDisplay] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)

        let virtualIDs = Set(units.values.compactMap { unit -> CGDirectDisplayID? in
            let id = unit.virtualDisplayID
            return id == kCGNullDirectDisplay ? nil : id
        })
        let names = screenNames()
        let mainID = CGMainDisplayID()

        // 不属于本进程的虚拟屏：另一个实例（改名升级时新旧并存）或被杀掉的旧进程留下的孤儿。
        // 名字是 `HiDPI <宽>x<高>`，是本 App 建虚拟屏时固定使用的名字。
        //
        // 必须排除：把它们当成物理屏，就会拿它们去建镜像、去排布，桌面拓扑立刻乱掉。
        // 实测新旧两个实例并存时会互相镜像对方的虚拟屏，还触发身份槽位轮换，
        // 一次白烧两个显示器 UUID 与两份 ICC。
        func isForeignVirtualDisplay(_ id: CGDirectDisplayID) -> Bool {
            guard let name = names[id] else { return false }
            return name.hasPrefix("HiDPI ")
        }

        var result: [PhysicalDisplay] = []
        for id in ids where id != kCGNullDirectDisplay
            && !virtualIDs.contains(id)
            && !isForeignVirtualDisplay(id) {
            let identity = Self.identity(of: id)
            // 尚未镜像时记下原生像素尺寸：镜像之后这块屏报告的模式属于虚拟屏，
            // 再想读它自己的原生尺寸就读不到了。
            //
            // 三个前提缺一不可：屏是醒着的、不是别人的镜像从属、当前模式是 1:1。
            // 显示器刚睡下或镜像刚拆掉的那一瞬间会报一档缩放模式（实测 S2721DGF
            // 的 2560 × 1440 被记成 1920 × 1080），记下来会污染刷新率上限。
            if CGDisplayIsAsleep(id) == 0,
               CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay,
               let mode = CGDisplayCopyDisplayMode(id),
               mode.pixelWidth == mode.width, mode.pixelHeight == mode.height {
                let w = mode.pixelWidth, h = mode.pixelHeight
                let recorded = Preferences.nativeSize(for: identity)
                if w > 0, h > 0,
                   recorded?.width != w || recorded?.height != h {
                    Preferences.setNativeSize(width: w, height: h, for: identity)
                }
            }
            result.append(PhysicalDisplay(
                displayID: id,
                identity: identity,
                panelKey: Self.panelKey(of: id),
                name: resolvedName(of: id, identity: identity, screenNames: names),
                pixelArea: CGDisplayPixelsWide(id) * CGDisplayPixelsHigh(id)
            ))
        }

        // 主屏排在最前。
        //
        // 判据不能只用 `CGMainDisplayID()`：某块屏开了 HiDPI 之后，它的物理屏是虚拟屏的
        // 镜像从属，系统把主屏判给了另一块屏的虚拟屏，菜单顺序就会跟着跳。
        // 用户认的是「我原来那块主屏」，所以先按记下的身份找，找不到才退回系统当前主屏。
        let preferredMain = Preferences.mainDisplayIdentity.flatMap { identity in
            result.first { $0.identity == identity }
        } ?? result.first { $0.displayID == mainID }

        if let preferredMain,
           let index = result.firstIndex(where: { $0.displayID == preferredMain.displayID }),
           index > 0 {
            result.insert(result.remove(at: index), at: 0)
        }
        return result
    }

    private func physicalDisplay(for identity: String) -> PhysicalDisplay? {
        physicalDisplays().first { $0.identity == identity }
    }

    /// 物理屏名字。当前能看到就用当前的并顺手记下来，看不到（物理屏正镜像到虚拟屏时
    /// 不再是 `NSScreen`）就用上次记下的。
    private func resolvedName(of displayID: CGDirectDisplayID,
                              identity: String,
                              screenNames: [CGDirectDisplayID: String]) -> String {
        if let live = screenNames[displayID] {
            if Preferences.displayName(for: identity) != live {
                Preferences.setDisplayName(live, for: identity)
            }
            return live
        }
        return Preferences.displayName(for: identity) ?? "显示器 \(displayID)"
    }

    /// CGDirectDisplayID → 本地化的显示器名。
    ///
    /// `NSScreen.localizedName` 是系统里唯一带用户可读名称的来源，但它只按 NSScreen
    /// 暴露，只能靠 NSScreenNumber 与 CGDirectDisplayID 对上。
    private func screenNames() -> [CGDirectDisplayID: String] {
        var map: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber else { continue }
            map[CGDirectDisplayID(number.uint32Value)] = screen.localizedName
        }
        return map
    }

    /// 物理屏的稳定身份。
    ///
    /// CGDirectDisplayID 在拔插后会变，UUID 不会。虚拟屏的 serialNum 推导要混入它
    /// （见 DisplayIdentity），否则同尺寸的两块虚拟屏会撞身份。
    static func identity(of displayID: CGDirectDisplayID) -> String {
        guard displayID != kCGNullDirectDisplay else { return "none" }
        if let uuid = uuidString(of: displayID) {
            return uuid
        }
        // 拿不到 UUID 时退回 displayID：拔插后会变，但至少不会和别的屏撞键
        return "display-\(displayID)"
    }

    /// 与 `identity(of:)` 同源，但读不到 UUID 时返回 nil。
    ///
    /// 单元用它判断「手上这个 displayID 还是不是我那块屏」。读不到时不能当成
    /// 「不是我的」——那会让一块正常的屏被判成已拔出而拆掉虚拟屏。
    static func uuidString(of displayID: CGDirectDisplayID) -> String? {
        guard displayID != kCGNullDirectDisplay else { return nil }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            return nil
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    /// 面板签名：厂商 + 型号 + EDID 序列号。
    ///
    /// 系统偶尔会给同一块面板重新分配显示器 UUID。实测 U2515H 在本机就在
    /// `A6A30596` 与 `A24D4067` 之间换过一次，两次的 EDID 完全相同，只有 UUID 变了。
    /// UUID 是单元与偏好的键，换一次就会多出一个单元、多建一块虚拟屏。
    ///
    /// 序列号为 0 的面板没有可用的签名，返回 nil，此时只认 UUID。
    static func panelKey(of displayID: CGDirectDisplayID) -> String? {
        guard displayID != kCGNullDirectDisplay else { return nil }
        let serial = CGDisplaySerialNumber(displayID)
        guard serial != 0 else { return nil }
        return "\(CGDisplayVendorNumber(displayID))-\(CGDisplayModelNumber(displayID))-\(serial)"
    }

    // MARK: - 刷新率

    /// 切换某块屏的刷新率。
    ///
    /// 三条路径：系统原生 HiDPI 直接改系统模式；虚拟屏在跑就地重新 applySettings
    /// （不销毁、不换身份、不产生新 UUID / ICC）；两者都没有就只记下偏好，下次启用时生效。
    @discardableResult
    func setRefreshRate(_ hz: Double, for identity: String) -> Bool {
        guard hz > 0 else { return false }

        // 系统原生 HiDPI：没有单元、没有虚拟屏，偏好存下来不会自己生效，
        // 必须直接改系统模式。早前只走到「记偏好」就返回，菜单看起来成功、屏幕没变。
        if let target = physicalDisplay(for: identity),
           let native = nativeCapability(of: target.displayID), native.isHiDPIActive {
            // 上限取当前这一档模式自己支持的档位，不取面板原生分辨率那一组：
            // 实测 S2721DGF 的 2560 × 1440 有 144/120/90/60，1080p HiDPI 只有 144/120/60。
            let available = native.currentRefreshRates
            if !available.isEmpty, !available.contains(where: { abs(Double($0) - hz) < 1 }) {
                return false
            }
            guard !gate.isSuspended else {
                // 睡眠与锁屏期间改显示配置不生效，与虚拟屏路径一致：先记意愿，不硬来。
                Preferences.setNativeRefreshRate(hz, for: identity)
                notifyUpdate()
                return true
            }
            let wanted = Int(hz.rounded())
            let ok = NativeHiDPI.applyRefreshRate(wanted, on: target.displayID)
            if ok {
                Preferences.setNativeRefreshRate(hz, for: identity)
                Log.info("HiDPI 2K: %@ 的系统 HiDPI 档位切到 %d Hz", target.name, wanted)
            } else {
                Log.info("HiDPI 2K: %@ 的系统 HiDPI 档位切到 %d Hz 失败", target.name, wanted)
            }
            notifyUpdate()
            return ok
        }

        // 面板有原生档位、但当前还在原始分辨率或别的尺寸上：只记下原生档位的偏好，
        // 启用 HiDPI 时由 `switchToNative` 带进模式切换。这里不能落到下面的虚拟屏
        // 分支 —— 那会把档位写进虚拟屏那一套键，原生启用时读不到。
        //
        // 判据必须是「虚拟屏没在跑」而不是「单元不存在」：从虚拟屏切到原生之后，
        // 单元仍在 `units` 里，状态是 `.native`、桥接已停用。
        let virtualRunning = units[identity].map { $0.state == .hidpi || $0.bridge.isActive } ?? false
        if !virtualRunning,
           let target = physicalDisplay(for: identity),
           let native = nativeCapability(of: target.displayID),
           native.isNativeAvailable, !native.isHiDPIActive {
            let available = native.modes.first {
                $0.width == Self.preferredNativeWidth
            }?.refreshRates ?? []
            if !available.isEmpty, !available.contains(where: { abs(Double($0) - hz) < 1 }) {
                return false
            }
            Preferences.setNativeRefreshRate(hz, for: identity)
            notifyUpdate()
            return true
        }

        // 菜单已经按面板上限过滤过，这里再挡一次：超过面板原生档位的声明会被系统
        // 拒绝或静默降级，降级后界面缩放会丢，比直接拒绝更糟。
        if let target = physicalDisplay(for: identity),
           hz > maxRefreshRate(for: target.displayID, identity: identity) + 0.5 {
            return false
        }

        guard let unit = units[identity] else {
            // 这块屏还没启用过虚拟屏：只记偏好，启用时生效。
            // 不为记一个偏好去建单元 —— 建单元意味着建虚拟屏。
            Preferences.setRefreshRate(hz, for: identity)
            notifyUpdate()
            return true
        }
        if let target = physicalDisplay(for: identity) {
            unit.rebind(displayID: target.displayID)
        }
        return unit.setRefreshRate(hz)
    }

    /// 这块屏该用的原生档位刷新率（取整）。`switchToNative` 与 `applyNativeMode` 共用，
    /// 两处都要把偏好带进模式切换，否则选了档位也不生效。
    ///
    /// 可用集合是当前生效那一档自己声明的刷新率，不是面板原生分辨率那一组：
    /// 实测 S2721DGF 的 2560 × 1440 有 144/120/90/60，1920 × 1080 HiDPI 只有 144/120/60。
    /// 存下的值不在集合内时向下取最近一档，取不到再退到当前模式。
    /// `target` 非空时按目标档位自己的刷新率表裁剪（切换之前当前模式还是 1:1，
    /// 读不到目标档的档位）；为空时用当前生效档位的表。
    private func preferredNativeRefreshRate(for displayID: CGDirectDisplayID,
                                            identity: String,
                                            capability: NativeHiDPI.Capability? = nil,
                                            target: (width: Int, height: Int)? = nil) -> Int {
        let snapshot = capability ?? nativeCapability(of: displayID)
        let available: [Int]
        if let target {
            available = snapshot?.modes.first {
                $0.width == target.width && $0.height == target.height
            }?.refreshRates ?? []
        } else {
            available = snapshot?.currentRefreshRates ?? []
        }

        if let stored = Preferences.nativeRefreshRate(for: identity), stored > 0 {
            if available.isEmpty {
                return Int(stored.rounded())
            }
            if let matched = available.filter({ Double($0) <= stored + 0.5 }).max() {
                return matched
            }
            // 存的值比这一档能给的都高：夹到最低可用档，避免整轮切换失败。
            if let lowest = available.min() { return lowest }
        }

        let current = capability?.currentRefreshRate ?? 0
        if current > 0 {
            if let matched = available.filter({ $0 <= current }).max() { return matched }
            if available.isEmpty { return current }
            if let nearest = available.min(by: { abs($0 - current) < abs($1 - current) }) {
                return nearest
            }
        }
        return Int(Preferences.fallbackRefreshRate)
    }

    /// 虚拟屏路径该用哪一档刷新率。
    ///
    /// 优先级：用户显式选过的值 → 面板当前刷新率向下取最接近的档位。
    /// 不能统一钉到最高档：60Hz 面板声明 144Hz 只会被系统拒绝或降级。
    ///
    /// 与原生档位的档位表分开存储，见 `Preferences` 的「刷新率」一节。
    private func virtualRefreshRate(for displayID: CGDirectDisplayID,
                                    identity: String) -> Double {
        let ceiling = maxRefreshRate(for: displayID, identity: identity)
        // 存的值可能来自旧版本（那会儿没按面板上限过滤），一律夹到上限之内
        if let stored = Preferences.refreshRate(for: identity) {
            guard stored > ceiling else { return stored }
            // 顺手把超限值改写回来，否则每次读都要夹一次，菜单与引擎各说各话。
            // 只在原生尺寸有记录时才改写 —— 没有记录时上限本身不可靠，
            // 拿它覆盖用户的选择可能把 144 改成 60。
            if Preferences.nativeSize(for: identity) != nil {
                Preferences.setRefreshRate(ceiling, for: identity)
            }
            return ceiling
        }
        return min(Self.panelRefreshRate(displayID) ?? Preferences.fallbackRefreshRate, ceiling)
    }

    /// 物理屏当前刷新率，向下取到最近的可用档位。
    private static func panelRefreshRate(_ displayID: CGDirectDisplayID) -> Double? {
        guard displayID != kCGNullDirectDisplay,
              let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
        let current = mode.refreshRate
        // 部分内建屏与可变刷新率模式会返回 0，这种情况交给调用方用保守档位
        guard current > 0 else { return nil }

        let candidates = RefreshRates.selectable.sorted(by: >)
        return candidates.first { $0 <= current + 0.5 } ?? candidates.last
    }

    /// 这块面板在原生分辨率下能跑的最高刷新率。
    ///
    /// 不能取全部模式的最大值：很多面板只在降分辨率时提供更高档位，实测 U2515H 的 75 Hz
    /// 只存在于 800 × 600、1024 × 768、1280 × 1024 这些尺寸上，2560 × 1440 只有 60 Hz。
    /// 取最大值会让菜单列出选了也用不了的档位，所以只在原生尺寸那一组模式里找。
    ///
    /// 原生尺寸优先用记下的值（见 `Preferences.nativeSize`）；还没记过时退化为
    /// 「模式表里像素面积最大的一组」，对本机的两块屏都能得出正确结果。
    private func maxRefreshRate(for displayID: CGDirectDisplayID,
                                identity: String) -> Double {
        guard displayID != kCGNullDirectDisplay,
              let modes = CGDisplayCopyAllDisplayModes(displayID, nil) as? [CGDisplayMode],
              !modes.isEmpty else {
            return Preferences.fallbackRefreshRate
        }

        let native = Preferences.nativeSize(for: identity)
        let group: [CGDisplayMode]
        if let native {
            group = modes.filter { $0.pixelWidth == native.width && $0.pixelHeight == native.height }
        } else {
            let biggest = modes.map { $0.pixelWidth * $0.pixelHeight }.max() ?? 0
            group = modes.filter { $0.pixelWidth * $0.pixelHeight == biggest }
        }

        let rates = group.map(\.refreshRate).filter { $0 > 0 }
        guard let maxRate = rates.max() else {
            // 组内一个有效刷新率都没有（原生尺寸读不到）：退回当前模式
            return Self.panelRefreshRate(displayID) ?? Preferences.fallbackRefreshRate
        }
        return maxRate
    }

    /// 这块屏当前可选的刷新率档位：固定档位里不超过面板上限的那些。
    func selectableRefreshRates(for displayID: CGDirectDisplayID,
                                identity: String) -> [Double] {
        // 面板有原生档位时，可用档位由原生模式表决定。当前生效的那一档优先；
        // 还没切过去时按默认目标档（1080p HiDPI）的表。
        // 不能沿用面板原始分辨率那一组：S2721DGF 的 2560 × 1440 有 90 Hz，
        // 1080p HiDPI 没有，按面板上限列会给出一按就降级的选项。
        if let native = nativeCapability(of: displayID), native.isNativeAvailable {
            // 还没切到原生 HiDPI 时，按记住的目标尺寸那一组列档位；没记过才用默认尺寸。
            let targetSize = Preferences.nativeLogicalSize(for: identity)
                ?? (Self.preferredNativeWidth, Self.preferredNativeHeight)
            let declared = native.isHiDPIActive
                ? native.currentRefreshRates
                : (native.modes.first { $0.width == targetSize.0 && $0.height == targetSize.1 }?
                    .refreshRates ?? [])
            let matched = RefreshRates.selectable.filter { hz in
                declared.contains { abs(Double($0) - hz) < 1 }
            }
            if !matched.isEmpty { return matched }
        }
        let ceiling = maxRefreshRate(for: displayID, identity: identity)
        return RefreshRates.selectable.filter { $0 <= ceiling + 0.5 }
    }

    // MARK: - 电源 / 会话状态

    /// 监听睡眠、唤醒、屏幕开关、锁屏。这些阶段显示配置不属于本会话，
    /// 早先没有这层监听，所以每次唤醒都会在登录窗口上瞎修 3 次然后报错。
    private func startWatchingSystemState() {
        guard systemObservers.isEmpty else { return }

        let workspace = NSWorkspace.shared.notificationCenter

        func watch(_ name: Notification.Name, _ label: String, _ action: @escaping () -> Void) {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                Log.info("HiDPI 2K: 收到系统通知 —— %@", label)
                action()
            }
            systemObservers.append(token)
        }

        watch(NSWorkspace.willSleepNotification, "系统睡眠") { [weak self] in
            // 睡眠之前记下谁在原生 HiDPI 上：唤醒后系统可能已经把它退回原始分辨率
            self?.captureNativeHiDPIState()
            self?.suspendReason("系统睡眠")
        }
        watch(NSWorkspace.screensDidSleepNotification, "屏幕关闭") { [weak self] in
            self?.captureNativeHiDPIState()
            self?.suspendReason("屏幕关闭")
        }
        watch(NSWorkspace.didWakeNotification, "系统唤醒") { [weak self] in
            // 唤醒后屏幕通常还是锁的：继续等，别在登录窗口上动手
            guard let self else { return }
            if DisplaysGate.isScreenLocked {
                self.suspendReason("已唤醒但仍锁屏")
            } else {
                self.resumeAfterWake(reason: "系统唤醒")
            }
        }
        watch(NSWorkspace.screensDidWakeNotification, "屏幕点亮") { [weak self] in
            guard let self else { return }
            if DisplaysGate.isScreenLocked {
                self.suspendReason("屏幕已亮但仍锁屏")
            } else {
                self.resumeAfterWake(reason: "屏幕点亮")
            }
        }
        watch(NSWorkspace.sessionDidResignActiveNotification, "会话切走") { [weak self] in
            self?.suspendReason("会话切走")
        }
        watch(NSWorkspace.sessionDidBecomeActiveNotification, "会话恢复") { [weak self] in
            self?.resumeAfterWake(reason: "会话恢复")
        }

        // 锁屏 / 解锁。上面的会话通知在部分配置下不一定按预期到达，
        // 这两条分布式通知是更直接的信号，两个来源同时用。
        let distributed = DistributedNotificationCenter.default()
        let lockToken = distributed.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.suspendReason("锁屏")
        }
        let unlockToken = distributed.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil, queue: .main
        ) { [weak self] _ in
            self?.resumeAfterWake(reason: "解锁")
        }
        systemObservers.append(lockToken)
        systemObservers.append(unlockToken)

        // 启动时如果屏幕已经锁着（例如开机自动登录后立刻锁屏），直接进入暂停
        if DisplaysGate.isScreenLocked {
            suspendReason("启动时处于锁屏")
        }
    }

    private func stopWatchingSystemState() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        for token in systemObservers {
            workspace.removeObserver(token)
            distributed.removeObserver(token)
        }
        systemObservers.removeAll()
    }

    /// 记下进入睡眠 / 屏幕休眠时跑在系统原生 HiDPI 上的屏与它们的逻辑尺寸。
    private func captureNativeHiDPIState() {
        var snapshot: [String: (width: Int, height: Int)] = [:]
        var names: [String] = []
        for target in physicalDisplays() {
            guard units[target.identity] == nil,
                  let capability = nativeCapability(of: target.displayID),
                  capability.isHiDPIActive else { continue }
            snapshot[target.identity] = (capability.currentWidth, capability.currentHeight)
            names.append("\(target.name) \(capability.currentWidth) × \(capability.currentHeight)")
        }
        nativeHiDPIAtSuspend = snapshot
        if !snapshot.isEmpty {
            Log.info("HiDPI 2K: 睡眠前记下原生 HiDPI 状态（%@）", names.joined(separator: "、"))
        }
    }

    /// 进入暂停：取消排队的探活，之后一切修复动作都被 gate 挡住。
    private func suspendReason(_ reason: String) {
        pendingCheck?.cancel()
        pendingCheck = nil
        nativeRestoreWork?.cancel()
        nativeRestoreWork = nil
        unlockWatch?.cancel()
        unlockWatch = nil
        gate.settleUntil = nil
        guard !gate.isSuspended else { return }
        gate.isSuspended = true
        Log.info("HiDPI 2K: 暂停自愈（%@）", reason)
    }

    /// 唤醒 / 解锁：给一段静默期再重新开始，同时把修复预算清零 ——
    /// 一次正常的睡眠唤醒不该被算成「修复失败」。
    private func resumeAfterWake(reason: String) {
        // 有些来路的「解锁」通知会在屏幕仍锁着的时候冒出来（显示休眠/唤醒也会发一对），
        // 以会话的真实状态为准：还锁着就继续等。
        guard !DisplaysGate.isScreenLocked else {
            suspendReason("\(reason)，但屏幕仍锁着")
            scheduleUnlockWatch()
            return
        }

        unlockWatch?.cancel()
        unlockWatch = nil
        gate.isSuspended = false
        gate.settleUntil = Date().addingTimeInterval(Self.wakeSettleWindow)
        probeInFlight = false
        // 所有屏一起清零：之前因连续失败停手的屏，在这里也重新获得一轮机会
        for unit in units.values {
            unit.resetRepairBudget()
        }

        Log.info("HiDPI 2K: 恢复自愈（%@），静默 %.0f 秒", reason, Self.wakeSettleWindow)

        // 唤醒时系统可能给某块屏换了 UUID，先对齐单元再接回它自己的虚拟屏
        reconcileUnits()

        // 锁屏期间被搁置的切换，现在补上
        flushPendingStates()

        // 原生档位走的是系统设置，但长睡眠唤醒后系统会退回原始分辨率，
        // 这里按睡前的快照补回来。虚拟屏路径由探活自动重建，不经过这里。
        scheduleNativeHiDPIRestore()

        guard state == .hidpi else { return }

        syncObservation()
        scheduleProbeAfterSettle()
    }

    /// 等解锁的兜底轮询：万一解锁通知没送达，也不会一直卡在暂停状态。
    private func scheduleUnlockWatch(attempt: Int = 0) {
        unlockWatch?.cancel()
        guard attempt < 30 else { return }   // 最多盯 60 秒，之后仍靠系统通知

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if DisplaysGate.isScreenLocked {
                self.scheduleUnlockWatch(attempt: attempt + 1)
            } else {
                self.resumeAfterWake(reason: "解锁（轮询确认）")
            }
        }
        unlockWatch = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }

    /// 静默期结束后补一次探活。
    ///
    /// 静默期内的探活结论会被丢掉（`scheduleProbe` 直接返回），如果不补这一次，
    /// 就要干等到 15 秒兜底巡检才发现问题。
    private func scheduleProbeAfterSettle() {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeSettleWindow) { [weak self] in
            guard let self, self.state == .hidpi, !self.gate.isSuspended else { return }
            self.scheduleProbe()
        }
    }

    /// 等静默期过后，把睡眠前处于原生 HiDPI 的屏补回原档位。
    ///
    /// 唤醒时系统连续发出多条通知，这里只排一次，重复的唤醒通知会取消上一条。
    private func scheduleNativeHiDPIRestore() {
        nativeRestoreWork?.cancel()
        nativeRestoreWork = nil
        guard !nativeHiDPIAtSuspend.isEmpty else { return }

        let work = DispatchWorkItem { [weak self] in
            self?.restoreNativeHiDPI(attempt: 0)
        }
        nativeRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeSettleWindow, execute: work)
    }

    /// 逐块屏确认是否还在原生的目标档位上，不在就切回去。
    ///
    /// 已经处于目标尺寸的屏直接跳过：短睡眠唤醒时系统自己恢复了配置，这里不能再动一次，
    /// 每次切模式都会黑一下。切不动的屏按 3 秒、6 秒重试，唤醒初期 WindowServer
    /// 还在重建配置，第一次提交常常返回成功但不生效。
    private func restoreNativeHiDPI(attempt: Int) {
        guard !nativeHiDPIAtSuspend.isEmpty else { return }
        guard gate.allowsAction else {
            // 静默期没走完，或屏幕又锁上了：等解锁流程重新排，不在这里空转
            return
        }

        var failed: [String] = []
        for (identity, size) in nativeHiDPIAtSuspend {
            // 跑虚拟屏的屏由单元自愈负责，不走原生档位
            if units[identity]?.state == .hidpi {
                nativeHiDPIAtSuspend.removeValue(forKey: identity)
                continue
            }
            guard let target = physicalDisplay(for: identity) else { continue }
            guard let capability = nativeCapability(of: target.displayID) else {
                // 屏还没醒、还在镜像、或模式表读不到：留到下一轮
                failed.append(identity)
                continue
            }
            if capability.currentIsHiDPI,
               capability.currentWidth == size.width,
               capability.currentHeight == size.height {
                nativeHiDPIAtSuspend.removeValue(forKey: identity)
                continue
            }

            // 唤醒后模式表可能变了（面板能力集被系统重读过），原尺寸不一定还在。
            // 不在时退回默认的 1920 × 1080，再不行取这块屏最大的一档，保证回到 HiDPI。
            let wanted: (width: Int, height: Int)
            if capability.modes.contains(where: { $0.width == size.width && $0.height == size.height }) {
                wanted = size
            } else if let standard = capability.modes.first(where: {
                $0.width == Self.preferredNativeWidth && $0.height == Self.preferredNativeHeight
            }) {
                wanted = (standard.width, standard.height)
            } else if let largest = capability.modes.first {
                wanted = (largest.width, largest.height)
            } else {
                wanted = size
            }

            let hz = preferredNativeRefreshRate(for: target.displayID, identity: identity,
                                               capability: capability, target: wanted)
            if NativeHiDPI.apply(width: wanted.width, height: wanted.height,
                                 refreshRate: hz, to: target.displayID) {
                Log.info("HiDPI 2K: 唤醒后 %@ 回到系统 HiDPI %d × %d @ %d Hz",
                         target.name, wanted.width, wanted.height, hz)
                Preferences.setNativeLogicalSize(width: wanted.width, height: wanted.height,
                                                 for: identity)
                Preferences.setEnabled(true, for: identity)
                nativeHiDPIAtSuspend.removeValue(forKey: identity)
                notifyUpdate()
            } else {
                failed.append(identity)
            }
        }

        guard !failed.isEmpty else { return }
        guard attempt < 2 else {
            Log.info("HiDPI 2K: 唤醒后有 %d 块屏未能回到原生 HiDPI，留待菜单与下次唤醒处理",
                     failed.count)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.restoreNativeHiDPI(attempt: attempt + 1)
        }
        nativeRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(3 * (attempt + 1)), execute: work)
    }

    /// 执行睡眠 / 锁屏期间被搁置的切换
    private func flushPendingStates() {
        guard !pendingStates.isEmpty else { return }
        let targets = pendingStates
        pendingStates.removeAll()

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeSettleWindow) { [weak self] in
            guard let self, !self.gate.isSuspended else { return }
            for (identity, state) in targets {
                self.apply(state, to: identity, silentIfFailed: true)
            }
        }
    }

    // MARK: - 事件驱动的自愈

    /// 巡检开关。只要还有屏处于 HiDPI 且没有被停手，就需要盯着。
    ///
    /// 多屏下不能用「总体状态」代替：总体仍是 HiDPI 时，停手的那块屏不该继续被探活，
    /// 而另一块屏必须继续被照顾。
    private func syncObservation() {
        if units.values.contains(where: { $0.state == .hidpi && !$0.isHalted }) {
            startObserving()
        } else {
            stopObserving()
        }
    }

    /// 开始监听显示拓扑变化。以前是每 2.5 秒 fork 一个子进程去探活（还会阻塞主线程），
    /// 现在改成事件驱动 + 低频兜底，空闲时几乎不花 CPU。
    private func startObserving() {
        guard !isObserving else { return }
        isObserving = true

        CGDisplayRegisterReconfigurationCallback(
            hidpiDisplayReconfigCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )

        let timer = Timer(timeInterval: Self.safetyProbeInterval, repeats: true) { [weak self] _ in
            self?.scheduleProbe()
        }
        RunLoop.main.add(timer, forMode: .common)
        safetyTimer = timer

        // 启用后立刻验一次，确认镜像真的建立起来了
        scheduleProbe()
    }

    private func stopObserving() {
        if isObserving {
            CGDisplayRemoveReconfigurationCallback(
                hidpiDisplayReconfigCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
            isObserving = false
        }
        safetyTimer?.invalidate()
        safetyTimer = nil
        pendingCheck?.cancel()
        pendingCheck = nil
    }

    /// CG 回调入口。只做去抖，不直接干活。
    fileprivate func handleDisplayReconfiguration(_ flags: CGDisplayChangeSummaryFlags) {
        guard state == .hidpi, !gate.isSuspended else { return }
        // 配置开始阶段先别动，等 WindowServer 落地
        if flags.contains(.beginConfigurationFlag) { return }

        pendingCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.scheduleProbe()
        }
        pendingCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.reconfigureDebounce, execute: work)
    }

    /// 在后台线程 fork 探活子进程，一次拿到全部在线显示器的快照，
    /// 再按屏把结论路由给各单元。
    private func scheduleProbe() {
        // 拔插后 displayID 会变，先把单元里的旧值对齐，否则镜像和探活会落到已消失的显示器上
        reconcileUnits()

        let targets = units.values.filter { $0.state == .hidpi && !$0.isHalted }
        guard !targets.isEmpty, !probeInFlight, !gate.isSuspended, gate.allowsAction else {
            return
        }
        probeInFlight = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let snapshot = Probe.run()
            DispatchQueue.main.async {
                guard let self else { return }
                self.probeInFlight = false
                guard self.gate.allowsAction else { return }
                // 探活失败（子进程没起来 / 输出不可用）不当作故障，下个周期再看
                guard let snapshot else { return }
                // 全部屏都睡着了：此时拓扑是「正在收摊」的中间态，谁都不必处理
                guard !snapshot.allAsleep else { return }

                for unit in targets {
                    // 期间可能被用户切回原生、被停手，或单元的 displayID 刚被 rebind
                    guard self.units[unit.identity] === unit,
                          unit.state == .hidpi, !unit.isHalted else { continue }
                    unit.handleProbe(unit.probeResult(in: snapshot))
                }
            }
        }
    }

    /// 把单元字典与当前拓扑对齐：认领换了 UUID 的屏、更新 displayID、清掉离线的单元。
    ///
    /// 每一步都必须按顺序做：先认领，否则换了 UUID 的屏会被当成新屏再建一套单元；
    /// 再对齐 displayID，最后才清理。
    private func reconcileUnits() {
        let targets = physicalDisplays()
        let onlineIdentities = Set(targets.map(\.identity))

        adoptReidentifiedUnits(targets: targets, onlineIdentities: onlineIdentities)

        for target in targets {
            units[target.identity]?.rebind(displayID: target.displayID)
        }
        pruneDetachedUnits(onlineIdentities: onlineIdentities)
    }

    /// 系统给某块物理屏换了显示器 UUID 时，把已有的单元与偏好接到新身份上。
    ///
    /// 判据是面板签名，不是 UUID：同一块面板的 EDID 不变。只在旧身份已经不在线时认领 ——
    /// 新旧两个身份同时在线，说明真的是两块屏，不能抢。
    ///
    /// 不认领的后果实测过：单元被当成新屏再建一套，于是同一块物理屏有两个单元，
    /// 各自的虚拟屏都在抢它，画面一会儿有内容一会儿只剩壁纸，显示器列表里还多出一块
    /// 「HiDPI 1920 × 1080」。同时新身份会分配新盐值，白烧一个显示器 UUID 与一份 ICC。
    private func adoptReidentifiedUnits(targets: [PhysicalDisplay],
                                        onlineIdentities: Set<String>) {
        for target in targets where units[target.identity] == nil {
            guard let key = target.panelKey else { continue }
            guard let unit = units.values.first(where: {
                $0.panelKey == key && !onlineIdentities.contains($0.identity)
            }) else { continue }

            let oldIdentity = unit.identity
            Preferences.migrateIdentity(from: oldIdentity, to: target.identity)
            DisplayIdentity.migrate(from: oldIdentity, to: target.identity)
            units.removeValue(forKey: oldIdentity)
            unit.adopt(identity: target.identity, displayID: target.displayID)
            units[target.identity] = unit
            Log.info("HiDPI 2K: 系统给 %@ 换了显示器 UUID（%@ → %@），沿用原单元与盐值 %u",
                     target.name, oldIdentity, target.identity, unit.salt)
        }
    }

    /// 已经拔掉、虚拟屏也释放完的单元没有保留价值。
    ///
    /// 留着它还有害处：系统会回收 CGDirectDisplayID，那块屏再插回来（或换一块屏）
    /// 可能拿到同一个 ID，残留单元就会把别人的屏镜像到自己身上。
    private func pruneDetachedUnits(onlineIdentities: Set<String>) {
        let stale = units
            .filter { identity, unit in
                !onlineIdentities.contains(identity)
                    && unit.state == .native
                    && !unit.bridge.isActive
            }
            .map(\.key)
        for identity in stale {
            units.removeValue(forKey: identity)
        }
    }

    // MARK: - DisplayUnitHost

    func unitDidUpdate(_ unit: DisplayUnit) {
        syncObservation()
        notifyUpdate()
        // 建屏、建镜像、销毁虚拟屏都会走到这里。镜像建立之后桌面可能被重排过，
        // 检查一次位置；已正确时 arrangeLayout 自己会返回。
        if unit.state == .hidpi || !unit.bridge.isActive {
            scheduleArrange()
        }
    }

    func unit(_ unit: DisplayUnit, didFailWith message: String) {
        lastError = message
        delegate?.displayController(self, didFailWith: message, identity: unit.identity)
    }

    func unitDidExhaustRepairBudget(_ unit: DisplayUnit, message: String) {
        // 只让这块屏停手：另一块屏的虚拟屏可能好好的，没必要陪它一起放弃。
        // 预算在 haltAutoRepair 里清零，用户手动重试或唤醒后重新计数。
        unit.haltAutoRepair()
        syncObservation()
        lastError = message
        delegate?.displayController(self, didFailWith: message, identity: unit.identity)
    }

    func unitDidDetectNoPhysicalDisplay(_ unit: DisplayUnit) {
        // 只剩虚拟屏自己 = 外接屏没插。这块屏的单元就地停用，其余屏照常。
        syncObservation()
        notifyUpdate()
    }

    func unitNeedsMirrorRefresh(_ unit: DisplayUnit) {
        guard gate.allowsAction else { return }
        for other in units.values where other !== unit {
            guard other.state == .hidpi, other.bridge.isActive else { continue }
            _ = other.mirror(force: true)
        }
    }

    func unitNeedsObservationStart(_ unit: DisplayUnit) {
        syncObservation()
    }

    func unitNeedsQuickRecheck(_ unit: DisplayUnit, delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.units[unit.identity] === unit else { return }
            self.scheduleProbe()
        }
    }

    func uuidStringOfDisplay(_ displayID: CGDirectDisplayID) -> String? {
        Self.uuidString(of: displayID)
    }

    // MARK: - 辅助

    private func notifyUpdate() {
        delegate?.displayControllerDidUpdate(self)
    }

    /// 把所有跑在系统原生 HiDPI 上的屏改回原始分辨率。深度卸载用。
    ///
    /// 虚拟屏路径由 `shutdown()` 释放后自动恢复，不需要这里处理。系统原生档位是系统
    /// 设置，删掉 App 也不会改回来，必须显式切回，否则卸载后屏幕一直停在 HiDPI。
    ///
    /// 必须在 `shutdown()` 之后调用：物理屏还在镜像虚拟屏时，读到的模式表属于虚拟屏，
    /// 拿不到自己的原生尺寸。
    @discardableResult
    func restoreOriginalResolution() -> Int {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return 0 }

        var restored = 0
        for index in 0..<Int(count) {
            let displayID = ids[index]
            guard CGDisplayMirrorsDisplay(displayID) == kCGNullDirectDisplay,
                  let capability = NativeHiDPI.capability(of: displayID),
                  capability.currentIsHiDPI,
                  let nativeSize = capability.nativeSize else { continue }

            if NativeHiDPI.applyLogical(width: nativeSize.width, height: nativeSize.height,
                                        hiDPI: false, to: displayID) {
                restored += 1
                Log.info("HiDPI 2K: 卸载前把 displayID %u 恢复为 %d × %d",
                         displayID, nativeSize.width, nativeSize.height)
            } else {
                Log.info("HiDPI 2K: 卸载前恢复 displayID %u 的原始分辨率失败", displayID)
            }
        }
        return restored
    }

    /// 退出前清理，让所有显示器立刻回到原生
    func shutdown() {
        stopObserving()
        for unit in units.values {
            unit.destroy()
        }
        units.removeAll()
    }
}

// MARK: - 探活快照

enum ProbeResult {
    case ok           // 镜像关系正确，帧缓冲是 2 倍逻辑分辨率
    case notHiDPI     // 虚拟屏在，但掉进了 1:1 模式（缩放丢了）
    case mirrorBroken // HiDPI 正常（或虚拟屏不在），但不是镜像关系
    case idle         // 物理屏不在线，只剩虚拟屏自己
    case asleep       // 显示器睡着了（合盖 / 显示休眠），拓扑暂时不可信
    case failed       // 查询失败
}

/// `--check` 子进程输出的一行：一块在线显示器的结构化快照。
struct ProbeDisplay {
    let id: CGDirectDisplayID
    let pixelW: Int
    let pixelH: Int
    let pointW: Int
    let pointH: Int
    /// 镜像主屏的 displayID，0（kCGNullDirectDisplay）表示不是镜像从属
    let mirror: CGDirectDisplayID
    let asleep: Bool
}

/// 一次探活的完整快照。
///
/// 判定逻辑从子进程搬到了这里：子进程只负责如实报告拓扑，怎么解读由控制器按屏决定 ——
/// 一屏一个结论，不能再用一个全局的 ok / broken 汇总。
struct ProbeSnapshot {
    let displays: [ProbeDisplay]
    /// 子进程判定「全部显示器都睡着了」。此时任何拓扑结论都不可信。
    let allAsleep: Bool

    func display(_ id: CGDirectDisplayID) -> ProbeDisplay? {
        displays.first { $0.id == id }
    }

    /// 一块屏的结论。判定顺序即优先级：物理屏睡着时拓扑不可信，先认这一项；
    /// 物理屏根本不在快照里说明它被拔了，不该再往下判虚拟屏。
    func verdict(physicalID: CGDirectDisplayID,
                 virtualID: CGDirectDisplayID,
                 framebuffer: CGSize) -> ProbeResult {
        guard let physical = display(physicalID) else { return .idle }
        if physical.asleep { return .asleep }
        guard virtualID != kCGNullDirectDisplay, let virtual = display(virtualID) else {
            return .mirrorBroken
        }

        let isHiDPI = virtual.pointW * 2 == virtual.pixelW && virtual.pointH * 2 == virtual.pixelH
        let sizeMatches = virtual.pixelW == Int(framebuffer.width)
            && virtual.pixelH == Int(framebuffer.height)

        // 帧缓冲尺寸对了但不是 2 倍逻辑尺寸 = 这个身份被系统降级成 1:1，缩放丢了
        if sizeMatches && !isHiDPI {
            return .notHiDPI
        }
        // 硬件镜像从属的像素尺寸应当等于虚拟屏。小于它说明 WindowServer 给这块物理屏
        // 换了一档小模式（实测切换另一块屏的刷新率会触发，退到 800 × 600），
        // 面板把画面自己放大，重连镜像才能恢复。
        if physical.pixelW != virtual.pixelW || physical.pixelH != virtual.pixelH {
            return .mirrorBroken
        }
        // 真 HiDPI 的判据是「帧缓冲 = 2 倍逻辑尺寸」，同时物理屏必须镜像到这块虚拟屏
        if isHiDPI && physical.mirror == virtual.id {
            return .ok
        }
        return .mirrorBroken
    }
}

enum Probe {
    /// 在**独立子进程**里查询真实显示拓扑，解析成结构化快照。
    /// 本进程的 CG 连接在别人改过配置后会读到过期值，不可信。
    ///
    /// 调用方必须在后台线程调用（内部会阻塞等待子进程）。
    /// 返回 nil 表示这一轮结论不可用，调用方应原样丢弃，不要当成故障。
    static func run() -> ProbeSnapshot? {
        guard let exe = Bundle.main.executablePath else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: exe)
        process.arguments = ["--check"]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        var buffer = Data()
        let lock = NSLock()

        do {
            try process.run()
        } catch {
            return nil
        }

        // 异步读取，避免子进程输出把管道塞住
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            lock.lock()
            buffer.append(chunk)
            lock.unlock()
        }

        // 硬超时：子进程卡住也不能把调用方拖死
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        if done.wait(timeout: .now() + 3) == .timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 1)
        }
        pipe.fileHandleForReading.readabilityHandler = nil

        lock.lock()
        let data = buffer
        lock.unlock()

        guard let output = String(data: data, encoding: .utf8) else { return nil }
        return parse(output)
    }

    /// 解析子进程输出。每块在线显示器一行：
    ///
    /// ```
    /// display 1 px=3840x2160 pt=1920x1080 mirror=0 asleep=0
    /// display 3 px=2560x1440 pt=2560x1440 mirror=1 asleep=0
    /// ```
    ///
    /// 全部睡着时末尾另有一行 `asleep`。
    static func parse(_ output: String) -> ProbeSnapshot? {
        var displays: [ProbeDisplay] = []
        var allAsleep = false

        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "asleep" {
                allAsleep = true
                continue
            }
            if let display = parseDisplay(line) {
                displays.append(display)
            }
        }

        // 一行都没解析出来说明子进程没拿到拓扑（或输出被截断）。这时候若把它当作
        // 「所有屏都不在快照里」，每块屏都会被判成 .idle 而拆掉虚拟屏，代价太大。
        guard !displays.isEmpty else { return nil }
        return ProbeSnapshot(displays: displays, allAsleep: allAsleep)
    }

    private static func parseDisplay(_ line: String) -> ProbeDisplay? {
        let tokens = line.split(separator: " ").map(String.init)
        guard tokens.count >= 2, tokens[0] == "display",
              let id = CGDirectDisplayID(tokens[1]) else { return nil }

        func value(_ key: String) -> String? {
            let prefix = key + "="
            guard let token = tokens.first(where: { $0.hasPrefix(prefix) }) else { return nil }
            return String(token.dropFirst(prefix.count))
        }

        func size(_ key: String) -> (Int, Int)? {
            guard let raw = value(key) else { return nil }
            let parts = raw.split(separator: "x")
            guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
            return (w, h)
        }

        guard let px = size("px"), let pt = size("pt"),
              let mirrorRaw = value("mirror"),
              let mirror = CGDirectDisplayID(mirrorRaw) else { return nil }

        return ProbeDisplay(
            id: id,
            pixelW: px.0, pixelH: px.1,
            pointW: pt.0, pointH: pt.1,
            mirror: mirror,
            asleep: value("asleep") == "1"
        )
    }

    /// 子进程入口。返回进程退出码。
    ///
    /// 只如实报告拓扑，不做判断 —— 判断要按屏来做，那是控制器的活。
    static func checkAndExit() -> Int32 {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            // 一块屏都看不到：不输出任何行，父进程会把这一轮当成失败丢弃
            return 0
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)

        var anyAwake = false
        for id in ids {
            let asleep = CGDisplayIsAsleep(id) != 0
            if !asleep { anyAwake = true }

            // 模式读不到时尺寸补 0，但这一行照样输出：父进程靠「有没有这一行」
            // 判断屏在不在线，尺寸只用来判断 HiDPI 是否被降级。
            let mode = CGDisplayCopyDisplayMode(id)
            let pxW = mode?.pixelWidth ?? 0
            let pxH = mode?.pixelHeight ?? 0
            let ptW = mode?.width ?? 0
            let ptH = mode?.height ?? 0
            let mirror = CGDisplayMirrorsDisplay(id)

            print("display \(id) px=\(pxW)x\(pxH) pt=\(ptW)x\(ptH)"
                  + " mirror=\(mirror) asleep=\(asleep ? 1 : 0)")
        }

        // 显示器睡着了：合盖 / 显示休眠时拓扑会短暂「只剩一块」甚至看不到，
        // 这时任何结论都是错的，额外打一行告诉调用方「别判断」。
        if !anyAwake {
            print("asleep")
        }
        return 0
    }
}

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

protocol VirtualDisplayControllerDelegate: AnyObject {
    /// 状态或刷新率变化，需要刷新菜单
    func displayControllerDidUpdate(_ controller: VirtualDisplayController)
    /// 出现需要用户知道的问题
    func displayController(_ controller: VirtualDisplayController, didFailWith message: String)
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
/// 当前版本仍是**单显示器**行为：控制器只认领一块物理屏（像素面积最大的那块），
/// 其余全部忽略。多显示器支持需要在选择策略、探活协议与身份推导上一并改动，
/// 见 AGENTS.md「多显示器改造」。
///
/// 关键约束（都是实测踩出来的）：
/// - 本进程的 CoreGraphics 连接在别人改过显示配置后会读到**过期状态**，
///   所以判断真实拓扑必须另起一个短命子进程（`--check`）去问 WindowServer；
/// - 修复动作必须是**有上限**的：每重建一次虚拟屏就有可能让系统分配新的显示器
///   UUID 与 ICC 描述文件，无上限重试会把系统拖死。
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

    /// 当前受管的物理屏单元。单显示器版本下至多一个。
    private(set) var activeUnit: DisplayUnit?

    private(set) var lastError: String?

    private var safetyTimer: Timer?
    private var pendingCheck: DispatchWorkItem?
    private var isWorking = false
    private var probeInFlight = false
    private var isObserving = false

    /// 锁屏 / 睡眠期间被搁置的恢复请求，等解锁后再执行
    private var pendingRestore = false

    /// 等解锁的兜底轮询（防止漏掉解锁通知后一直不恢复）
    private var unlockWatch: DispatchWorkItem?

    /// 系统状态通知的 token，退出时注销
    private var systemObservers: [NSObjectProtocol] = []

    /// 用户选定 / 即将使用的刷新率（虚拟屏未启用时也能读到）
    private(set) var preferredRefreshRate: Double = Preferences.refreshRate

    /// 可选刷新率档位（与建屏时使用的同一份列表）
    var availableRefreshRates: [Double] {
        RefreshRates.selectable
    }

    /// 当前目标状态。没有受管物理屏时视为原生。
    var state: DisplayState {
        activeUnit?.state ?? .native
    }

    /// 虚拟屏当前实际刷新率，未启用时为 0
    var refreshRate: Double {
        guard let unit = activeUnit, unit.state == .hidpi else { return 0 }
        return unit.refreshRate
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

        if Preferences.restoreHiDPIOnLaunch {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self else { return }
                // 开机自动登录后如果立刻锁屏，这时候建屏必然失败，等解锁再来
                if self.gate.isSuspended {
                    self.pendingRestore = true
                    Log.info("HiDPI: 启动时处于锁屏，等解锁后再恢复")
                    return
                }
                self.apply(.hidpi, silentIfFailed: true)
            }
        } else {
            notifyUpdate()
        }
    }

    // MARK: - 切换

    func apply(_ newState: DisplayState, silentIfFailed: Bool = false) {
        guard !gate.isSuspended else {
            // 睡眠 / 锁屏期间改显示配置不会真正生效，先记下来，解锁后再做
            pendingRestore = (newState == .hidpi)
            notifyUpdate()
            return
        }
        guard !isWorking else { return }

        // 已经是目标状态就直接忽略。这里以前写成 `|| newState == .hidpi`，
        // 导致重复点「HiDPI」会把虚拟屏销毁重建一次 —— 每次都多一个显示器身份。
        guard newState != state else {
            notifyUpdate()
            return
        }

        isWorking = true
        defer { isWorking = false }

        switch newState {
        case .native:
            stopObserving()
            activeUnit?.apply(.native)
            notifyUpdate()

        case .hidpi:
            let unit = ensureActiveUnit()
            unit.apply(.hidpi, silentIfFailed: silentIfFailed)
            notifyUpdate()
        }
    }

    /// 选出受管的物理屏单元。
    ///
    /// 单显示器版本：取像素面积最大的那块物理屏，排除本进程已创建的虚拟屏。
    /// 已经为同一块屏建立过单元时复用它，避免把虚拟屏拆了重建（会多一个身份）。
    private func ensureActiveUnit() -> DisplayUnit {
        let target = pickPhysicalDisplay()

        if let unit = activeUnit, unit.identity == target.identity {
            unit.rebind(displayID: target.displayID)
            return unit
        }

        // 换了屏：先释放旧单元的虚拟屏
        activeUnit?.destroy()

        let unit = DisplayUnit(
            displayID: target.displayID,
            identity: target.identity,
            framebufferSize: HiDPITarget.framebufferSize,
            refreshRate: preferredRefreshRate,
            host: self
        )
        activeUnit = unit
        return unit
    }

    /// 选中的物理屏标识与稳定身份
    private struct PhysicalTarget {
        let displayID: CGDirectDisplayID
        let identity: String
    }

    private func pickPhysicalDisplay() -> PhysicalTarget {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return PhysicalTarget(displayID: kCGNullDirectDisplay, identity: "none")
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)

        let virtualID = activeUnit?.bridge.displayID ?? kCGNullDirectDisplay
        var best = kCGNullDirectDisplay
        var bestArea: size_t = 0
        for id in ids where id != virtualID {
            let area = CGDisplayPixelsWide(id) * CGDisplayPixelsHigh(id)
            if area > bestArea {
                bestArea = area
                best = id
            }
        }
        return PhysicalTarget(displayID: best, identity: Self.identity(of: best))
    }

    /// 物理屏的稳定身份。
    ///
    /// CGDirectDisplayID 在拔插后会变，UUID 不会。多屏上线后虚拟屏的 serialNum
    /// 推导必须混入这个值，否则同尺寸的两块虚拟屏会撞身份。
    static func identity(of displayID: CGDirectDisplayID) -> String {
        guard displayID != kCGNullDirectDisplay,
              let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue()
        else {
            return "none"
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    // MARK: - 刷新率

    /// 切换刷新率。
    ///
    /// 虚拟屏在跑就地重新 applySettings（不销毁、不换身份、不产生新 UUID / ICC）；
    /// 没在跑就只记下偏好，下次启用时生效。
    @discardableResult
    func setRefreshRate(_ hz: Double) -> Bool {
        guard hz > 0 else { return false }

        preferredRefreshRate = hz
        Preferences.refreshRate = hz

        guard let unit = activeUnit else {
            notifyUpdate()
            return true
        }
        return unit.setRefreshRate(hz)
    }

    // MARK: - 电源 / 会话状态

    /// 监听睡眠、唤醒、屏幕开关、锁屏。这些阶段显示配置不属于本会话，
    /// 早先没有这层监听，所以每次唤醒都会在登录窗口上瞎修 3 次然后报错。
    private func startWatchingSystemState() {
        guard systemObservers.isEmpty else { return }

        let workspace = NSWorkspace.shared.notificationCenter

        func watch(_ name: Notification.Name, _ label: String, _ action: @escaping () -> Void) {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                Log.info("HiDPI: 收到系统通知 —— %@", label)
                action()
            }
            systemObservers.append(token)
        }

        watch(NSWorkspace.willSleepNotification, "系统睡眠") { [weak self] in
            self?.suspendReason("系统睡眠")
        }
        watch(NSWorkspace.screensDidSleepNotification, "屏幕关闭") { [weak self] in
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

    /// 进入暂停：取消排队的探活，之后一切修复动作都被 gate 挡住。
    private func suspendReason(_ reason: String) {
        pendingCheck?.cancel()
        pendingCheck = nil
        unlockWatch?.cancel()
        unlockWatch = nil
        gate.settleUntil = nil
        guard !gate.isSuspended else { return }
        gate.isSuspended = true
        Log.info("HiDPI: 暂停自愈（%@）", reason)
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
        activeUnit?.resetRepairBudget()

        Log.info("HiDPI: 恢复自愈（%@），静默 %.0f 秒", reason, Self.wakeSettleWindow)

        guard state == .hidpi else {
            // 锁屏期间被搁置的恢复请求，现在补上
            if pendingRestore {
                pendingRestore = false
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeSettleWindow) { [weak self] in
                    guard let self, !self.gate.isSuspended, self.state == .native else { return }
                    self.apply(.hidpi, silentIfFailed: true)
                }
            }
            return
        }

        // 之前在连续失败后停过手，这里重新给一轮机会
        if !isObserving {
            startObserving()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeSettleWindow) { [weak self] in
            guard let self, self.state == .hidpi, !self.gate.isSuspended else { return }
            self.scheduleProbe()
        }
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

    // MARK: - 事件驱动的自愈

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

    /// 在后台线程 fork 探活子进程，结果回主线程处理。
    private func scheduleProbe() {
        guard state == .hidpi, let unit = activeUnit,
              !probeInFlight, !gate.isSuspended else { return }
        probeInFlight = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Probe.run()
            DispatchQueue.main.async {
                guard let self else { return }
                self.probeInFlight = false
                guard self.gate.allowsAction, self.activeUnit === unit else { return }
                // 探活失败（子进程没起来）不当作故障，下个周期再看
                guard let result else { return }
                unit.handleProbe(result)
            }
        }
    }

    // MARK: - DisplayUnitHost

    func unitDidUpdate(_ unit: DisplayUnit) {
        notifyUpdate()
    }

    func unit(_ unit: DisplayUnit, didFailWith message: String) {
        lastError = message
        delegate?.displayController(self, didFailWith: message)
    }

    func unitDidExhaustRepairBudget(_ unit: DisplayUnit, message: String) {
        // 停手时把预算清零并重新给用户一个干净的重试机会：
        // 用户手动切回 2K 再启用，或唤醒之后，都从零开始计数。
        unit.resetRepairBudget()
        stopObserving()
        lastError = message
        delegate?.displayController(self, didFailWith: message)
    }

    func unitDidDetectNoPhysicalDisplay(_ unit: DisplayUnit) {
        // 只剩虚拟屏自己 = 外接屏没插。停止巡检并释放虚拟屏。
        stopObserving()
        notifyUpdate()
    }

    func unitNeedsObservationStart(_ unit: DisplayUnit) {
        startObserving()
    }

    func unitNeedsQuickRecheck(_ unit: DisplayUnit, delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.activeUnit === unit else { return }
            self.scheduleProbe()
        }
    }

    // MARK: - 辅助

    private func notifyUpdate() {
        delegate?.displayControllerDidUpdate(self)
    }

    /// 退出前清理，让屏幕立刻回到原生
    func shutdown() {
        stopObserving()
        activeUnit?.destroy()
    }

    /// 供菜单展示：当前使用的显示器身份号
    var serialNumForDisplay: UInt32 {
        activeUnit?.bridge.currentSerialNum ?? 0
    }
}

// MARK: - 探活子进程

enum ProbeResult {
    case ok         // 镜像关系正确，帧缓冲是 2 倍逻辑分辨率
    case notHiDPI   // 虚拟屏在，但掉进了 1:1 模式（缩放丢了）
    case mirrorBroken // HiDPI 正常，但不是镜像关系（镜像被摘掉 / 被改成扩展）
    case idle       // 只有虚拟屏自己，外接屏没插
    case asleep     // 显示器睡着了（合盖 / 显示休眠），拓扑暂时不可信
    case failed     // 查询失败
}

enum Probe {
    /// 在**独立子进程**里查询真实显示拓扑。
    /// 本进程的 CG 连接在别人改过配置后会读到过期值，不可信。
    ///
    /// 调用方必须在后台线程调用（内部会阻塞等待子进程）。
    static func run() -> ProbeResult? {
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

        guard let output = String(data: data, encoding: .utf8) else { return .failed }
        if output.hasPrefix("ok")         { return .ok }
        if output.hasPrefix("asleep")     { return .asleep }
        if output.hasPrefix("idle")       { return .idle }
        if output.hasPrefix("nothidpi")   { return .notHiDPI }
        if output.hasPrefix("broken")     { return .mirrorBroken }
        return .failed
    }

    /// 子进程入口。返回进程退出码。
    static func checkAndExit() -> Int32 {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            print("broken reason=nodisplay")
            return 0
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)

        // 显示器睡着了：合盖 / 显示休眠时拓扑会短暂「只剩一块」甚至看不到，
        // 这时任何结论都是错的，直接告诉调用方「别判断」。
        var anyAwake = false
        for id in ids where CGDisplayIsAsleep(id) == 0 {
            anyAwake = true
        }
        if !anyAwake {
            print("asleep")
            return 0
        }

        // 只剩虚拟屏自己 = 外接屏没插
        if count <= 1 {
            print("idle")
            return 0
        }

        let wantW = Int(HiDPITarget.framebufferSize.width)
        let wantH = Int(HiDPITarget.framebufferSize.height)

        var good = false       // 镜像 + HiDPI 都对
        var scaleLost = false  // 帧缓冲尺寸对，但掉进了 1:1 模式
        var topo = ""

        for id in ids {
            let master = CGDisplayMirrorsDisplay(id)
            guard let mode = CGDisplayCopyDisplayMode(id) else { continue }
            let pxW = mode.pixelWidth
            let pxH = mode.pixelHeight
            let ptW = mode.width
            let ptH = mode.height
            topo += "#\(id):\(pxW)x\(pxH)/\(ptW)x\(ptH)(m=\(master)) "

            // 真 HiDPI 的判据：帧缓冲 = 2 倍逻辑尺寸
            let isHiDPI = pxW == wantW && pxH == wantH && ptW * 2 == pxW && ptH * 2 == pxH
            if isHiDPI {
                if master != kCGNullDirectDisplay { good = true }
            } else if pxW == wantW && pxH == wantH {
                // 尺寸对但缩放不对 = 这个显示器身份被系统降级成 1:1 了
                scaleLost = true
            }
        }

        if good {
            print("ok")
        } else if scaleLost {
            print("nothidpi \(topo)")
        } else {
            print("broken \(topo)")
        }
        return 0
    }
}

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

/// 管理虚拟屏的生命周期、镜像关系和自愈。
///
/// 关键约束（都是实测踩出来的）：
/// - 本进程的 CoreGraphics 连接在别人改过显示配置后会读到**过期状态**，
///   所以判断真实拓扑必须另起一个短命子进程（`--check`）去问 WindowServer。
/// - 物理屏是虚拟屏的 hardware mirror，虚拟屏消失后物理屏自行恢复原生模式。
/// - 修复动作必须是**有上限**的：每重建一次虚拟屏就有可能让系统分配一个新的显示器
///   UUID 与 ICC 描述文件，无上限重试会把系统拖死。所以重建走指数退避 + 次数上限。
final class VirtualDisplayController {

    /// HiDPI 目标帧缓冲尺寸（逻辑分辨率的一半）
    static let framebufferSize = CGSize(width: 3840, height: 2160)

    /// 一次故障最多连续重建几次虚拟屏，超过就停手交给用户
    private static let maxConsecutiveRebuilds = 3

    /// 可用的显示器身份槽位数，跟桥接层保持一致
    private static let identitySlotCount = 4

    /// 切换刷新率之后的静默期，期间不接受探活结论
    private static let rateSwitchSettleWindow: TimeInterval = 5

    /// 低频兜底巡检间隔。事件回调已经覆盖绝大多数情况，这里只防漏。
    private static let safetyProbeInterval: TimeInterval = 15

    /// 事件抖动后的去抖延迟（WindowServer 一次切换会连发多个回调）
    private static let reconfigureDebounce: TimeInterval = 0.8

    /// 唤醒 / 解锁之后的静默期。WindowServer 把新拓扑落地要几秒，
    /// 这段时间的探活结果全是噪音，不能当成故障去修。
    private static let wakeSettleWindow: TimeInterval = 4

    /// 镜像重连的软重试次数。只重连镜像、不重建虚拟屏，不消耗修复预算。
    private static let maxSoftMirrorRetries = 3

    weak var delegate: VirtualDisplayControllerDelegate?

    private(set) var state: DisplayState = .native
    private(set) var lastError: String?

    private let bridge = VirtualDisplayBridge()
    private var safetyTimer: Timer?
    private var pendingCheck: DispatchWorkItem?
    private var brokeStreak = 0
    private var consecutiveRebuilds = 0
    private var isWorking = false
    private var probeInFlight = false
    private var isObserving = false

    /// 最近一次切换刷新率的时刻。切档会重排显示拓扑，这期间探活必然报错，
    /// 所以给它一个静默窗口，别把正常的重新配置当成故障去「修复」。
    private var lastRateSwitchAt: Date?

    // MARK: 电源 / 会话状态

    /// 系统是否处于「不该动手」的状态：睡眠中、屏幕已关、锁屏、会话被切走。
    /// 这些阶段显示配置不属于我们这一会话，探活必然报错、修复必然失败，
    /// 硬修只会把 3 次重建预算耗光，然后弹一个用户根本看不到的失败提示。
    private var isSuspended = false

    /// 唤醒 / 解锁后的静默期截止时刻
    private var settleUntil: Date?

    /// 镜像软重试已经用了几次
    private var softMirrorRetries = 0

    /// 锁屏 / 睡眠期间被搁置的恢复请求，等解锁后再执行
    private var pendingRestore = false

    /// 等解锁的兜底轮询（防止漏掉解锁通知后一直不恢复）
    private var unlockWatch: DispatchWorkItem?

    /// 系统状态通知的 token，退出时注销
    private var systemObservers: [NSObjectProtocol] = []

    /// 虚拟屏当前实际刷新率，未启用时为 0
    var refreshRate: Double {
        state == .hidpi ? bridge.refreshRate : 0
    }

    /// 用户选定 / 即将使用的刷新率（虚拟屏未启用时也能读到）
    private(set) var preferredRefreshRate: Double = Preferences.refreshRate

    /// 可选刷新率档位（与建屏时使用的同一份列表）
    var availableRefreshRates: [Double] {
        RefreshRates.selectable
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
                if self.isSuspended {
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
        guard !isSuspended else {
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

        consecutiveRebuilds = 0
        brokeStreak = 0

        switch newState {
        case .native:
            transitionToNative()
        case .hidpi:
            transitionToHiDPI(silentIfFailed: silentIfFailed)
        }
    }

    private func transitionToNative() {
        stopObserving()
        bridge.destroy()
        state = .native
        lastError = nil
        // 给 WindowServer 一点时间把虚拟屏摘掉、物理屏回到原生模式
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.notifyUpdate()
        }
    }

    private func transitionToHiDPI(silentIfFailed: Bool) {
        lastError = nil

        // 建屏可能因身份被占用而失败（例如上次 App 被强杀，旧虚拟屏成了孤儿、
        // 把那个 serial 占着不放）。这种情况换下一个身份槽位重试即可，不用惊动用户。
        var lastMessage: String?
        var created = false
        for attempt in 0..<Self.identitySlotCount {
            do {
                try bridge.create(
                    withFramebufferWidth: UInt32(Self.framebufferSize.width),
                    height: UInt32(Self.framebufferSize.height),
                    refreshRate: preferredRefreshRate
                )
                created = true
                break
            } catch {
                lastMessage = (error as NSError).localizedDescription
                if attempt < Self.identitySlotCount - 1 {
                    Log.info("HiDPI: 身份被占用，换槽位重试（第 %d 次）", attempt + 1)
                    bridge.resetIdentity()
                }
            }
        }

        guard created else {
            let message = lastMessage ?? "无法创建虚拟屏"
            lastError = message
            state = .native
            notifyUpdate()
            if !silentIfFailed {
                delegate?.displayController(self, didFailWith: message)
            }
            return
        }

        state = .hidpi
        markHiDPIEnabled()

        // 给 WindowServer 时间把新显示器接进拓扑，再建立镜像
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }

            let ok = self.mirror(force: true)
            if !ok {
                self.lastError = "无法建立镜像关系"
                if !silentIfFailed {
                    self.delegate?.displayController(self, didFailWith: "无法建立镜像关系，请确认显示器已连接")
                }
            }
            self.notifyUpdate()
            self.startObserving()
        }
    }

    // MARK: - 刷新率

    /// 切换刷新率。
    ///
    /// 虚拟屏在跑就地重新 applySettings（不销毁、不换身份、不产生新 UUID / ICC）；
    /// 没在跑就只记下偏好，下次启用时生效。
    ///
    /// 曾经试过走子进程切 CGDisplayMode，但 HiDPI 模式不会出现在模式枚举里
    /// （系统只按模式表最高档生成一个），那条路根本挑不到目标模式。
    @discardableResult
    func setRefreshRate(_ hz: Double) -> Bool {
        guard hz > 0 else { return false }

        preferredRefreshRate = hz
        Preferences.refreshRate = hz

        guard state == .hidpi, bridge.isActive else {
            notifyUpdate()
            return true
        }

        lastRateSwitchAt = Date()

        // 模式表变了 WindowServer 会重排拓扑，先把镜像摘掉再重建，避免中途打架
        let ok = bridge.applyRefreshRate(hz)
        if !ok {
            lastError = "系统拒绝了 \(Int(hz))Hz 这一档"
            notifyUpdate()
            delegate?.displayController(self, didFailWith: "无法切换到 \(Int(hz)) Hz。")
            return false
        }

        lastError = nil
        notifyUpdate()

        // 换模式后镜像关系大概率被摘掉，稍等再重新建立
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.state == .hidpi, self.bridge.isActive else { return }
            _ = self.mirror(force: true)
            self.notifyUpdate()
        }
        return true
    }

    // MARK: - 镜像

    /// 找出需要被镜像的真实显示器：排除虚拟屏，取像素面积最大的一块
    private func physicalDisplay() -> CGDirectDisplayID {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return kCGNullDirectDisplay
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)

        let virtualID = bridge.displayID
        var best = kCGNullDirectDisplay
        var bestArea: size_t = 0
        for id in ids where id != virtualID {
            let area = CGDisplayPixelsWide(id) * CGDisplayPixelsHigh(id)
            if area > bestArea {
                bestArea = area
                best = id
            }
        }
        return best
    }

    @discardableResult
    private func mirror(force: Bool) -> Bool {
        guard bridge.isActive else { return false }
        let phys = physicalDisplay()
        guard phys != kCGNullDirectDisplay else { return false }

        if !force && CGDisplayMirrorsDisplay(phys) == bridge.displayID {
            return true
        }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }
        let mirrorErr = CGConfigureDisplayMirrorOfDisplay(config, phys, bridge.displayID)
        let doneErr = CGCompleteDisplayConfiguration(config, .forSession)
        return mirrorErr == .success && doneErr == .success
    }

    // MARK: - 电源 / 会话状态

    /// 当前会话的屏幕是否锁着
    private static var isScreenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        // 这个键可能是 NSNumber / CFBoolean，统一走 boolValue
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }

    /// 现在允许探活和修复吗？睡眠、锁屏、唤醒静默期一律不动手。
    private var canRepairNow: Bool {
        guard !isSuspended, state == .hidpi else { return false }
        // 实时兜底：锁屏 / 登录窗口期间显示配置不属于本会话，改也白改
        if Self.isScreenLocked { return false }
        if let settleUntil, Date() < settleUntil { return false }
        return true
    }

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
            if Self.isScreenLocked {
                self.suspendReason("已唤醒但仍锁屏")
            } else {
                self.resumeAfterWake(reason: "系统唤醒")
            }
        }
        watch(NSWorkspace.screensDidWakeNotification, "屏幕点亮") { [weak self] in
            guard let self else { return }
            if Self.isScreenLocked {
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
        if Self.isScreenLocked {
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

    /// 进入暂停：取消排队的探活，之后一切修复动作都被 canRepairNow 挡住。
    private func suspendReason(_ reason: String) {
        pendingCheck?.cancel()
        pendingCheck = nil
        unlockWatch?.cancel()
        unlockWatch = nil
        settleUntil = nil
        guard !isSuspended else { return }
        isSuspended = true
        Log.info("HiDPI: 暂停自愈（%@）", reason)
    }

    /// 唤醒 / 解锁：给一段静默期再重新开始，同时把修复预算清零 ——
    /// 一次正常的睡眠唤醒不该被算成「修复失败」。
    private func resumeAfterWake(reason: String) {
        // 有些来路的「解锁」通知会在屏幕仍锁着的时候冒出来（显示休眠/唤醒也会发一对），
        // 以会话的真实状态为准：还锁着就继续等。
        guard !Self.isScreenLocked else {
            suspendReason("\(reason)，但屏幕仍锁着")
            scheduleUnlockWatch()
            return
        }

        unlockWatch?.cancel()
        unlockWatch = nil
        isSuspended = false
        settleUntil = Date().addingTimeInterval(Self.wakeSettleWindow)
        brokeStreak = 0
        consecutiveRebuilds = 0
        softMirrorRetries = 0
        probeInFlight = false

        Log.info("HiDPI: 恢复自愈（%@），静默 %.0f 秒", reason, Self.wakeSettleWindow)

        guard state == .hidpi else {
            // 锁屏期间被搁置的恢复请求，现在补上
            if pendingRestore {
                pendingRestore = false
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.wakeSettleWindow) { [weak self] in
                    guard let self, !self.isSuspended, self.state == .native else { return }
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
            guard let self, self.state == .hidpi, !self.isSuspended else { return }
            self.scheduleProbe()
        }
    }

    /// 等解锁的兜底轮询：万一解锁通知没送达，也不会一直卡在暂停状态。
    private func scheduleUnlockWatch(attempt: Int = 0) {
        unlockWatch?.cancel()
        guard attempt < 30 else { return }   // 最多盯 60 秒，之后仍靠系统通知

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if Self.isScreenLocked {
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
        brokeStreak = 0
        consecutiveRebuilds = 0
        softMirrorRetries = 0
    }

    /// CG 回调入口。只做去抖，不直接干活。
    fileprivate func handleDisplayReconfiguration(_ flags: CGDisplayChangeSummaryFlags) {
        guard state == .hidpi, !isSuspended else { return }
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
        guard state == .hidpi, !probeInFlight, !isSuspended else { return }
        probeInFlight = true

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = Probe.run()
            DispatchQueue.main.async {
                guard let self else { return }
                self.probeInFlight = false
                self.handleProbe(result)
            }
        }
    }

    private func handleProbe(_ result: ProbeResult?) {
        guard canRepairNow else { return }
        // 探活失败（子进程没起来）不当作故障，下个周期再看
        guard let result else { return }

        // 刚切过刷新率：WindowServer 还在重排拓扑，这时候的结果不可信
        if let at = lastRateSwitchAt, Date().timeIntervalSince(at) < Self.rateSwitchSettleWindow {
            return
        }

        switch result {
        case .ok:
            if brokeStreak > 0 {
                brokeStreak = 0
                notifyUpdate()
            }
            // 连续一段时间都正常，才把重建计数清零，避免反复抖动的机器被永久判定为「故障」
            if consecutiveRebuilds > 0 {
                consecutiveRebuilds = 0
            }

        case .asleep:
            // 显示器睡着了（合盖 / 显示休眠）。拓扑会短暂「消失」，这不是故障。
            return

        case .idle:
            // 只剩虚拟屏自己：外接屏多半被拔了。但屏幕刚睡的瞬间也会短暂只剩一块，
            // 所以要求连续两轮确认，再释放虚拟屏。
            brokeStreak += 1
            guard brokeStreak >= 2 else { return }
            brokeStreak = 0
            stopObserving()
            bridge.destroy()
            state = .native
            lastError = nil
            notifyUpdate()

        case .notHiDPI:
            brokeStreak += 1
            guard brokeStreak >= 2 else {
                scheduleQuickRecheck()
                return
            }
            brokeStreak = 0
            // 掉进 1:1 说明这个显示器身份被 WindowServer 记成「拿不到 HiDPI」了，
            // 同一身份再怎么重建都救不回来，必须换一个身份槽位。
            repairIdentityDegraded()

        case .mirrorBroken, .failed:
            brokeStreak += 1
            // 宽限一次，避免拔插瞬间抖动；但别干等 15 秒的兜底周期
            guard brokeStreak >= 2 else {
                scheduleQuickRecheck()
                return
            }
            brokeStreak = 0
            repair()
        }
    }

    /// 第一次探活报错后的快速复查：3 秒后再看，而不是等兜底周期
    private func scheduleQuickRecheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.scheduleProbe()
        }
    }

    /// 身份被降级：直接换槽位重建，不要浪费时间在原身份上重试。
    private func repairIdentityDegraded() {
        guard canRepairNow else { return }

        consecutiveRebuilds += 1
        guard consecutiveRebuilds <= Self.maxConsecutiveRebuilds else {
            stopObserving()
            let message = "连续 \(Self.maxConsecutiveRebuilds) 次换身份都没能恢复 HiDPI，已停止重试。"
                + "请手动切回原生分辨率后再重新启用 HiDPI。"
            lastError = message
            delegate?.displayController(self, didFailWith: message)
            return
        }

        Log.info("HiDPI: 检测到身份降级，换槽位重建（第 %d 次）", consecutiveRebuilds)
        rebuildVirtualDisplay(rotateIdentity: true)
    }

    /// 分级修复：先重连镜像，实在不行才重建虚拟屏，且次数有上限。
    ///
    /// 身份槽位只在**反复重建仍失败**时才轮换 —— 每轮换一次系统就多记一个显示器 UUID，
    /// 所以要尽量省着用。
    private func repair() {
        guard canRepairNow else {
            Log.info("HiDPI: 跳过修复（睡眠 / 锁屏 / 唤醒静默期）")
            return
        }

        // 1) 虚拟屏还在，多半只是镜像关系丢了 —— 重连即可，不动身份、不动预算。
        //    唤醒后头几次重连经常打空（WindowServer 还没准备好），所以这里多试几次，
        //    试完还不行才升级到重建。
        if bridge.isActive {
            if mirror(force: true) {
                softMirrorRetries = 0
                notifyUpdate()
                return
            }

            softMirrorRetries += 1
            if softMirrorRetries <= Self.maxSoftMirrorRetries {
                let delay = Double(softMirrorRetries) * 1.5
                Log.info("HiDPI: 重连镜像失败，%.1f 秒后重试（软重试 %d/%d）",
                      delay, softMirrorRetries, Self.maxSoftMirrorRetries)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.repair()
                }
                return
            }
            softMirrorRetries = 0
        }

        // 2) 只能重建。硬上限，防止把系统拖进 UUID 风暴。
        consecutiveRebuilds += 1
        guard consecutiveRebuilds <= Self.maxConsecutiveRebuilds else {
            stopObserving()
            let message = "自动修复连续失败 \(Self.maxConsecutiveRebuilds) 次，已停止重试。"
                + "请手动切回原生分辨率后再重新启用 HiDPI。"
            lastError = message
            delegate?.displayController(self, didFailWith: message)
            return
        }

        // 前两次沿用原身份（不产生新 UUID），第三次才怀疑身份被降级、换槽位
        let rotateIdentity = consecutiveRebuilds >= Self.maxConsecutiveRebuilds

        // 指数退避：1s、2s、4s
        let delay = pow(2.0, Double(consecutiveRebuilds - 1))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.rebuildVirtualDisplay(rotateIdentity: rotateIdentity)
        }
    }

    /// 重建虚拟屏。默认复用原身份，只有 rotateIdentity 为真才轮换槽位。
    private func rebuildVirtualDisplay(rotateIdentity: Bool) {
        // 退避期间可能已经睡下去或锁屏了，那就别烧预算
        guard canRepairNow else {
            Log.info("HiDPI: 跳过重建（睡眠 / 锁屏 / 唤醒静默期）")
            return
        }

        Log.info("HiDPI: 重建虚拟屏（第 %d 次，换身份=%@）",
              consecutiveRebuilds, rotateIdentity ? "是" : "否")

        if rotateIdentity {
            bridge.resetIdentity()
        }
        bridge.destroy()
        do {
            try bridge.create(
                withFramebufferWidth: UInt32(Self.framebufferSize.width),
                height: UInt32(Self.framebufferSize.height),
                refreshRate: preferredRefreshRate
            )
        } catch {
            lastError = (error as NSError).localizedDescription
            notifyUpdate()
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.state == .hidpi, !self.isSuspended else { return }
            self.mirror(force: true)
            self.notifyUpdate()
        }
    }

    // MARK: - 辅助

    private func notifyUpdate() {
        delegate?.displayControllerDidUpdate(self)
    }

    /// 让下次启动恢复 HiDPI（用户主动选了 HiDPI 才记）
    private func markHiDPIEnabled() {
        Preferences.restoreHiDPIOnLaunch = true
        Preferences.hasEverEnabledHiDPI = true
    }

    /// 退出前清理，让屏幕立刻回到原生
    func shutdown() {
        stopObserving()
        bridge.destroy()
    }

    /// 供菜单展示：当前使用的显示器身份号
    var serialNumForDisplay: UInt32 {
        bridge.currentSerialNum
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

        let wantW = Int(VirtualDisplayController.framebufferSize.width)
        let wantH = Int(VirtualDisplayController.framebufferSize.height)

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

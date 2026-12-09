import AppKit
import CoreGraphics

/// 虚拟屏的目标几何。逻辑分辨率是帧缓冲的一半，所以 3840 × 2160 对应 1920 × 1080。
///
/// 每块物理屏用的帧缓冲相同，靠身份盐值区分（见 DisplayIdentity）——
/// 不能靠改帧缓冲尺寸来区分，那会把逻辑分辨率一起改掉。
enum HiDPITarget {
    static let framebufferSize = CGSize(width: 3840, height: 2160)
}

/// 全局「现在能不能动手」的判断。
///
/// 睡眠、屏幕关闭、锁屏、会话切走、唤醒静默期都挡在这里。单个显示器自身的状态
/// （是否正处于 HiDPI）不在此判断范围内，由 DisplayUnit 自行确认。
final class DisplaysGate {

    /// 系统是否处于不该动手的状态。
    var isSuspended = false

    /// 唤醒 / 解锁后的静默期截止时刻。
    var settleUntil: Date?

    /// 当前会话的屏幕是否锁着。
    static var isScreenLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        // 这个键可能是 NSNumber 或 CFBoolean，统一走 boolValue
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false
    }

    /// 允许探活与修复吗？调用方仍需另外确认自己处于 HiDPI。
    var allowsAction: Bool {
        guard !isSuspended else { return false }
        // 实时兜底：锁屏 / 登录窗口期间显示配置不属于本会话，改也白改
        if Self.isScreenLocked { return false }
        if let settleUntil, Date() < settleUntil { return false }
        return true
    }
}

/// DisplayUnit 需要控制器执行的全局动作。
///
/// 显示变化回调、探活子进程、自愈循环的启停都是进程级资源，由控制器统一持有；
/// 单元只上报「我需要它」或「我出问题了」，不自行注册。
protocol DisplayUnitHost: AnyObject {

    /// 全局动作闸门
    var gate: DisplaysGate { get }

    /// 这块屏在记录布局里的目标原点
    func targetOrigin(for identity: String) -> CGPoint?

    /// 重连其余屏的镜像。某块屏改模式会让别的镜像从属被系统重算，需要重新建立。
    func unitNeedsMirrorRefresh(_ unit: DisplayUnit)

    /// 状态或刷新率变化，需要刷新菜单
    func unitDidUpdate(_ unit: DisplayUnit)

    /// 需要让用户知道的问题
    func unit(_ unit: DisplayUnit, didFailWith message: String)

    /// 自动修复连续失败，已停止重试
    func unitDidExhaustRepairBudget(_ unit: DisplayUnit, message: String)

    /// 只剩虚拟屏自己，物理屏已不在线
    func unitDidDetectNoPhysicalDisplay(_ unit: DisplayUnit)

    /// 开始监听显示拓扑变化
    func unitNeedsObservationStart(_ unit: DisplayUnit)

    /// 请在指定延迟后重新探活一次
    func unitNeedsQuickRecheck(_ unit: DisplayUnit, delay: TimeInterval)

    /// 这个 displayID 现在对应的显示器 UUID。读不到时返回 nil，调用方不作结论。
    ///
    /// 系统会回收 `CGDirectDisplayID` 并分配给别的屏，单元不能只看 ID 就动手。
    func uuidStringOfDisplay(_ displayID: CGDirectDisplayID) -> String?
}

/// 一屏一套控制器：一个物理显示器，以及为它创建的那块虚拟屏。
///
/// 拆分自原先的 VirtualDisplayController。每个实例只关心「我这块屏」的虚拟屏生命周期、
/// 镜像关系与自愈预算，不再持有电源 / 会话状态，也不注册显示变化回调。
///
/// 关键约束（都是实测踩出来的，改动前先读 AGENTS.md「关键约束」）：
/// - 物理屏是虚拟屏的 hardware mirror，虚拟屏消失后物理屏自行恢复原生模式；
/// - 修复动作必须有上限，每重建一次都可能让系统分配新的显示器 UUID 与 ICC 描述文件；
/// - 主进程的 CG 连接在别人改过显示配置后会读到过期状态，探活必须走子进程。
final class DisplayUnit {

    /// 一次故障最多连续重建几次虚拟屏，超过就停手交给用户
    private static let maxConsecutiveRebuilds = 3

    /// 可用的显示器身份槽位数，与桥接层保持一致
    private static let identitySlotCount = 4

    /// 切换刷新率之后的静默期，期间不接受探活结论
    private static let rateSwitchSettleWindow: TimeInterval = 5

    /// 镜像重连的软重试次数。只重连镜像、不重建虚拟屏，不消耗修复预算。
    private static let maxSoftMirrorRetries = 3

    /// 物理屏标识。拔插后 CGDirectDisplayID 会变，由控制器在刷新时更新。
    private(set) var displayID: CGDirectDisplayID

    /// 物理屏的稳定身份，跨拔插与重连保持不变。控制器用它做单元字典的键。
    ///
    /// 例外是系统给同一块面板重新分配 UUID：此时控制器按面板签名认出它，
    /// 由 `adopt(identity:displayID:)` 就地改写，不销毁重建。
    private(set) var identity: String

    /// 面板签名（厂商 + 型号 + EDID 序列号）。UUID 变了但面板没变时靠它认人。
    let panelKey: String?

    /// 由物理屏身份分配到的盐值，混入虚拟屏的 serialNum 推导 ——
    /// 否则两块同为 3840 × 2160 的虚拟屏会算出同一个身份，WindowServer 会把它们当成同一块屏。
    let salt: UInt32

    /// 本屏的目标帧缓冲尺寸，逻辑分辨率为它的一半。
    let framebufferSize: CGSize

    /// 虚拟屏桥接对象。一个实例 = 一块虚拟屏。
    let bridge = VirtualDisplayBridge()

    private weak var host: DisplayUnitHost?

    private(set) var state: DisplayState = .native
    private(set) var lastError: String?

    /// 自动修复预算耗尽后置位。多屏下不能因为一块屏失败就连带停掉其他屏，
    /// 所以「停手」是每块屏自己的状态，而不是控制器的全局状态。
    private(set) var isHalted = false

    /// 本屏选定 / 即将使用的刷新率
    var preferredRefreshRate: Double

    private var brokeStreak = 0
    private var consecutiveRebuilds = 0
    private var softMirrorRetries = 0

    /// 最近一次切换刷新率的时刻。切档会重排显示拓扑，这期间探活必然报错，
    /// 所以给它一个静默窗口，别把正常的重新配置当成故障去「修复」。
    private var lastRateSwitchAt: Date?

    /// 虚拟屏当前实际刷新率，未启用时为 0
    var refreshRate: Double {
        state == .hidpi ? bridge.refreshRate : 0
    }

    /// 虚拟屏的 CGDirectDisplayID，未创建时为 kCGNullDirectDisplay
    var virtualDisplayID: CGDirectDisplayID {
        bridge.displayID
    }

    /// 现在允许探活和修复吗
    private var canRepairNow: Bool {
        guard let host, host.gate.allowsAction else { return false }
        return state == .hidpi && !isHalted
    }

    init(displayID: CGDirectDisplayID,
         identity: String,
         panelKey: String?,
         salt: UInt32,
         framebufferSize: CGSize,
         refreshRate: Double,
         host: DisplayUnitHost) {
        self.displayID = displayID
        self.identity = identity
        self.panelKey = panelKey
        self.salt = salt
        self.framebufferSize = framebufferSize
        self.preferredRefreshRate = refreshRate
        self.host = host
        // 盐值必须在 create 之前设好，serialNum 只在建屏那一刻参与推导
        bridge.setIdentitySalt(salt)
    }

    // MARK: - 切换

    /// 切到目标状态。调用方负责幂等与并发守卫。
    func apply(_ newState: DisplayState, silentIfFailed: Bool = false) {
        consecutiveRebuilds = 0
        brokeStreak = 0
        // 用户主动操作 = 重新给一轮机会，不再因为之前连续失败而保持停手
        isHalted = false

        switch newState {
        case .native:
            // 先落盘再销毁：顺序反过来的话，进程在中间被强杀会留下「已关闭但记着启用」
            Preferences.setEnabled(false, for: identity)
            transitionToNative()
        case .hidpi:
            transitionToHiDPI(silentIfFailed: silentIfFailed)
        }
    }

    private func transitionToNative() {
        destroy()
        // 给 WindowServer 一点时间把虚拟屏摘掉、物理屏回到原生模式
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self else { return }
            self.host?.unitDidUpdate(self)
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
                    withFramebufferWidth: UInt32(framebufferSize.width),
                    height: UInt32(framebufferSize.height),
                    refreshRate: preferredRefreshRate
                )
                created = true
                break
            } catch {
                lastMessage = (error as NSError).localizedDescription
                if attempt < Self.identitySlotCount - 1 {
                    Log.info("HiDPI 2K: 身份被占用，换槽位重试（第 %d 次）", attempt + 1)
                    bridge.resetIdentity()
                }
            }
        }

        guard created else {
            let message = lastMessage ?? "无法创建虚拟屏"
            lastError = message
            state = .native
            host?.unitDidUpdate(self)
            if !silentIfFailed {
                host?.unit(self, didFailWith: message)
            }
            return
        }

        state = .hidpi
        markHiDPIEnabled()

        // 给 WindowServer 时间把新显示器接进拓扑，再建立镜像
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self else { return }

            let ok = self.mirror(force: true, origin: self.host?.targetOrigin(for: self.identity))
            if !ok {
                self.lastError = "无法建立镜像关系"
                if !silentIfFailed {
                    self.host?.unit(self, didFailWith: "无法建立镜像关系，请确认显示器已连接")
                }
            }
            self.host?.unitDidUpdate(self)
            self.host?.unitNeedsObservationStart(self)
        }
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
        // 不管虚拟屏在不在跑都记下来：按屏持久化，下次启用这块屏时直接生效
        Preferences.setRefreshRate(hz, for: identity)

        guard state == .hidpi, bridge.isActive else {
            host?.unitDidUpdate(self)
            return true
        }

        lastRateSwitchAt = Date()

        let ok = bridge.applyRefreshRate(hz)
        if !ok {
            lastError = "系统拒绝了 \(Int(hz))Hz 这一档"
            host?.unitDidUpdate(self)
            host?.unit(self, didFailWith: "无法切换到 \(Int(hz)) Hz。")
            return false
        }

        lastError = nil
        host?.unitDidUpdate(self)

        // 换模式后镜像关系大概率被摘掉，稍等再重新建立
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.state == .hidpi, self.bridge.isActive else { return }
            _ = self.mirror(force: true, origin: self.host?.targetOrigin(for: self.identity))
            // 改一块屏的模式会让别的硬件镜像从属被系统重算：实测切换本屏刷新率后，
            // 另一块屏的物理屏会退回它自己记录的小模式（800 × 600 @ 75 Hz），
            // 画面被面板自己放大。重连一次其余屏的镜像即可恢复。
            self.host?.unitNeedsMirrorRefresh(self)
            self.host?.unitDidUpdate(self)
        }
        return true
    }

    // MARK: - 镜像

    /// 虚拟屏已创建、镜像还没建立。此时桌面尚未定型，不能据此排布。
    ///
    /// 镜像失败也会停留在这个状态，所以控制器只能把它当作「稍等」的信号，
    /// 不能无条件等待 —— 排布另有一份超时兜底。
    var isMidTransition: Bool {
        guard state == .hidpi, bridge.isActive else { return false }
        return CGDisplayMirrorsDisplay(displayID) != bridge.displayID
    }

    /// 把本单元对应的物理屏镜像到虚拟屏，并在同一个配置事务里设定虚拟屏的原点。
    ///
    /// 原点必须和镜像一起提交：新建的虚拟屏会先落在原点 `(0,0)`、顺手抢走主屏，
    /// 等下一次事务再摆回去，用户就看到桌面整体左右跳一次。
    /// 两个动作放在一次 `CGBeginDisplayConfiguration` 里，WindowServer 一次算完，
    /// 中间不存在「新屏占着原点」的中间状态。
    ///
    /// - Parameters:
    ///   - force: 为真时即使镜像关系已正确也重新提交一次（修复路径用）
    ///   - origin: 虚拟屏在桌面上的目标原点；nil 表示不动位置
    @discardableResult
    func mirror(force: Bool, origin: CGPoint? = nil) -> Bool {
        guard bridge.isActive else { return false }
        guard displayID != kCGNullDirectDisplay else { return false }
        // 动手之前先确认这个 displayID 还是本屏的。系统回收 ID 后可能把它分配给
        // 另一块物理屏，此时两块单元会互相把同一块屏镜像到各自的虚拟屏，画面来回跳。
        if let current = host?.uuidStringOfDisplay(displayID), current != identity {
            Log.info("HiDPI 2K: 跳过镜像 —— display \(displayID) 已不属于本屏")
            return false
        }

        if !force && origin == nil && CGDisplayMirrorsDisplay(displayID) == bridge.displayID {
            return true
        }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }

        var originErr: CGError = .success
        if let origin {
            originErr = CGConfigureDisplayOrigin(
                config,
                bridge.displayID,
                Int32(origin.x.rounded()),
                Int32(origin.y.rounded())
            )
        }
        let mirrorErr = CGConfigureDisplayMirrorOfDisplay(config, displayID, bridge.displayID)
        let doneErr = CGCompleteDisplayConfiguration(config, .forSession)
        return originErr == .success && mirrorErr == .success && doneErr == .success
    }

    /// 物理屏换了（重新插拔或显示配置变化），更新标识并重新建立镜像。
    func rebind(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    /// 系统给这块面板换了显示器 UUID：把单元就地接到新身份上。
    ///
    /// 虚拟屏、镜像关系与修复预算都不动 —— 面板没变，虚拟屏也就不必重建。
    /// 偏好迁移由控制器在调用前完成（见 `Preferences.migrateIdentity`）。
    func adopt(identity newIdentity: String, displayID newDisplayID: CGDirectDisplayID) {
        identity = newIdentity
        displayID = newDisplayID
    }

    // MARK: - 探活结论

    /// 从一次全局探活快照里得出本屏的结论。
    func probeResult(in snapshot: ProbeSnapshot) -> ProbeResult {
        // 先确认这个 displayID 现在还属于本屏。系统回收 ID 并分配给别的物理屏之后，
        // 残留单元会把自己当成那块屏的主人：探活读出的是别人的镜像关系，于是不断
        // 「修复」，把别人的屏抢过来镜像到自己的虚拟屏上。
        if displayID == kCGNullDirectDisplay { return .idle }
        if let current = host?.uuidStringOfDisplay(displayID), current != identity {
            return .idle
        }
        return snapshot.verdict(physicalID: displayID,
                                virtualID: virtualDisplayID,
                                framebuffer: framebufferSize)
    }

    /// 处理本屏的探活结论。
    ///
    /// 控制器负责运行子进程、按屏判定，再把属于这块屏的那一份路由过来。
    func handleProbe(_ result: ProbeResult) {
        guard canRepairNow else { return }

        // 刚切过刷新率：WindowServer 还在重排拓扑，这时候的结果不可信
        if let at = lastRateSwitchAt, Date().timeIntervalSince(at) < Self.rateSwitchSettleWindow {
            return
        }

        switch result {
        case .ok:
            if brokeStreak > 0 {
                brokeStreak = 0
                host?.unitDidUpdate(self)
            }
            // 连续一段时间都正常，才把重建计数清零，避免反复抖动的机器被永久判定为「故障」
            if consecutiveRebuilds > 0 {
                consecutiveRebuilds = 0
            }

        case .asleep:
            // 显示器睡着了（合盖 / 显示休眠）。拓扑会短暂「消失」，这不是故障。
            return

        case .idle:
            // 只剩虚拟屏自己：物理屏多半被拔了。但屏幕刚睡的瞬间也会短暂只剩一块，
            // 所以要求连续两轮确认，再释放虚拟屏。
            brokeStreak += 1
            guard brokeStreak >= 2 else { return }
            brokeStreak = 0
            destroy()
            lastError = nil
            host?.unitDidDetectNoPhysicalDisplay(self)

        case .notHiDPI:
            brokeStreak += 1
            guard brokeStreak >= 2 else {
                host?.unitNeedsQuickRecheck(self, delay: 3)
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
                host?.unitNeedsQuickRecheck(self, delay: 3)
                return
            }
            brokeStreak = 0
            repair()
        }
    }

    // MARK: - 修复

    /// 身份被降级：直接换槽位重建，不要浪费时间在原身份上重试。
    private func repairIdentityDegraded() {
        guard canRepairNow else { return }

        consecutiveRebuilds += 1
        guard consecutiveRebuilds <= Self.maxConsecutiveRebuilds else {
            let message = "连续 \(Self.maxConsecutiveRebuilds) 次换身份都没能恢复 HiDPI，已停止重试。"
                + "请手动切回原生分辨率后再重新启用 HiDPI。"
            lastError = message
            host?.unitDidExhaustRepairBudget(self, message: message)
            return
        }

        Log.info("HiDPI 2K: 检测到身份降级，换槽位重建（第 %d 次）", consecutiveRebuilds)
        rebuildVirtualDisplay(rotateIdentity: true)
    }

    /// 分级修复：先重连镜像，实在不行才重建虚拟屏，且次数有上限。
    ///
    /// 身份槽位只在**反复重建仍失败**时才轮换 —— 每轮换一次系统就多记一个显示器 UUID，
    /// 所以要尽量省着用。
    private func repair() {
        guard canRepairNow else {
            Log.info("HiDPI 2K: 跳过修复（睡眠 / 锁屏 / 唤醒静默期）")
            return
        }

        // 1) 虚拟屏还在，多半只是镜像关系丢了 —— 重连即可，不动身份、不动预算。
        //    唤醒后头几次重连经常打空（WindowServer 还没准备好），所以这里多试几次，
        //    试完还不行才升级到重建。
        if bridge.isActive {
            if mirror(force: true, origin: host?.targetOrigin(for: identity)) {
                softMirrorRetries = 0
                host?.unitDidUpdate(self)
                return
            }

            softMirrorRetries += 1
            if softMirrorRetries <= Self.maxSoftMirrorRetries {
                let delay = Double(softMirrorRetries) * 1.5
                Log.info("HiDPI 2K: 重连镜像失败，%.1f 秒后重试（软重试 %d/%d）",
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
            let message = "自动修复连续失败 \(Self.maxConsecutiveRebuilds) 次，已停止重试。"
                + "请手动切回原生分辨率后再重新启用 HiDPI。"
            lastError = message
            host?.unitDidExhaustRepairBudget(self, message: message)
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
            Log.info("HiDPI 2K: 跳过重建（睡眠 / 锁屏 / 唤醒静默期）")
            return
        }

        Log.info("HiDPI 2K: 重建虚拟屏（第 %d 次，换身份=%@）",
                 consecutiveRebuilds, rotateIdentity ? "是" : "否")

        if rotateIdentity {
            bridge.resetIdentity()
        }
        bridge.destroy()
        do {
            try bridge.create(
                withFramebufferWidth: UInt32(framebufferSize.width),
                height: UInt32(framebufferSize.height),
                refreshRate: preferredRefreshRate
            )
        } catch {
            lastError = (error as NSError).localizedDescription
            host?.unitDidUpdate(self)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self, self.state == .hidpi, self.canRepairNow else { return }
            self.mirror(force: true, origin: self.host?.targetOrigin(for: self.identity))
            self.host?.unitDidUpdate(self)
        }
    }

    // MARK: - 辅助

    /// 清零修复预算，并解除「停手」状态。
    ///
    /// 唤醒、解锁、以及「连续失败后停手又重新开始监听」这三种情况都要调一次 ——
    /// 正常的睡眠唤醒和用户主动重试都不该被算成修复失败。
    func resetRepairBudget() {
        brokeStreak = 0
        consecutiveRebuilds = 0
        softMirrorRetries = 0
        isHalted = false
    }

    /// 修复预算耗尽：本屏停止自动修复，等用户手动重试或下一次唤醒。
    ///
    /// 多屏下只停这一块屏 —— 另一块屏的虚拟屏可能好好的，没必要陪它一起放弃。
    func haltAutoRepair() {
        brokeStreak = 0
        consecutiveRebuilds = 0
        softMirrorRetries = 0
        isHalted = true
    }

    /// 释放虚拟屏。物理屏会自行恢复原生分辨率。
    func destroy() {
        bridge.destroy()
        state = .native
        lastError = nil
        brokeStreak = 0
        consecutiveRebuilds = 0
        softMirrorRetries = 0
        lastRateSwitchAt = nil
    }

    /// 记录这块屏处于 HiDPI。按屏持久化，下次启动只恢复真正的这几块，
    /// 而不是把所有在线屏一起点亮。
    private func markHiDPIEnabled() {
        Preferences.setEnabled(true, for: identity)
        Preferences.hasEverEnabledHiDPI = true
    }
}

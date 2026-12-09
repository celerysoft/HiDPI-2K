import AppKit

/// 菜单项携带的动作参数。
///
/// 每块屏一个子菜单，因此动作必须自带「哪块屏」。identity 是物理屏 UUID 字符串，
/// 菜单每次打开都按当时的 online 列表重建，靠它在控制器里定位单元。
private final class ScreenMenuTarget: NSObject {
    let identity: String
    let state: DisplayState?
    let hz: Double?

    init(identity: String, state: DisplayState? = nil, hz: Double? = nil) {
        self.identity = identity
        self.state = state
        self.hz = hz
    }
}

final class StatusBarController: NSObject, NSMenuDelegate, VirtualDisplayControllerDelegate {

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let controller: VirtualDisplayController
    private let helpWindow = HelpWindowController()

    private let statusRow = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let cleanupItem = NSMenuItem(title: "", action: #selector(runCleanup), keyEquivalent: "")
    private let lockItem = NSMenuItem(title: "", action: #selector(lockColorProfiles), keyEquivalent: "")
    private let unlockItem = NSMenuItem(title: "", action: #selector(unlockColorProfiles), keyEquivalent: "")

    /// 同一块屏的同一类错误只报一次，避免一次拓扑抖动连弹好几个 NSAlert。
    /// 这块屏切回原生（用户主动放弃）时清空对应记录。
    private var reportedFailures: [String: String] = [:]

    init(controller: VirtualDisplayController) {
        self.controller = controller
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        controller.delegate = self

        if let button = statusItem.button {
            button.image = Self.statusImage(active: false)
            button.imagePosition = .imageOnly
        }
        statusItem.menu = menu
        menu.delegate = self
        menu.autoenablesItems = false

        // 先建一次，别让第一次点击落到空菜单上
        let summaries = controller.displaySummaries
        buildMenu(summaries)
        refresh(summaries)
        controller.start()
    }

    // MARK: - 菜单构建

    /// 显示器会插拔，因此每次打开都整体重建 —— 包括每块屏的分辨率 / 刷新率子菜单。
    /// 重建时顺带对齐一次状态行与图标。
    func menuNeedsUpdate(_ menu: NSMenu) {
        let summaries = controller.displaySummaries
        buildMenu(summaries)
        refresh(summaries)
    }

    private func buildMenu(_ summaries: [DisplaySummary]) {
        menu.removeAllItems()
        menu.autoenablesItems = false

        statusRow.isEnabled = false
        menu.addItem(statusRow)
        menu.addItem(.separator())

        let header = NSMenuItem(title: "显示器", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if summaries.isEmpty {
            let empty = NSMenuItem(title: "未检测到显示器", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for summary in summaries {
            let parent = NSMenuItem(title: summary.name, action: nil, keyEquivalent: "")
            parent.submenu = screenSubmenu(for: summary)
            menu.addItem(parent)
        }

        menu.addItem(.separator())

        let enableAll = NSMenuItem(title: "全部启用 HiDPI",
                                   action: #selector(enableAllHiDPI), keyEquivalent: "")
        enableAll.target = self
        // 已全部处于目标状态的整项置灰，避免点了没反应
        enableAll.isEnabled = summaries.contains { $0.state != .hidpi }
        menu.addItem(enableAll)

        let disableAll = NSMenuItem(title: "全部切回原生",
                                    action: #selector(disableAllHiDPI), keyEquivalent: "")
        disableAll.target = self
        disableAll.isEnabled = summaries.contains { $0.state == .hidpi }
        menu.addItem(disableAll)

        menu.addItem(.separator())

        cleanupItem.target = self
        refreshCleanupState()
        menu.addItem(cleanupItem)

        lockItem.target = self
        unlockItem.target = self
        refreshLockState()
        menu.addItem(lockItem)
        menu.addItem(unlockItem)

        menu.addItem(.separator())

        let helpItem = NSMenuItem(title: "使用说明", action: #selector(showHelp), keyEquivalent: "")
        helpItem.target = self
        menu.addItem(helpItem)

        let uninstallItem = NSMenuItem(title: "深度卸载…",
                                       action: #selector(deepUninstall), keyEquivalent: "")
        uninstallItem.target = self
        menu.addItem(uninstallItem)
    }

    /// 单块屏的子菜单：分辨率互斥勾选 + 刷新率互斥勾选。
    private func screenSubmenu(for summary: DisplaySummary) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        for state in [DisplayState.native, .hidpi] {
            let item = NSMenuItem(title: state.label,
                                  action: #selector(selectState(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ScreenMenuTarget(identity: summary.identity, state: state)
            item.state = summary.state == state ? .on : .off
            submenu.addItem(item)
        }

        submenu.addItem(.separator())

        // 虚拟屏在跑时按实测刷新率打勾，否则按待生效的档位打勾
        let activeRate = summary.state == .hidpi && summary.refreshRate > 0
            ? summary.refreshRate
            : summary.preferredRefreshRate

        // 只列这块面板在原生分辨率下真实支持的档位。列出用不了的档位，
        // 用户点下去只会得到一次失败提示，或者更糟 —— 被系统静默降级成 1:1。
        let rates = controller.selectableRefreshRates(for: summary.displayID,
                                                      identity: summary.identity)
        for hz in rates {
            let item = NSMenuItem(title: RefreshRates.label(hz),
                                  action: #selector(selectRefreshRate(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = ScreenMenuTarget(identity: summary.identity, hz: hz)
            item.state = abs(hz - activeRate) < 0.5 ? .on : .off
            // 未启用虚拟屏时仍可点：只记下偏好，启用时生效
            submenu.addItem(item)
        }
        if rates.isEmpty {
            let none = NSMenuItem(title: "没有可用档位", action: nil, keyEquivalent: "")
            none.isEnabled = false
            submenu.addItem(none)
        }

        return submenu
    }

    // MARK: - 状态刷新

    /// 目录扫描只在菜单打开时做，避免每次状态刷新都读磁盘。
    private func refreshCleanupState() {
        let stale = ColorSyncHygiene.staleProfileCount()
        let needs = stale > ColorSyncHygiene.warnThreshold
        cleanupItem.isHidden = !needs
        cleanupItem.isEnabled = needs
        if needs {
            cleanupItem.title = "清理 \(stale) 个残留色彩描述文件…"
        }
    }

    /// 存在未冻结的 ICC 时才显示这一项。
    ///
    /// 背景：colorsyncd 会周期性重建 `/Library/ColorSync/Profiles/Displays/*.icc`，
    /// 双外接屏下这个过程会持续唤醒 colorsync.useragent 占满一个核。
    /// 把文件设为 uchg 是唯一在本机止住这个循环的办法。
    private func refreshLockState() {
        let unlocked = ColorSyncHygiene.unlockedProfileCount()
        lockItem.isHidden = unlocked == 0
        lockItem.isEnabled = unlocked > 0
        if unlocked > 0 {
            lockItem.title = "锁定 \(unlocked) 个未冻结的色彩描述文件…"
            // 菜单项末尾的问号徽标：点击后有一步原理说明，用户确认之后才弹密码框。
            // 直接弹授权框的话，用户根本不知道自己在授权什么。
            if #available(macOS 14.0, *) {
                lockItem.badge = NSMenuItemBadge(string: "?")
            }
        }

        let locked = ColorSyncHygiene.lockedProfileCount()
        unlockItem.isHidden = locked == 0
        unlockItem.isEnabled = locked > 0
        if locked > 0 {
            unlockItem.title = "解除 \(locked) 个色彩描述文件的冻结…"
        }
    }

    private func refresh() {
        refresh(controller.displaySummaries)
    }

    private func refresh(_ summaries: [DisplaySummary]) {
        let running = summaries.filter { $0.state == .hidpi }

        updateStatusRow(running)

        // 状态栏图标只要任一块屏 HiDPI 生效就带小圆点
        statusItem.button?.image = Self.statusImage(active: !running.isEmpty)
        statusItem.button?.toolTip = running.isEmpty
            ? "HiDPI — 未启用"
            : "HiDPI — \(running.count) 块屏运行中：" + running.map(\.name).joined(separator: " / ")

        clearRecoveredFailures(summaries)
    }

    /// 状态行汇总：块数 + 每块的实测档位
    private func updateStatusRow(_ running: [DisplaySummary]) {
        guard !running.isEmpty else {
            statusRow.title = "虚拟屏幕：未启用"
            return
        }
        let rates = running
            .map { $0.refreshRate > 0 ? $0.refreshRate : $0.preferredRefreshRate }
            .map { String(format: "%.0fHz", $0) }
            .joined(separator: " / ")
        statusRow.title = "虚拟屏幕：运行中 · \(running.count) 块屏 · \(rates)"
    }

    /// 用户把某块屏切回原生后，这块屏以后再有故障可以重新弹提示。
    private func clearRecoveredFailures(_ summaries: [DisplaySummary]) {
        for summary in summaries where summary.state == .native {
            reportedFailures.removeValue(forKey: summary.identity)
        }
    }

    // MARK: - 动作

    @objc private func selectState(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? ScreenMenuTarget,
              let state = target.state else { return }
        controller.apply(state, to: target.identity)
        refresh()
    }

    @objc private func selectRefreshRate(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? ScreenMenuTarget,
              let hz = target.hz else { return }
        let ok = controller.setRefreshRate(hz, for: target.identity)
        refresh()
        guard !ok else { return }
        alert(title: "无法切换到 \(Int(hz)) Hz",
              message: "系统没有为这块屏幕的虚拟屏提供这一档刷新率。",
              style: .warning)
    }

    @objc private func enableAllHiDPI() {
        controller.applyToAll(.hidpi)
        refresh()
    }

    @objc private func disableAllHiDPI() {
        controller.applyToAll(.native)
        refresh()
    }

    @objc private func runCleanup() {
        cleanupItem.isEnabled = false
        cleanupItem.title = "正在清理…"

        ColorSyncHygiene.prune { [weak self] remaining, error in
            guard let self else { return }
            self.refreshCleanupState()

            if let error {
                self.alert(title: "清理失败", message: error, style: .warning)
            } else {
                self.alert(title: "已清理残留色彩描述文件",
                           message: remaining == 0
                                ? "全部清理完成，ColorSync 服务已重启。"
                                : "还剩 \(remaining) 个，可以再点一次。",
                           style: .informational)
            }
        }
    }

    /// 锁定全部 ICC 描述文件。需要管理员授权（NSAppleScript 的
    /// `with administrator privileges` 会弹系统密码框）。
    @objc private func lockColorProfiles() {
        // 先讲原理，再要密码。用户点「继续锁定」才进入授权步骤。
        guard confirmLock() else { return }

        lockItem.isEnabled = false
        lockItem.title = "正在申请管理员授权…"

        ColorSyncHygiene.lockAll { [weak self] remaining, error in
            guard let self else { return }
            self.refreshLockState()

            if let error {
                self.alert(title: "锁定色彩描述文件失败", message: error, style: .warning)
            } else if remaining == 0 {
                self.alert(
                    title: "色彩描述文件已全部锁定",
                    message: """
                    系统将无法再写入这些文件，ColorSync 服务已重启。

                    锁定会阻止之后的一切写入，包括系统重建描述文件与硬件校色产生的更新。
                    做硬件校色前需要先手动解锁：
                    sudo chflags nouchg /Library/ColorSync/Profiles/Displays/*.icc
                    """,
                    style: .informational
                )
            } else {
                self.alert(title: "部分文件未锁定",
                           message: "仍有 \(remaining) 个描述文件未冻结，可以再点一次。",
                           style: .warning)
            }
        }
    }

    /// 锁定的原理与代价。放在密码框之前，用户得先知道自己在授权什么。
    private func confirmLock() -> Bool {
        let alert = NSAlert()
        alert.messageText = "锁定色彩描述文件"
        alert.informativeText = """
        系统每 5 秒重建一次这些色彩描述文件。重建产物每次都不同（内部带创建时间戳），
        写盘又会通过 fsevents 唤醒 colorsync.useragent，双外接屏下两者合计占满约一个核心，
        表现为整机变慢、活动监视器与系统设置卡死。

        把文件设为 uchg（不可变）后，系统重建时无法写入，唤醒链随之断开。
        节拍本身仍在，但每次的开销接近 0。

        代价：之后一切写入都会被拒绝，包括硬件校色产生的更新。做校色前需要先解除冻结。
        该标记存在文件 inode 上，重启后仍然有效。

        继续将对 /Library/ColorSync/Profiles/Displays 下的 *.icc 设置 uchg，并重启 ColorSync 服务，
        需要输入管理员密码。
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "继续锁定")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// 解除冻结。校色、或想把系统恢复成默认行为时用。
    @objc private func unlockColorProfiles() {
        let alert = NSAlert()
        alert.messageText = "解除色彩描述文件的冻结？"
        alert.informativeText = """
        解除 uchg 标记后，系统会重新开始周期性重建色彩描述文件。
        双外接屏下 colorsyncd 与 colorsync.useragent 可能重新占满约一个核心。

        需要输入管理员密码。
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "解除冻结")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        unlockItem.isEnabled = false
        unlockItem.title = "正在申请管理员授权…"

        ColorSyncHygiene.unlockAll { [weak self] remaining, error in
            guard let self else { return }
            self.refreshLockState()

            if let error {
                self.alert(title: "解除冻结失败", message: error, style: .warning)
            } else if remaining == 0 {
                self.alert(title: "已解除冻结",
                           message: "全部色彩描述文件已恢复可写，ColorSync 服务已重启。",
                           style: .informational)
            } else {
                self.alert(title: "部分文件仍未解锁",
                           message: "仍有 \(remaining) 个描述文件处于冻结状态，可以再点一次。",
                           style: .warning)
            }
        }
    }

    @objc private func showHelp() {
        helpWindow.show()
    }

    @objc private func deepUninstall() {
        let alert = NSAlert()
        alert.messageText = "深度卸载 HiDPI？"
        alert.informativeText = """
        将会：
        • 关闭虚拟屏幕，显示器立刻恢复原生分辨率
        • 移除登录项和偏好设置
        • 删除本 App 本体与日志
        • 解除色彩描述文件的冻结并清理遗留文件（需要管理员密码）

        系统显示文件、SIP、密封卷都没有被改动过。
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "深度卸载")
        alert.addButton(withTitle: "取消")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Uninstaller.performAndQuit(controller: controller)
    }

    private func alert(title: String, message: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = style
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - VirtualDisplayControllerDelegate

    func displayControllerDidUpdate(_ controller: VirtualDisplayController) {
        refresh()
    }

    func displayController(_ controller: VirtualDisplayController,
                           didFailWith message: String,
                           identity: String?) {
        // 同一块屏的同一类错误只弹一次：修复流程会连续失败三次，
        // 每次都弹窗会把用户挡在别的事情外面。
        let key = identity ?? "-"
        guard reportedFailures[key] != message else { return }
        reportedFailures[key] = message

        alert(title: "无法启用 HiDPI", message: message, style: .warning)
    }

    // MARK: - 状态栏图标

    /// 显示器轮廓 + 启用时右下角一个小圆点（模板图，跟随系统深浅色）
    static func statusImage(active: Bool) -> NSImage {
        let canvas = NSSize(width: 19, height: 16)
        let image = NSImage(size: canvas)

        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        let base = NSImage(systemSymbolName: "display", accessibilityDescription: "HiDPI")?
            .withSymbolConfiguration(config)

        image.lockFocus()
        base?.draw(in: NSRect(x: 0, y: 0, width: 19, height: 16))
        if active {
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: 13, y: 0, width: 5.5, height: 5.5)).fill()
        }
        image.unlockFocus()
        image.isTemplate = true
        return image
    }
}

import AppKit

final class StatusBarController: NSObject, NSMenuDelegate, VirtualDisplayControllerDelegate {

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let controller: VirtualDisplayController
    private let helpWindow = HelpWindowController()

    private let nativeItem = NSMenuItem(title: DisplayState.native.label,
                                        action: #selector(selectNative), keyEquivalent: "")
    private let hidpiItem = NSMenuItem(title: DisplayState.hidpi.label,
                                       action: #selector(selectHiDPI), keyEquivalent: "")
    private let statusItemRow = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let cleanupItem = NSMenuItem(title: "", action: #selector(runCleanup), keyEquivalent: "")

    private let refreshHeader = NSMenuItem(title: "刷新率", action: nil, keyEquivalent: "")
    /// 刷新率档位项，建好后复用（菜单开关时只改选中态）
    private var refreshItems: [(hz: Double, item: NSMenuItem)] = []

    init(controller: VirtualDisplayController) {
        self.controller = controller
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        controller.delegate = self
        buildMenu()

        if let button = statusItem.button {
            button.image = Self.statusImage(active: false)
            button.imagePosition = .imageOnly
        }
        statusItem.menu = menu
        menu.delegate = self

        refresh()
        controller.start()
    }

    // MARK: - 菜单构建

    private func buildMenu() {
        menu.autoenablesItems = false

        nativeItem.target = self
        hidpiItem.target = self

        let resolutionHeader = NSMenuItem(title: "分辨率", action: nil, keyEquivalent: "")
        resolutionHeader.isEnabled = false
        menu.addItem(resolutionHeader)
        menu.addItem(nativeItem)
        menu.addItem(hidpiItem)

        menu.addItem(.separator())

        // 刷新率：放在分辨率下面、状态行上面
        refreshHeader.isEnabled = false
        menu.addItem(refreshHeader)
        for hz in RefreshRates.selectable {
            let item = NSMenuItem(title: "\(Int(hz)) Hz",
                                  action: #selector(selectRefreshRate(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: hz)
            refreshItems.append((hz, item))
            menu.addItem(item)
        }

        menu.addItem(.separator())

        statusItemRow.isEnabled = false
        menu.addItem(statusItemRow)

        // 只在检测到 ColorSync 残留文件时出现
        cleanupItem.target = self
        cleanupItem.isHidden = true
        menu.addItem(cleanupItem)

        menu.addItem(.separator())

        let helpItem = NSMenuItem(title: "使用说明", action: #selector(showHelp), keyEquivalent: "")
        helpItem.target = self
        menu.addItem(helpItem)

        let uninstallItem = NSMenuItem(title: "深度卸载…", action: #selector(deepUninstall), keyEquivalent: "")
        uninstallItem.target = self
        menu.addItem(uninstallItem)
    }

    // MARK: - 状态刷新

    func menuWillOpen(_ menu: NSMenu) {
        refresh()
        refreshCleanupState()
    }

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

    private func refresh() {
        let isHiDPI = controller.state == .hidpi

        nativeItem.state = isHiDPI ? .off : .on
        hidpiItem.state = isHiDPI ? .on : .off

        // 状态行：跑起来时显示实测刷新率，否则显示待生效的档位
        if isHiDPI {
            let actual = controller.refreshRate
            let wanted = controller.preferredRefreshRate
            if actual > 0 && abs(actual - wanted) > 0.5 {
                statusItemRow.title = String(format: "虚拟屏幕：运行中 · %.0fHz（目标 %.0fHz）", actual, wanted)
            } else if actual > 0 {
                statusItemRow.title = String(format: "虚拟屏幕：运行中 · %.0fHz", actual)
            } else {
                // 读不到实测值时不要留空，直接报目标档位
                statusItemRow.title = String(format: "虚拟屏幕：运行中 · %.0fHz", wanted)
            }
        } else {
            statusItemRow.title = String(format: "虚拟屏幕：未启用 · 启用后 %.0fHz", controller.preferredRefreshRate)
        }

        nativeItem.isEnabled = isHiDPI
        hidpiItem.isEnabled = !isHiDPI

        refreshHeader.isHidden = false
        let activeRate = isHiDPI ? controller.refreshRate : controller.preferredRefreshRate
        for (hz, item) in refreshItems {
            item.state = abs(hz - activeRate) < 0.5 ? .on : .off
            // 没启用虚拟屏时档位仍可点（只是记下偏好，下次启用生效）
            item.isEnabled = true
        }

        statusItem.button?.image = Self.statusImage(active: isHiDPI)
        statusItem.button?.toolTip = isHiDPI
            ? String(format: "HiDPI — %@ · %.0fHz", controller.state.label, controller.refreshRate)
            : "HiDPI — 当前 \(controller.state.label)"
    }

    // MARK: - 动作

    @objc private func selectNative() {
        controller.apply(.native)
        refresh()
    }

    @objc private func selectRefreshRate(_ sender: NSMenuItem) {
        guard let hz = sender.representedObject as? NSNumber else { return }
        let ok = controller.setRefreshRate(hz.doubleValue)
        refresh()
        if !ok, controller.state == .hidpi {
            let alert = NSAlert()
            alert.messageText = "无法切换到 \(hz.intValue) Hz"
            alert.informativeText = "系统没有为当前虚拟屏提供这一档刷新率。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "好")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    @objc private func selectHiDPI() {
        controller.apply(.hidpi)
        refresh()
    }

    @objc private func runCleanup() {
        cleanupItem.isEnabled = false
        cleanupItem.title = "正在清理…"

        ColorSyncHygiene.prune { [weak self] remaining, error in
            guard let self else { return }
            self.refreshCleanupState()

            let alert = NSAlert()
            if let error {
                alert.messageText = "清理失败"
                alert.informativeText = error
                alert.alertStyle = .warning
            } else {
                alert.messageText = "已清理残留色彩描述文件"
                alert.informativeText = remaining == 0
                    ? "全部清理完成，ColorSync 服务已重启。"
                    : "还剩 \(remaining) 个，可以再点一次。"
            }
            alert.addButton(withTitle: "好")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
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
        • 关闭虚拟屏幕，显示器立刻恢复 2560 × 1440
        • 移除登录项和偏好设置
        • 删除本 App 本体与日志
        • 清理遗留的色彩描述文件（需要管理员密码）

        系统显示文件、SIP、密封卷都没有被改动过。
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "深度卸载")
        alert.addButton(withTitle: "取消")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Uninstaller.performAndQuit(controller: controller)
    }

    // MARK: - VirtualDisplayControllerDelegate

    func displayControllerDidUpdate(_ controller: VirtualDisplayController) {
        refresh()
    }

    func displayController(_ controller: VirtualDisplayController, didFailWith message: String) {
        let alert = NSAlert()
        alert.messageText = "无法启用 HiDPI"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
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

import AppKit

/// 菜单项携带的动作参数。
///
/// 每块屏一个子菜单，因此动作必须自带「哪块屏」。identity 是物理屏 UUID 字符串，
/// 菜单每次打开都按当时的 online 列表重建，靠它在控制器里定位单元。
private final class ScreenMenuTarget: NSObject {
    let identity: String
    let state: DisplayState?
    let hz: Double?
    /// 原生档位的逻辑尺寸
    let nativeSize: (width: Int, height: Int)?

    init(identity: String,
         state: DisplayState? = nil,
         hz: Double? = nil,
         nativeSize: (width: Int, height: Int)? = nil) {
        self.identity = identity
        self.state = state
        self.hz = hz
        self.nativeSize = nativeSize
    }
}

final class StatusBarController: NSObject, NSMenuDelegate, VirtualDisplayControllerDelegate {

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let controller: VirtualDisplayController
    private let helpWindow = HelpWindowController()

    private let cleanupItem = NSMenuItem(title: "", action: #selector(runCleanup), keyEquivalent: "")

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

        // 菜单顶部不再放总概述行：屏名下面那行已经写清了每块屏的路径与尺寸，
        // 再放一句「N 块屏 · HiDPI 已启用」只是重复，且「已启用」读起来别扭。
        menu.addItem(Self.sectionHeader("显示器"))

        if summaries.isEmpty {
            let empty = NSMenuItem(title: "未检测到显示器", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        for summary in summaries {
            let parent = NSMenuItem(title: summary.name, action: nil, keyEquivalent: "")
            // 屏名与说明分两行：说明行跟着它所属的屏，不塞进第一行总概述。
            parent.attributedTitle = Self.displayTitle(
                name: summary.name,
                detail: StatusRowText.screenLine(statusScreens([summary])[0])
            )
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

        // 「原始分辨率」指显示器自己的像素分辨率，与「系统 HiDPI」是两回事。
        // 菜单项不能写「切回原生」——那会和「原生 HiDPI」混成同一个词。
        let disableAll = NSMenuItem(title: "全部恢复原始分辨率",
                                    action: #selector(disableAllHiDPI), keyEquivalent: "")
        disableAll.target = self
        disableAll.isEnabled = summaries.contains { $0.state == .hidpi }
        menu.addItem(disableAll)

        menu.addItem(.separator())

        cleanupItem.target = self
        refreshCleanupState()
        menu.addItem(cleanupItem)

        menu.addItem(.separator())

        let helpItem = NSMenuItem(title: "使用说明", action: #selector(showHelp), keyEquivalent: "")
        helpItem.target = self
        menu.addItem(helpItem)

        let uninstallItem = NSMenuItem(title: "深度卸载…",
                                       action: #selector(deepUninstall), keyEquivalent: "")
        uninstallItem.target = self
        menu.addItem(uninstallItem)
    }

    /// 单块屏的子菜单。
    ///
    /// 结构：「分辨率」标题 + 各档分辨率 → 分割线 → 「刷新率」标题 + 各档刷新率。
    /// 当前走哪条路径、用的是哪个尺寸、多少 Hz，都写在屏名下面那行说明里
    /// （见 `displayTitle(name:detail:)`），这里不再重复。
    ///
    /// 菜单只表达「界面要多大」，不表达「用哪条路径」：系统档位可用时优先用它，
    /// 不可用时才建虚拟屏。
    private func screenSubmenu(for summary: DisplaySummary) -> NSMenu {
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        // 分辨率与刷新率是两类信息，各自带段落标题，中间用分割线隔开。
        submenu.addItem(Self.sectionHeader("分辨率"))

        var sizeRows: [MenuRow] = []

        // 系统档位优先列出。没有系统档位时退回原来的两项式菜单，
        // 保留虚拟屏路径 —— 那是没有原生能力的面板唯一的选择。
        if let native = summary.native, native.isNativeAvailable, let nativeSize = native.nativeSize {
            sizeRows.append(MenuRow(leading: "\(nativeSize.width) × \(nativeSize.height)",
                                    trailing: "原始分辨率",
                                    showsDivider: true,
                                    action: #selector(selectState(_:)),
                                    object: ScreenMenuTarget(identity: summary.identity, state: .native),
                                    isOn: !native.isHiDPIActive))

            for mode in native.modes {
                let percent = mode.scalePercent(nativeWidth: nativeSize.width)
                let isCurrent = native.isHiDPIActive
                    && native.currentWidth == mode.width
                    && native.currentHeight == mode.height
                sizeRows.append(MenuRow(leading: "\(mode.width) × \(mode.height)",
                                        trailing: "HiDPI 放大 \(percent)%",
                                        showsDivider: true,
                                        action: #selector(selectNativeMode(_:)),
                                        object: ScreenMenuTarget(identity: summary.identity,
                                                                 nativeSize: (mode.width, mode.height)),
                                        isOn: isCurrent))
            }
        } else {
            // 两项式菜单没有数值列可比，只排一列文字。
            for state in [DisplayState.native, .hidpi] {
                sizeRows.append(MenuRow(leading: state.label,
                                        trailing: "",
                                        showsDivider: false,
                                        action: #selector(selectState(_:)),
                                        object: ScreenMenuTarget(identity: summary.identity, state: state),
                                        isOn: summary.state == state))
            }
        }

        for row in sizeRows {
            submenu.addItem(makeItem(from: row, tabStops: Self.dividerStops(for: sizeRows)))
        }

        submenu.addItem(.separator())
        submenu.addItem(Self.sectionHeader("刷新率"))

        // 虚拟屏在跑时按实测刷新率打勾，否则按待生效的档位打勾
        let activeRate = summary.state == .hidpi && summary.refreshRate > 0
            ? summary.refreshRate
            : summary.preferredRefreshRate

        // 只列这块面板在原生分辨率下真实支持的档位。列出用不了的档位，
        // 用户点下去只会得到一次失败提示，或者更糟 —— 被系统静默降级成 1:1。
        let rates = controller.selectableRefreshRates(for: summary.displayID,
                                                      identity: summary.identity)
        var rateRows: [MenuRow] = []
        for hz in rates {
            rateRows.append(MenuRow(leading: String(format: "%.0f", hz),
                                    trailing: "Hz",
                                    showsDivider: false,
                                    action: #selector(selectRefreshRate(_:)),
                                    object: ScreenMenuTarget(identity: summary.identity, hz: hz),
                                    isOn: abs(hz - activeRate) < 0.5))
        }

        if rateRows.isEmpty {
            let none = NSMenuItem(title: "没有可用档位", action: nil, keyEquivalent: "")
            none.isEnabled = false
            submenu.addItem(none)
        } else {
            for row in rateRows {
                submenu.addItem(makeItem(from: row, tabStops: Self.plainStops(for: rateRows)))
            }
        }

        return submenu
    }

    /// 子菜单里的一行：数值列 + 说明列。
    private struct MenuRow {
        let leading: String
        let trailing: String
        /// 两列之间是否插一个「·」。
        let showsDivider: Bool
        let action: Selector?
        let object: Any?
        let isOn: Bool
    }

    private func makeItem(from row: MenuRow, tabStops: [CGFloat]) -> NSMenuItem {
        let item = NSMenuItem(title: row.leading, action: row.action, keyEquivalent: "")
        item.target = row.action == nil ? nil : self
        item.representedObject = row.object
        item.state = row.isOn ? .on : .off
        if !row.trailing.isEmpty, !tabStops.isEmpty {
            item.attributedTitle = Self.alignedTitle(leading: row.leading,
                                                     trailing: row.trailing,
                                                     showsDivider: row.showsDivider,
                                                     tabStops: tabStops)
        }
        return item
    }

    /// 段落标题：「显示器」「分辨率」「刷新率」共用一种样式，不可点击。
    ///
    /// 字号取菜单默认值，与小字号的说明行区分开；不显式设置前景色，
    /// 由 `isEnabled = false` 交给 AppKit 置灰 —— 写字面色会让它在浅色与深色
    /// 主题下与系统自带的禁用项颜色不一致。
    private static func sectionHeader(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.menuFont(ofSize: 0),
        ])
        return item
    }

    private static var metricsAttributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.menuFont(ofSize: 0)]
    }

    /// 数值列与「·」之间的间隙。凭视觉调平，不做精确计算。
    ///
    /// 「·」的字形墨迹大约只有其步进宽度的 60%：`size(withAttributes:)` 报 6.2pt，
    /// 屏幕上看得见的点落在正中间，两侧各留约 1.2pt 的空白。所以「·」右侧的
    /// 视觉间距总是比数值那侧大，取值时要再减一截才看起来对称。
    private static let dotGap: CGFloat = 3

    /// 说明文字相对「·」的额外偏移。
    ///
    /// 必须是正数：`NSTextTab` 的落点要求严格递增，取负值会让第二个制表位小于
    /// 第一个，系统转而把文字推到下一个默认制表位（实测跳到 90pt 之外）。
    /// 实测 2pt 时两侧视觉间距约为 6.5pt 与 5pt，已经接近等宽。
    private static let labelGap: CGFloat = 2

    /// 两列之间只差一个空格的段（刷新率）：`[说明文字的位置]`。
    private static let plainGap: CGFloat = 6

    /// 带「·」的两列制表位：`[「·」的位置, 说明文字的位置]`。
    ///
    /// 「·」紧贴最宽的那个数值，作为整个数值列的右边界锚点；说明文字再从「·」
    /// 后面另起一列。两段间隙各自独立，才能让「·」左右看起来一样宽。
    /// 宽度全部用菜单字体实测，不写死像素值 —— 字号随系统偏好变化。
    private static func dividerStops(for rows: [MenuRow]) -> [CGFloat] {
        let widths = rows.filter { !$0.trailing.isEmpty && $0.showsDivider }
            .map { ($0.leading as NSString).size(withAttributes: metricsAttributes).width }
        guard let widest = widths.max() else { return [] }
        let dot = ("·" as NSString).size(withAttributes: metricsAttributes).width
        let anchor = ceil(widest) + dotGap
        return [anchor, anchor + dot + labelGap]
    }

    /// 不带「·」的两列制表位，用于刷新率段（数值 + `Hz`）。
    private static func plainStops(for rows: [MenuRow]) -> [CGFloat] {
        let widths = rows.filter { !$0.trailing.isEmpty && !$0.showsDivider }
            .map { ($0.leading as NSString).size(withAttributes: metricsAttributes).width }
        guard let widest = widths.max() else { return [] }
        return [ceil(widest) + plainGap]
    }

    /// 数值列 + 制表位 + 说明列。数值保持左对齐，只有说明列的起点统一。
    ///
    /// 不设置前景色：菜单项置灰时由 AppKit 决定颜色，写死会让禁用项看不出禁用。
    private static func alignedTitle(leading: String,
                                     trailing: String,
                                     showsDivider: Bool,
                                     tabStops: [CGFloat]) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = tabStops.map { NSTextTab(textAlignment: .left, location: $0) }
        paragraph.defaultTabInterval = tabStops.last ?? 0
        let text = showsDivider
            ? leading + "\t·\t" + trailing
            : leading + "\t" + trailing
        return NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.menuFont(ofSize: 0),
                .paragraphStyle: paragraph,
            ]
        )
    }

    /// 屏名 + 说明行的两行标题。
    ///
    /// 说明行用小一号的次要色，视觉上从属于屏名。菜单项高度由 AppKit 按标题高度
    /// 计算，两行标题会把这一项撑成两行高，不需要自定义视图。
    static func displayTitle(name: String, detail: String) -> NSAttributedString {
        let title = NSMutableAttributedString(
            string: name,
            attributes: [.font: NSFont.menuFont(ofSize: 0),
                         .foregroundColor: NSColor.labelColor]
        )
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = -1
        title.append(NSAttributedString(
            string: "\n" + detail,
            attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        ))
        return title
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

    private func refresh() {
        refresh(controller.displaySummaries)
    }

    private func refresh(_ summaries: [DisplaySummary]) {
        let running = summaries.filter { $0.state == .hidpi }

        // 状态栏图标只要任一块屏 HiDPI 生效就带小圆点
        statusItem.button?.image = Self.statusImage(active: !running.isEmpty)
        statusItem.button?.toolTip = "HiDPI 2K — " + StatusRowText.tooltip(screens: statusScreens(summaries))

        clearRecoveredFailures(summaries)
    }

    /// 把菜单摘要映射成文案需要的路径与尺寸。
    ///
    /// 「系统 HiDPI」优先：一块屏若跑着系统档位，它就是系统设置，
    /// 即使偏好里还留着虚拟屏的记录也以屏幕实况为准。
    private func statusScreens(_ summaries: [DisplaySummary]) -> [StatusRowText.Screen] {
        summaries.map { summary in
            if let native = summary.native, native.isHiDPIActive {
                return StatusRowText.Screen(
                    name: summary.name,
                    path: .systemHiDPI,
                    width: native.currentWidth,
                    height: native.currentHeight,
                    hz: Double(native.currentRefreshRate)
                )
            }
            if summary.state == .hidpi {
                let hz = summary.refreshRate > 0 ? summary.refreshRate : summary.preferredRefreshRate
                let mode = CGDisplayCopyDisplayMode(summary.displayID)
                return StatusRowText.Screen(
                    name: summary.name,
                    path: .virtualDisplay,
                    width: mode?.width ?? 1920,
                    height: mode?.height ?? 1080,
                    hz: hz
                )
            }
            // 原始分辨率：逻辑尺寸就是面板尺寸，刷新率取当前面板值
            let mode = CGDisplayCopyDisplayMode(summary.displayID)
            return StatusRowText.Screen(
                name: summary.name,
                path: .original,
                width: mode?.width ?? 0,
                height: mode?.height ?? 0,
                hz: mode?.refreshRate ?? 0
            )
        }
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

    @objc private func selectNativeMode(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? ScreenMenuTarget,
              let size = target.nativeSize else { return }
        controller.applyNativeMode(width: size.width, height: size.height, to: target.identity)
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

    @objc private func showHelp() {
        helpWindow.show()
    }

    @objc private func deepUninstall() {
        let alert = NSAlert()
        alert.messageText = "深度卸载 HiDPI 2K？"
        alert.informativeText = """
        将会：
        • 关闭虚拟屏幕
        • 移除登录项和偏好设置
        • 删除本 App 本体与日志
        • 清理旧版本遗留的色彩描述文件（旧版本冻结过的话先解除冻结，需要管理员密码）

        系统显示文件、SIP、密封卷都没有被改动过。
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "深度卸载")
        alert.addButton(withTitle: "取消")

        // 系统原生档位是系统设置，删掉 App 也不会改回来。默认勾上，
        // 卸载才真的回到安装前状态；不勾则保留当前 HiDPI，供以后重装继续用。
        let restore = NSButton(checkboxWithTitle: "卸载后恢复原始分辨率",
                               target: nil, action: nil)
        restore.state = .on
        restore.toolTip = "系统原生 HiDPI 档位是系统设置。不勾选时，删掉 App 后屏幕会继续停在当前 HiDPI 档位。"
        restore.sizeToFit()
        var frame = restore.frame
        frame.size.width = max(frame.width, 280)
        restore.frame = frame
        alert.accessoryView = restore

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Uninstaller.performAndQuit(controller: controller,
                                   restoreOriginalResolution: restore.state == .on)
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

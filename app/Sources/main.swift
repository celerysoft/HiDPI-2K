import AppKit

// --check：探活子进程入口。必须在 AppKit 初始化之前处理。
// 本进程的 CoreGraphics 连接在别人改过显示配置后会读到过期状态，
// 所以主进程靠这个短命子进程来判断真实拓扑。
if CommandLine.arguments.contains("--check") {
    exit(Probe.checkAndExit())
}

// --native：打印菜单拿到的原生档位数据。只读，供核对与排查。
if CommandLine.arguments.contains("--native") {
    exit(NativeHiDPI.reportAndExit())
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()

import AppKit
import WebKit

/// 使用说明窗口：本地 HTML + WKWebView
final class HelpWindowController: NSWindowController, WKNavigationDelegate {

    private var webView: WKWebView!

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "HiDPI 2K 使用说明"
        window.center()
        window.setFrameAutosaveName("HiDPIHelpWindow")
        self.init(window: window)

        let config = WKWebViewConfiguration()
        webView = WKWebView(frame: window.contentView!.bounds, configuration: config)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        // 跟着系统外观走
        webView.underPageBackgroundColor = .clear
        window.contentView?.addSubview(webView)

        loadHelp()
    }

    private func loadHelp() {
        // 优先读取 bundle 里的 help.html，开发时回退到源码目录
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "help", withExtension: "html"),
            Bundle.main.resourceURL?.appendingPathComponent("help.html"),
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Resources/help.html")
        ]

        for case let url? in candidates where FileManager.default.fileExists(atPath: url.path) {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            return
        }

        webView.loadHTMLString(
            "<html><body style='font-family:-apple-system;padding:40px'>找不到说明文件。</body></html>",
            baseURL: nil
        )
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

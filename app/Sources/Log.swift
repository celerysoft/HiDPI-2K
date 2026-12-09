import Foundation

/// 轻量文件日志。
///
/// 为什么要自己写：本 App 的 `NSLog` 只落在 stderr（由 launchd 启动时直接丢弃），
/// 统一日志里查不到，出问题基本没法事后复盘。这里补一份
/// `~/Library/Logs/HiDPI 2K.log`，超过 256KB 自动轮转成 `.old`。
enum Log {
    /// 改名前的日志文件名，`LegacyCleanup` 用它清掉旧文件。
    static let previousFileName = "HiDPI.log"

    static let fileName = "HiDPI 2K.log"

    private static let path: String = {
        let dir = ("~/Library/Logs" as NSString).expandingTildeInPath
        return (dir as NSString).appendingPathComponent(fileName)
    }()

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static let lock = NSLock()

    static func info(_ format: String, _ args: CVarArg...) {
        // 没有参数时不做格式化：插值字符串里可能带 %，交给 format 会出事
        let message = args.isEmpty ? format : String(format: format, arguments: args)
        NSLog("%@", message)
        append(message)
    }

    private static func append(_ message: String) {
        lock.lock()
        defer { lock.unlock() }

        rotateIfNeeded()
        let line = "[\(formatter.string(from: Date()))] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    private static func rotateIfNeeded() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard size > 256 * 1024 else { return }
        let old = path + ".old"
        try? FileManager.default.removeItem(atPath: old)
        try? FileManager.default.moveItem(atPath: path, toPath: old)
    }
}

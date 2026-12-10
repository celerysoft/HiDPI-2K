// tools/native-hidpi-probe.swift
//
// 只读能力探测：报告每块在线显示器的 HiDPI 档位，并给出「是否需要虚拟屏」的判断。
//
// 不创建虚拟屏，不切换模式，不写任何文件。读取路径与候选方案一致：
// SkyLight 的 CGSGetNumberOfDisplayModes 与 CGSGetDisplayModeDescriptionOfLength，
// 因为公开 API CGDisplayCopyAllDisplayModes 不列出 HiDPI 模式（见 AGENTS.md「候选方案」）。
//
// 运行：
//   swift tools/native-hidpi-probe.swift          # 摘要与判断
//   swift tools/native-hidpi-probe.swift --all    # 追加全部安全模式明细

import AppKit
import CoreGraphics
import Darwin

// MARK: - SkyLight

private typealias GetCurrentModeFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
private typealias GetModeCountFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
private typealias GetModeDescFn = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutableRawPointer, Int32) -> CGError

private let recordLength = 0xD4

/// 模式记录的偏移是实测布局，不是文档化的结构。读取后必须校验，反常时整条丢弃。
private enum Offset {
    static let modeNumber = 0x00
    static let flags = 0x04
    static let width = 0x08
    static let height = 0x0C
    static let depth = 0x10
    static let refreshRate = 0x24
    static let ioFlags = 0xC0
    static let pixelsWide = 0xC8
    static let pixelsHigh = 0xCC
    static let scale = 0xD0
}

private struct Mode {
    let number: Int32
    let width: Int
    let height: Int
    let pixelsWide: Int
    let pixelsHigh: Int
    let refreshRate: Int
    let depth: Int
    let flags: UInt32
    let ioFlags: UInt32

    /// 系统同时标记可用与安全的模式。判定式与实测一致。
    var isSafe: Bool { (ioFlags & 0x02) != 0 && (flags & 0x01) != 0 }
    var isHiDPI: Bool { pixelsWide > width }
    /// 面板原生尺寸的候选标记。
    var isNativePanel: Bool { (ioFlags & 0x0200_0000) != 0 && !isHiDPI }
    var aspect: Double { height > 0 ? Double(width) / Double(height) : 0 }
}

private final class SkyLight {
    static let shared = SkyLight()

    private let getCurrentMode: GetCurrentModeFn?
    private let getModeCount: GetModeCountFn?
    private let getModeDesc: GetModeDescFn?

    private init() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else {
            getCurrentMode = nil
            getModeCount = nil
            getModeDesc = nil
            return
        }
        getCurrentMode = dlsym(handle, "CGSGetCurrentDisplayMode")
            .map { unsafeBitCast($0, to: GetCurrentModeFn.self) }
        getModeCount = dlsym(handle, "CGSGetNumberOfDisplayModes")
            .map { unsafeBitCast($0, to: GetModeCountFn.self) }
        getModeDesc = dlsym(handle, "CGSGetDisplayModeDescriptionOfLength")
            .map { unsafeBitCast($0, to: GetModeDescFn.self) }
    }

    var isAvailable: Bool { getModeCount != nil && getModeDesc != nil }

    func currentModeNumber(_ id: CGDirectDisplayID) -> Int32? {
        guard let getCurrentMode else { return nil }
        var number: Int32 = -1
        guard getCurrentMode(id, &number) == .success else { return nil }
        return number
    }

    func allModes(_ id: CGDirectDisplayID) -> (modes: [Mode], total: Int32, rejected: Int) {
        guard let getModeCount, let getModeDesc else { return ([], 0, 0) }
        var total: Int32 = 0
        guard getModeCount(id, &total) == .success, total > 0 else { return ([], total, 0) }

        var buffer = [UInt8](repeating: 0, count: recordLength)
        var modes: [Mode] = []
        var rejected = 0
        modes.reserveCapacity(Int(total))

        func read<T>(_ offset: Int, as type: T.Type) -> T {
            buffer.withUnsafeBytes { $0.load(fromByteOffset: offset, as: T.self) }
        }

        for index in 0..<total {
            for byte in 0..<recordLength { buffer[byte] = 0 }
            guard getModeDesc(id, index, &buffer, Int32(recordLength)) == .success else {
                rejected += 1
                continue
            }
            let width = Int(read(Offset.width, as: UInt32.self))
            let height = Int(read(Offset.height, as: UInt32.self))
            // 校验：宽高落在合理区间，否则视为布局变化，丢弃该条。
            guard width >= 320, height >= 200, width <= 16384, height <= 16384 else {
                rejected += 1
                continue
            }
            let pixelsWide = Int(read(Offset.pixelsWide, as: UInt32.self))
            let pixelsHigh = Int(read(Offset.pixelsHigh, as: UInt32.self))
            modes.append(Mode(
                number: Int32(bitPattern: read(Offset.modeNumber, as: UInt32.self)),
                width: width,
                height: height,
                pixelsWide: pixelsWide > 0 ? pixelsWide : width,
                pixelsHigh: pixelsHigh > 0 ? pixelsHigh : height,
                refreshRate: Int(read(Offset.refreshRate, as: UInt32.self)),
                depth: Int(read(Offset.depth, as: UInt32.self)),
                flags: read(Offset.flags, as: UInt32.self),
                ioFlags: read(Offset.ioFlags, as: UInt32.self)
            ))
        }
        return (modes, total, rejected)
    }
}

// MARK: - 报告

private func screenNames() -> [CGDirectDisplayID: String] {
    var names: [CGDirectDisplayID: String] = [:]
    for screen in NSScreen.screens {
        if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            names[id] = screen.localizedName
        }
    }
    return names
}

/// 用在线列表而不是活跃列表：物理屏被镜像占用时不在活跃列表里，而判定能力恰恰要看它。
private func onlineDisplays() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(32, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
}

/// 本应用创建的虚拟屏身份（见 VirtualDisplayBridge.m）。
private let ourVendor: UInt32 = 0x0610

private func report(_ id: CGDirectDisplayID, name: String?, showAll: Bool) {
    let skylight = SkyLight.shared
    let (modes, total, rejected) = skylight.allModes(id)
    let vendor = CGDisplayVendorNumber(id)
    let model = CGDisplayModelNumber(id)
    let serial = CGDisplaySerialNumber(id)
    let current = skylight.currentModeNumber(id)

    print("显示器 \(name ?? "外接显示器 #\(id)")")
    print("  displayID \(id)、vendor \(String(format: "0x%04x", vendor))、model \(String(format: "0x%04x", model))、serial \(serial)")
    print("  内置 \(CGDisplayIsBuiltin(id) != 0 ? "是" : "否")、镜像主屏 \(CGDisplayMirrorsDisplay(id))、当前模式号 \(current.map(String.init) ?? "未知")")
    print("  模式总数 \(total)，解析成功 \(modes.count)，丢弃 \(rejected)")

    guard !modes.isEmpty else {
        print("  无法读取模式表，跳过判定")
        print("")
        return
    }

    let safe = modes.filter { $0.isSafe && $0.refreshRate > 0 }
    let safeHiDPI = safe.filter { $0.isHiDPI }

    // 原生像素尺寸：优先取带原生标记的 1:1 模式，否则取最大的安全 1:1 模式。
    let nativeMode = modes.filter { $0.isNativePanel }.max { $0.width < $1.width }
        ?? safe.filter { !$0.isHiDPI }.max { $0.width < $1.width }
    guard let nativeMode else {
        print("  未找到原生尺寸候选，无法判定")
        print("")
        return
    }
    let nativeWidth = nativeMode.width
    let nativeHeight = nativeMode.height
    let nativeAspect = nativeMode.aspect
    print("  原生尺寸 \(nativeWidth) × \(nativeHeight)")

    // 分数 HiDPI：与面板同宽高比，介于 2 倍与原生之间。只有这一类才能做到「字变大且清晰」。
    let fractional = safeHiDPI.filter {
        abs($0.aspect - nativeAspect) < 0.04 && $0.width * 2 > nativeWidth + 8 && $0.width < nativeWidth - 8
    }
    let unique = Dictionary(grouping: fractional, by: { "\($0.width)x\($0.height)" })
        .values
        .compactMap { $0.max { $0.refreshRate < $1.refreshRate } }
        .sorted { $0.width < $1.width }

    print("  安全 HiDPI 模式 \(safeHiDPI.count) 个，其中分数档 \(unique.count) 个")
    if unique.isEmpty {
        print("  分数档：无（系统只给到整数倍，缩放大字需要虚拟屏）")
    } else {
        for mode in unique {
            print("    看起来像 \(mode.width) × \(mode.height)，帧缓冲 \(mode.pixelsWide) × \(mode.pixelsHigh)，最高 \(mode.refreshRate) Hz")
        }
    }

    // 公开 API 的盲区：同一时刻有多少 HiDPI 模式可见。
    let publicModes = (CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode]) ?? []
    let publicHiDPI = publicModes.filter { $0.pixelWidth > $0.width }.count
    print("  公开 API 报 \(publicModes.count) 个模式，其中 HiDPI \(publicHiDPI) 个")

    // 判定
    let isOurs = vendor == ourVendor
    let mirrorOf = CGDisplayMirrorsDisplay(id)
    if CGDisplayIsBuiltin(id) != 0 {
        print("  判定：内置屏，不在本工具的判定范围内")
    } else if isOurs {
        print("  判定：本应用创建的虚拟屏，跳过（它自己的模式表由创建时的声明决定）")
    } else if mirrorOf != 0 {
        print("  判定：无法判定。该屏正在镜像 displayID \(mirrorOf)，模式表取自虚拟屏")
        print("        退出 HiDPI 2K 后重新运行本工具，才能读到面板原生的档位")
    } else if !unique.isEmpty {
        print("  判定：原生可用，不需要虚拟屏")
    } else if !safeHiDPI.isEmpty {
        print("  判定：需要虚拟屏。系统只提供整数倍 HiDPI，没有介于 1 倍与 2 倍之间的档位")
    } else {
        print("  判定：需要虚拟屏。系统没有提供任何安全 HiDPI 模式")
    }

    if showAll {
        print("  全部安全模式：")
        for mode in safe.sorted(by: { $0.width != $1.width ? $0.width > $1.width : $0.refreshRate > $1.refreshRate }) {
            let kind = mode.isHiDPI ? "HiDPI" : "1:1  "
            print("    #\(mode.number) \(kind) \(mode.width) × \(mode.height) 帧缓冲 \(mode.pixelsWide) × \(mode.pixelsHigh) @\(mode.refreshRate) Hz 深度 \(mode.depth) ioFlags \(String(format: "0x%08x", mode.ioFlags))")
        }
    }
    print("")
}

// MARK: - 入口

let showAll = CommandLine.arguments.contains("--all")

guard SkyLight.shared.isAvailable else {
    FileHandle.standardError.write(Data("SkyLight 符号不可用，无法读取全量模式表。\n".utf8))
    exit(3)
}

let names = screenNames()
let displays = onlineDisplays()
guard !displays.isEmpty else {
    print("没有在线显示器")
    exit(0)
}

// 本应用的虚拟屏排到后面，物理屏优先，方便直接看结论。
let ordered = displays.filter { CGDisplayVendorNumber($0) != ourVendor }
    + displays.filter { CGDisplayVendorNumber($0) == ourVendor }

print("只读探测：不创建虚拟屏，不切换模式，不写文件。")
print("系统 macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
print("")
for id in ordered {
    report(id, name: names[id], showAll: showAll)
}
if displays.contains(where: { CGDisplayVendorNumber($0) == ourVendor }) {
    print("提示：检测到本应用的虚拟屏。物理屏正被镜像时读不到原生档位，判定结果是「无法判定」；退出 HiDPI 2K 后重跑可得到原生结论。")
}

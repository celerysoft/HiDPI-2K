import AppKit
import CoreGraphics

/// 系统原生 HiDPI 档位。
///
/// macOS 会给部分面板直接提供分数 HiDPI 模式：帧缓冲是逻辑尺寸的 2 倍，与虚拟屏方案
/// 效果相同，但不需要建屏、不需要镜像、不产生显示器 UUID 与 ICC，也没有镜像带来的
/// 桌面重排、主屏被抢、孤儿虚拟屏这些问题。有原生档位时永远优先用它。
///
/// 这些模式不出现在 `CGDisplayCopyAllDisplayModes` 里 —— 实测同一时刻该接口对一块
/// 1440p 面板报 36 个模式、HiDPI 为 0，而全量模式表里有 24 个安全 HiDPI 模式。
/// 因此只能通过 SkyLight 的私有符号读取。符号用 `dlopen` 取，缺任何一个就整体降级为
/// 「原生不可用」，退回虚拟屏方案，不崩溃。
enum NativeHiDPI {

    /// 一个可切换的 HiDPI 差位（看起来像的尺寸 + 它支持的刷新率）。
    struct Mode: Equatable {
        let width: Int
        let height: Int
        let backingWidth: Int
        let backingHeight: Int
        let refreshRates: [Int]

        /// 相对面板原生宽度的放大幅度。1920 在 2560 面板上是 133%。
        func scalePercent(nativeWidth: Int) -> Int {
            guard width > 0, nativeWidth > 0 else { return 100 }
            return Int((Double(nativeWidth) / Double(width) * 100).rounded())
        }

        var maxRefreshRate: Int { refreshRates.max() ?? 60 }
    }

    /// 一块屏的原生能力快照。
    struct Capability {
        /// 面板原生像素尺寸，取不到时为 nil。
        let nativeSize: (width: Int, height: Int)?
        /// 分数 HiDPI 档位，从大到小。
        let modes: [Mode]
        /// 当前生效的逻辑尺寸与是否 HiDPI。
        let currentWidth: Int
        let currentHeight: Int
        let currentIsHiDPI: Bool
        let currentRefreshRate: Int

        var isHiDPIActive: Bool { currentIsHiDPI }
        var isNativeAvailable: Bool { !modes.isEmpty }

        /// 当前生效的原生 HiDPI 档位自己支持的刷新率；不在原生 HiDPI 时为空。
        ///
        /// 不能拿面板原生分辨率那一组的上限代替：实测 S2721DGF 的 2560 × 1440 有
        /// 144/120/90/60，而 1920 × 1080 HiDPI 只有 144/120/60。按面板上限列档位会
        /// 给出选了也要降级的选项。
        var currentRefreshRates: [Int] {
            guard currentIsHiDPI else { return [] }
            return modes.first { $0.width == currentWidth && $0.height == currentHeight }?
                .refreshRates ?? []
        }
    }

    // MARK: - SkyLight

    private typealias GetCurrentModeFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
    private typealias GetModeCountFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Int32>) -> CGError
    private typealias GetModeDescFn = @convention(c) (CGDirectDisplayID, Int32, UnsafeMutableRawPointer, Int32) -> CGError
    private typealias ConfigureModeFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Int32) -> CGError

    /// 模式记录的实测布局。系统升级可能变化，因此每条记录都要校验。
    private enum Offset {
        static let modeNumber = 0x00
        static let flags = 0x04
        static let width = 0x08
        static let height = 0x0C
        static let refreshRate = 0x24
        static let ioFlags = 0xC0
        static let pixelsWide = 0xC8
        static let pixelsHigh = 0xCC
    }

    private static let recordLength = 0xD4

    private struct RawMode {
        let number: Int32
        let width: Int
        let height: Int
        let pixelsWide: Int
        let pixelsHigh: Int
        let refreshRate: Int
        let flags: UInt32
        let ioFlags: UInt32

        var isSafe: Bool { (ioFlags & 0x02) != 0 && (flags & 0x01) != 0 }
        var isHiDPI: Bool { pixelsWide > width }
        var isNativePanel: Bool { (ioFlags & 0x0200_0000) != 0 && !isHiDPI }
        var aspect: Double { height > 0 ? Double(width) / Double(height) : 0 }
    }

    private struct API {
        let getCurrentMode: GetCurrentModeFn
        let getModeCount: GetModeCountFn
        let getModeDesc: GetModeDescFn
        let configureMode: ConfigureModeFn
    }

    private static let api: API? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        else { return nil }
        guard let currentMode = dlsym(handle, "CGSGetCurrentDisplayMode"),
              let modeCount = dlsym(handle, "CGSGetNumberOfDisplayModes"),
              let modeDesc = dlsym(handle, "CGSGetDisplayModeDescriptionOfLength"),
              let configure = dlsym(handle, "CGSConfigureDisplayMode")
        else { return nil }
        return API(
            getCurrentMode: unsafeBitCast(currentMode, to: GetCurrentModeFn.self),
            getModeCount: unsafeBitCast(modeCount, to: GetModeCountFn.self),
            getModeDesc: unsafeBitCast(modeDesc, to: GetModeDescFn.self),
            configureMode: unsafeBitCast(configure, to: ConfigureModeFn.self)
        )
    }()

    /// 四个符号是否都在。缺任何一个时本类型的所有查询返回空，调用方退回虚拟屏。
    static var isAvailable: Bool { api != nil }

    // MARK: - 读取

    private static func readModes(_ displayID: CGDirectDisplayID) -> [RawMode] {
        guard let api, displayID != kCGNullDirectDisplay else { return [] }
        var count: Int32 = 0
        guard api.getModeCount(displayID, &count) == .success, count > 0, count < 4096 else { return [] }

        var buffer = [UInt8](repeating: 0, count: recordLength)
        var modes: [RawMode] = []
        modes.reserveCapacity(Int(count))

        func read<T>(_ offset: Int, as type: T.Type) -> T {
            buffer.withUnsafeBytes { $0.load(fromByteOffset: offset, as: T.self) }
        }

        for index in 0..<count {
            for byte in 0..<recordLength { buffer[byte] = 0 }
            guard api.getModeDesc(displayID, index, &buffer, Int32(recordLength)) == .success else { continue }

            let width = Int(read(Offset.width, as: UInt32.self))
            let height = Int(read(Offset.height, as: UInt32.self))
            // 校验：宽高落在合理区间，否则视为布局变化，丢弃该条。
            guard width >= 320, height >= 200, width <= 16384, height <= 16384 else { continue }

            let pixelsWide = Int(read(Offset.pixelsWide, as: UInt32.self))
            let pixelsHigh = Int(read(Offset.pixelsHigh, as: UInt32.self))
            modes.append(RawMode(
                number: Int32(bitPattern: read(Offset.modeNumber, as: UInt32.self)),
                width: width,
                height: height,
                pixelsWide: pixelsWide > 0 ? pixelsWide : width,
                pixelsHigh: pixelsHigh > 0 ? pixelsHigh : height,
                refreshRate: Int(read(Offset.refreshRate, as: UInt32.self)),
                flags: read(Offset.flags, as: UInt32.self),
                ioFlags: read(Offset.ioFlags, as: UInt32.self)
            ))
        }
        return modes
    }

    private static func currentModeNumber(_ displayID: CGDirectDisplayID) -> Int32? {
        guard let api else { return nil }
        var number: Int32 = -1
        guard api.getCurrentMode(displayID, &number) == .success else { return nil }
        return number
    }

    /// 一块屏的原生能力。屏幕处于别人（或自己）的镜像从属时，模式表属于镜像主屏，
    /// 此时返回的模式列表对这块面板没有意义，调用方应当忽略。
    static func capability(of displayID: CGDirectDisplayID) -> Capability? {
        let modes = readModes(displayID)
        guard !modes.isEmpty else { return nil }

        let safe = modes.filter { $0.isSafe && $0.refreshRate > 0 }
        // 原生尺寸优先取带原生标记的 1:1 模式，退化为最大的安全 1:1 模式。
        let nativeCandidate = modes.filter { $0.isNativePanel }.max { $0.width < $1.width }
            ?? safe.filter { !$0.isHiDPI }.max { $0.width < $1.width }
        let nativeSize = nativeCandidate.map { (width: $0.width, height: $0.height) }
        let nativeWidth = nativeSize?.width ?? 0
        let nativeAspect = nativeCandidate?.aspect ?? 0

        // 分数档：与面板同宽高比，介于 1 倍与 2 倍之间。整数倍（如原生尺寸的 2 倍）
        // 不列 —— 界面大小与原生相同，只多耗一帧缓冲，没有意义。
        var grouped: [String: [RawMode]] = [:]
        if nativeWidth > 0 {
            for mode in safe where mode.isHiDPI
                && abs(mode.aspect - nativeAspect) < 0.04
                && mode.width * 2 > nativeWidth + 8
                && mode.width < nativeWidth - 8 {
                grouped["\(mode.width)x\(mode.height)", default: []].append(mode)
            }
        }
        let fractional = grouped.values.compactMap { group -> Mode? in
            guard let first = group.first else { return nil }
            let rates = Set(group.map(\.refreshRate)).sorted(by: >)
            return Mode(width: first.width, height: first.height,
                        backingWidth: first.pixelsWide, backingHeight: first.pixelsHigh,
                        refreshRates: rates)
        }
        .sorted { $0.width > $1.width }

        let currentNumber = currentModeNumber(displayID)
        let current = modes.first { $0.number == currentNumber }
        return Capability(
            nativeSize: nativeSize,
            modes: fractional,
            currentWidth: current?.width ?? 0,
            currentHeight: current?.height ?? 0,
            currentIsHiDPI: current?.isHiDPI ?? false,
            currentRefreshRate: current?.refreshRate ?? 0
        )
    }

    /// 这块屏当前是否跑在原生 HiDPI 档位上。
    static func isHiDPIActive(on displayID: CGDirectDisplayID) -> Bool {
        capability(of: displayID)?.isHiDPIActive ?? false
    }

    /// 找一块屏上「看起来像 width × height」的原生 HiDPI 模式，优先取不超过 hz 的最高档。
    static func findMode(width: Int, height: Int, on displayID: CGDirectDisplayID) -> Mode? {
        capability(of: displayID)?.modes.first { $0.width == width && $0.height == height }
    }

    // MARK: - 切换

    /// 在一组候选模式里挑刷新率：精确命中优先，否则取与目标差值最小的一档，
    /// 差值相同时取较高档（画面更流畅）。候选为空时返回 nil。
    private static func pickRate(_ candidates: [RawMode], wanted: Int) -> RawMode? {
        guard !candidates.isEmpty else { return nil }
        if let exact = candidates.first(where: { $0.refreshRate == wanted }) { return exact }
        return candidates.min { left, right in
            let leftDelta = abs(left.refreshRate - wanted)
            let rightDelta = abs(right.refreshRate - wanted)
            return leftDelta == rightDelta
                ? left.refreshRate > right.refreshRate
                : leftDelta < rightDelta
        }
    }

    /// 提交一次模式切换。`revertTo` 非空时，切完发现落点不对就退回去。
    private static func commit(_ target: RawMode, on displayID: CGDirectDisplayID,
                               revertTo previous: RawMode?) -> Bool {
        guard let api else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        guard api.configureMode(config, displayID, target.number) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        guard CGCompleteDisplayConfiguration(config, .permanently) == .success else { return false }
        guard let previous else { return true }
        return verify(target, on: displayID, revertTo: previous)
    }

    /// 校验落点。系统有时接受配置却不生效，或落到同尺寸的 1:1 变体上：
    /// 两种情况都要退回原模式，不能把界面缩放弄丢。
    private static func verify(_ target: RawMode, on displayID: CGDirectDisplayID,
                               revertTo previous: RawMode) -> Bool {
        guard let number = currentModeNumber(displayID),
              let applied = readModes(displayID).first(where: { $0.number == number }) else {
            return true  // 读不回来不下结论，按成功处理
        }
        if applied.width == target.width, applied.height == target.height,
           applied.isHiDPI == target.isHiDPI {
            return true
        }
        Log.info("HiDPI 2K: 模式切换落到了 " + "\(applied.width) × \(applied.height)"
                 + (applied.isHiDPI ? " HiDPI" : " 非 HiDPI") + "，退回原模式")
        _ = commit(previous, on: displayID, revertTo: nil)
        return false
    }

    /// 切到原生 HiDPI 档位。
    ///
    /// 原生模式是系统设置：App 退出、重启都由系统保持，这里不做持久化。唯一的例外是
    /// 长睡眠唤醒后系统会把面板退回原始分辨率，由控制器的唤醒补回流程按
    /// `nativeLogicalSize` 再切一次，见 `VirtualDisplayController.restoreNativeHiDPI`。
    /// 用 `.forSession` 提交会在注销后失效，与用户在系统设置里改分辨率的预期不一致，
    /// 所以提交为 `.permanently`。
    @discardableResult
    static func apply(_ mode: Mode, to displayID: CGDirectDisplayID, refreshRate hz: Int? = nil) -> Bool {
        guard displayID != kCGNullDirectDisplay else { return false }
        let wanted = hz ?? mode.maxRefreshRate

        // 模式号每次重建模式表都可能变，不能缓存，必须现查。
        let candidates = readModes(displayID).filter {
            $0.isSafe && $0.isHiDPI
                && $0.width == mode.width && $0.height == mode.height
                && $0.pixelsWide == mode.backingWidth
        }
        guard let target = pickRate(candidates, wanted: wanted) else { return false }
        return commit(target, on: displayID, revertTo: nil)
    }

    /// 给当前生效的原生 HiDPI 档位换刷新率，不改逻辑尺寸。
    ///
    /// 原生 HiDPI 下没有单元、没有虚拟屏，偏好里存下的档位不会自己生效，
    /// 必须显式改系统模式。当前不在原生 HiDPI 时返回 false，由调用方决定是否换路径。
    @discardableResult
    static func applyRefreshRate(_ hz: Int, on displayID: CGDirectDisplayID) -> Bool {
        guard displayID != kCGNullDirectDisplay,
              let number = currentModeNumber(displayID) else { return false }
        let modes = readModes(displayID)
        guard let current = modes.first(where: { $0.number == number }), current.isHiDPI
        else { return false }

        // 同一逻辑尺寸下可能有多条记录（帧缓冲不同的缩放变体），只取与当前帧缓冲
        // 相同的那一组，否则切过去会变成 1:1 或换掉 HiDPI 档位。
        let candidates = modes.filter {
            $0.isSafe && $0.isHiDPI
                && $0.width == current.width && $0.height == current.height
                && $0.pixelsWide == current.pixelsWide && $0.pixelsHigh == current.pixelsHigh
        }
        guard let target = pickRate(candidates, wanted: hz) else { return false }
        guard target.number != current.number else { return true }  // 已经是这一档

        return commit(target, on: displayID, revertTo: current)
    }

    /// 切到「看起来像 width × height」的原生 HiDPI。
    @discardableResult
    static func apply(width: Int, height: Int, refreshRate hz: Int? = nil,
                      to displayID: CGDirectDisplayID) -> Bool {
        guard let mode = findMode(width: width, height: height, on: displayID) else { return false }
        return apply(mode, to: displayID, refreshRate: hz)
    }

    /// 切到任意逻辑尺寸，HiDPI 或 1:1 均可。
    ///
    /// 这里不能复用 `findMode`：它只在分数 HiDPI 档里找，而「切回原生 2560 × 1440」
    /// 要的是 1:1 模式，两者不是同一张表。原生分辨率同样存在于全量模式表中，
    /// 但没有分数档的标记，必须按 `isHiDPI` 分开查。
    @discardableResult
    static func applyLogical(width: Int, height: Int, hiDPI: Bool,
                             to displayID: CGDirectDisplayID) -> Bool {
        guard let api, displayID != kCGNullDirectDisplay else { return false }
        let candidates = readModes(displayID).filter {
            $0.isSafe && $0.width == width && $0.height == height && $0.isHiDPI == hiDPI
        }
        // 1:1 模式优先取帧缓冲等于逻辑尺寸的那一档，避开同尺寸的缩放变体。
        let picked: RawMode?
        if hiDPI {
            picked = candidates.max { $0.refreshRate < $1.refreshRate }
        } else {
            picked = candidates.first { $0.pixelsWide == $0.width && $0.pixelsHigh == $0.height }
                ?? candidates.max { $0.refreshRate < $1.refreshRate }
        }
        guard let target = picked else { return false }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success else { return false }
        guard api.configureMode(config, displayID, target.number) == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }

    // MARK: - 诊断

    /// `--native`：打印菜单会拿到的原生档位数据。只读，不切换任何模式。
    ///
    /// 菜单本身无法在终端里检查，这个分支给出同一份数据的可核对版本。
    static func reportAndExit() -> Int32 {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(32, &ids, &count) == .success else {
            print("没有在线显示器")
            return 0
        }
        guard isAvailable else {
            print("SkyLight 符号不可用，原生档位不可用，全部退回虚拟屏")
            return 3
        }

        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                names[id] = screen.localizedName
            }
        }

        for index in 0..<Int(count) {
            let id = ids[index]
            let name = names[id] ?? "外接显示器 #\(id)"
            let mirror = CGDisplayMirrorsDisplay(id)

            if let capability = capability(of: id) {
                let native = capability.nativeSize.map { "\($0.width) × \($0.height)" } ?? "未知"
                print("\(name)")
                print("  原生尺寸 \(native)")
                if mirror != kCGNullDirectDisplay {
                    // 镜像从属下模式表属于镜像主屏，菜单此时同样不展示原生档位。
                    print("  正在镜像 displayID \(mirror)，菜单隐藏原生档位")
                    print("")
                    continue
                }
                print("  当前 \(capability.currentWidth) × \(capability.currentHeight)"
                      + (capability.currentIsHiDPI ? " HiDPI" : " 非 HiDPI")
                      + " @\(capability.currentRefreshRate) Hz")
                if capability.modes.isEmpty {
                    print("  原生分数档：无，菜单退回虚拟屏两项")
                } else {
                    print("  原生分数档：")
                    for mode in capability.modes {
                        let percent = mode.scalePercent(nativeWidth: capability.nativeSize?.width ?? 0)
                        let rates = mode.refreshRates.map(String.init).joined(separator: "/")
                        print("    \(mode.width) × \(mode.height) · HiDPI 放大 \(percent)% · 帧缓冲 \(mode.backingWidth) × \(mode.backingHeight) · \(rates) Hz")
                    }
                }
            } else {
                print("\(name) · displayID \(id)")
                print("  读不到模式表（离线或正在镜像）")
            }
            print("")
        }
        return 0
    }
}

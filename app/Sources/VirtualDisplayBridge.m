#import "VirtualDisplayBridge.h"

#pragma mark - CoreGraphics 私有 API 声明

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain) dispatch_queue_t queue;
@property (copy) NSString *name;
@property uint32_t maxPixelsWide;
@property uint32_t maxPixelsHigh;
@property CGSize sizeInMillimeters;
@property uint32_t serialNum;
@property uint32_t productID;
@property uint32_t vendorID;
@property CGPoint redPrimary;
@property CGPoint greenPrimary;
@property CGPoint bluePrimary;
@property CGPoint whitePoint;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)w height:(uint32_t)h refreshRate:(double)r;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain) NSArray *modes;
@property BOOL hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly) CGDirectDisplayID displayID;
@end

#pragma mark - 身份池

// WindowServer 按 (vendorID, productID, serialNum) 缓存显示器能力集，并给每个从未见过的
// 身份分配一个新的显示器 UUID，同时往 /Library/ColorSync/Profiles/Displays 注册一份 ICC
// 描述文件。那个 UUID 池（windowserver.displays.plist 的 UsedUUIDs）只增不减，攒到几百条
// 之后 ColorSync 服务每次启动都要全部重注册，会把 CPU 吃满、整机冻死。
//
// 所以 serialNum 必须**稳定**：同一块虚拟屏在多次创建/重建之间复用同一个身份，系统就不再
// 分配新 UUID。只有确认身份被降级（拿不到 HiDPI 模式）时才切到下一个槽位，且槽位总数固定
// 为 4 —— 每块几何尺寸最多占用 4 个 UUID，永久不会失控。
//
// 多显示器下几何尺寸不再唯一：两块 2560 × 1440 的物理屏会算出同一个 3840 × 2160 帧缓冲。
// 因此 serialNum 再混入一个「物理屏盐值」（0…63），由 Swift 侧按物理屏 UUID 分配并持久化。

static const uint32_t kSerialBase = 0x777001;
static const uint32_t kSlotCount  = 4;
static const uint32_t kSaltCount  = 64;
// 必须与 Swift 侧的 Preferences.domainName 保持一致。改名时两边要一起改，
// 否则桥接层读不到槽位，每块屏都会按 slot 0 算出一个新身份。
static NSString *const kDefaultsSuite = @"local.hidpi2k";

NSArray<NSNumber *> *VDBSupportedRefreshRates(void) {
    // 144 与物理屏 144Hz 面板实测可以完全一致；其余为常见档位，
    // 50/30 主要给按帧率对齐的视频播放用。
    static NSArray<NSNumber *> *rates = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rates = @[@144, @120, @90, @75, @60, @50, @30];
    });
    return rates;
}

/// 槽位必须按「几何尺寸 + 盐值」分开存：两块同尺寸屏如果共用一个键，
/// 一块屏切身份会把另一块也带走，最后两块虚拟屏撞到同一个 serialNum。
static NSString *HDSlotKey(uint32_t w, uint32_t h, uint32_t salt) {
    return [NSString stringWithFormat:@"serialSlot.%ux%u.%u", w, h, salt];
}

static NSUserDefaults *HDDefaults(void) {
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:kDefaultsSuite];
    return d ?: [NSUserDefaults standardUserDefaults];
}

#pragma mark - 实现

@implementation VirtualDisplayBridge {
    CGVirtualDisplay *_virtual;
    dispatch_queue_t _displayQueue;
    uint32_t _lastWidth;
    uint32_t _lastHeight;
    double _lastRefreshRate;
    uint32_t _identitySalt;
}

- (instancetype)init {
    if ((self = [super init])) {
        _virtual = nil;
        _lastWidth = 0;
        _lastHeight = 0;
        // 默认盐值 0，与单显示器时代算出的 serialNum 一致
        _identitySalt = 0;
        // 独占一条串行队列承接虚拟屏回调，不把主线程当事件泵
        _displayQueue = dispatch_queue_create("local.hidpi2k.virtualdisplay",
                                              DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)setIdentitySalt:(uint32_t)salt {
    _identitySalt = salt % kSaltCount;
}

- (uint32_t)identitySalt {
    return _identitySalt;
}

- (BOOL)isActive {
    return _virtual != nil;
}

- (CGDirectDisplayID)displayID {
    return _virtual ? _virtual.displayID : kCGNullDirectDisplay;
}

- (CGSize)framebufferSize {
    if (!_virtual) return CGSizeZero;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(_virtual.displayID);
    if (!mode) return CGSizeZero;
    CGSize s = CGSizeMake(CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode));
    CFRelease(mode);
    return s;
}

/// 以自己记录的状态为准。主进程的 CG 连接在建屏/切档后读不到自己的显示器，
/// 现场去查会拿到 0 或过期值，所以这里优先用 applySettings 之后记下的值。
- (double)refreshRate {
    if (!_virtual) return 0;
    if (_lastRefreshRate > 0) return _lastRefreshRate;

    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(_virtual.displayID);
    if (!mode) return 0;
    double hz = CGDisplayModeGetRefreshRate(mode);
    CFRelease(mode);
    return hz;
}

/// 我们永远以 hiDPI = YES 建屏，且切档只在同一个对象上重新 applySettings（不会掉回 1:1），
/// 所以只要虚拟屏活着就认为缩放正常。真出现降级（例如身份被系统缓存成 1:1）
/// 由 Probe 子进程从外部检测并触发换身份。
- (BOOL)isRunningHiDPI {
    return _virtual != nil;
}

- (uint32_t)currentSerialNum {
    return [self serialForWidth:_lastWidth height:_lastHeight];
}

#pragma mark 身份

- (uint32_t)slotForWidth:(uint32_t)w height:(uint32_t)h {
    NSInteger v = [HDDefaults() integerForKey:HDSlotKey(w, h, _identitySalt)];
    if (v < 0 || v >= (NSInteger)kSlotCount) v = 0;
    return (uint32_t)v;
}

/// 由几何尺寸 + 物理屏盐值 + 当前槽位推导 serialNum。三者都相同才得到同一个身份。
///
/// 已知后果：混入盐值改变了公式，旧版本算出的 serialNum 全部失效。每块屏升级后首次
/// 运行都会各自注册一个新的显示器 UUID 与一份新的 ICC 描述文件（一次性，不是每个版本）。
/// 这是 AGENTS.md「身份推导必须将物理屏标识纳入计算」的直接代价。
- (uint32_t)serialForWidth:(uint32_t)w height:(uint32_t)h {
    if (w == 0 || h == 0) return kSerialBase;
    // 只取尺寸的高 8 位做区分，避免不同分辨率算出同一个身份
    uint32_t geo = (((w >> 8) & 0xFF) << 8) | ((h >> 8) & 0xFF);
    // 每个盐值预留 64 个连号，槽位只占其中 0…3，两者不会重叠
    return kSerialBase + geo * 4096 + (_identitySalt % kSaltCount) * kSaltCount
            + [self slotForWidth:w height:h];
}

- (void)resetIdentity {
    uint32_t w = _lastWidth, h = _lastHeight;
    if (w == 0 || h == 0) return;

    NSUserDefaults *store = HDDefaults();
    NSString *key = HDSlotKey(w, h, _identitySalt);
    NSUInteger next = ((NSUInteger)[store integerForKey:key] + 1) % kSlotCount;
    [store setInteger:(NSInteger)next forKey:key];
    [store synchronize];

    NSLog(@"HiDPI: 身份槽位切换 %ux%u salt=%u -> slot %lu (serial %u)",
          w, h, _identitySalt, (unsigned long)next, [self serialForWidth:w height:h]);
}

#pragma mark 生命周期

- (BOOL)createWithFramebufferWidth:(uint32_t)width
                            height:(uint32_t)height
                       refreshRate:(double)refreshRate
                             error:(NSError *_Nullable *_Nullable)error {
    if (_virtual) [self destroy];

    if (width == 0 || height == 0) {
        if (error) {
            *error = [NSError errorWithDomain:@"HiDPI4K"
                                         code:4
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"帧缓冲尺寸无效"}];
        }
        return NO;
    }

    // macOS 不接受超过 4K 的虚拟帧缓冲，超了会被静默降级
    if (width > 3840 || height > 2160) {
        if (error) {
            *error = [NSError errorWithDomain:@"HiDPI4K"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"帧缓冲尺寸超出系统支持范围（最大 3840×2160）"}];
        }
        return NO;
    }

    _lastWidth = width;
    _lastHeight = height;

    CGVirtualDisplayDescriptor *descriptor = [CGVirtualDisplayDescriptor new];
    descriptor.queue = _displayQueue;
    descriptor.name = [NSString stringWithFormat:@"HiDPI %ux%u", width / 2, height / 2];
    descriptor.maxPixelsWide = width;
    descriptor.maxPixelsHigh = height;
    descriptor.sizeInMillimeters = CGSizeMake(597, 336);   // 27"
    descriptor.vendorID = 0x0610;
    descriptor.productID = 0x777001;
    // 稳定身份：复用而不是每次新建，避免 UUID / ICC 无限堆积
    descriptor.serialNum = [self serialForWidth:width height:height];

    double hz = refreshRate > 0 ? refreshRate : 60.0;
    CGVirtualDisplaySettings *settings = [self settingsForWidth:width height:height refreshRate:hz];

    CGVirtualDisplay *virtual = [[CGVirtualDisplay alloc] initWithDescriptor:descriptor];
    if (!virtual) {
        if (error) {
            *error = [NSError errorWithDomain:@"HiDPI4K"
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"无法创建虚拟显示器对象"}];
        }
        return NO;
    }

    if (![virtual applySettings:settings]) {
        if (error) {
            *error = [NSError errorWithDomain:@"HiDPI4K"
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey:
                                                    @"系统拒绝应用虚拟屏设置"}];
        }
        return NO;
    }

    _virtual = virtual;
    _lastRefreshRate = hz;
    return YES;
}

#pragma mark 刷新率

/// 为指定帧缓冲尺寸 + 刷新率构造模式表。
///
/// 关键约束（实测）：HiDPI 模式是按模式表里**最高的那一档**生成的，而且它不会出现在
/// CGDisplayCopyAllDisplayModes 的枚举结果里。也就是说想要 90Hz 的 HiDPI，
/// 模式表里 3840×2160 就只能有 90Hz 这一档，不能一次把 144/120/90/60 全塞进去
/// —— 那样只会得到最高的那个 HiDPI，其余档位变成 1:1 模式，切过去缩放就丢了。
///
/// 末尾那个「小一档」模式不能省：否则系统会把 4K 当非首选、退回 1080p。
- (CGVirtualDisplaySettings *)settingsForWidth:(uint32_t)width
                                        height:(uint32_t)height
                                   refreshRate:(double)hz {
    NSMutableArray *modes = [NSMutableArray array];
    [modes addObject:[[CGVirtualDisplayMode alloc] initWithWidth:width
                                                          height:height
                                                     refreshRate:hz]];
    [modes addObject:[[CGVirtualDisplayMode alloc] initWithWidth:width * 2 / 3
                                                          height:height * 2 / 3
                                                     refreshRate:60.0]];

    CGVirtualDisplaySettings *settings = [CGVirtualDisplaySettings new];
    settings.modes = modes;
    settings.hiDPI = YES;
    return settings;
}

/// 切刷新率：对**同一个** CGVirtualDisplay 对象重新 applySettings。
///
/// 这是唯一可行的路子。实测结论：
/// - 销毁虚拟屏后在同一个进程里重建，第二次必然失败（身份已死）；
/// - 换另一个身份槽位重建也只有前两次能成；
/// - 但重新 applySettings 可以无限次来回切，displayID 不变，
///   不产生新的显示器 UUID / ICC，HiDPI 缩放也保持。
- (BOOL)applyRefreshRate:(double)hz {
    if (!_virtual) return NO;
    if (hz <= 0) return NO;

    uint32_t w = _lastWidth;
    uint32_t h = _lastHeight;
    if (w == 0 || h == 0) {
        CGSize fb = self.framebufferSize;
        w = (uint32_t)fb.width;
        h = (uint32_t)fb.height;
    }
    if (w == 0 || h == 0) return NO;

    CGVirtualDisplaySettings *settings = [self settingsForWidth:w height:h refreshRate:hz];
    if (![_virtual applySettings:settings]) return NO;

    _lastRefreshRate = hz;
    return YES;
}

- (void)destroy {
    _virtual = nil;   // ARC 释放后 WindowServer 立刻移除该显示器
}

@end

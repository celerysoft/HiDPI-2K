// hidpi4k — 在 2K(2560x1440) 显示器上启用 1920x1080 HiDPI
//
// 原理：macOS 只有在帧缓冲达到 2 倍逻辑分辨率时才会提供 HiDPI 模式。
// 1440p 面板本身喂不了 4K 信号，所以这里用 CoreGraphics 私有 API
// (CGVirtualDisplay) 造一块 3840x2160 的虚拟屏（hiDPI=YES，逻辑 1920x1080），
// 再把物理显示器 hardware-mirror 到它上面，由显卡下采样输出到 1440p 面板。
//
// 进程生存期 = HiDPI 生效期。退出进程即恢复原生 2560x1440。

#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <mach-o/dyld.h>
#import <limits.h>
#import <time.h>
#import <stdlib.h>
#import <string.h>

#pragma mark - 私有 API 声明

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain) dispatch_queue_t queue;
@property(copy) NSString *name;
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
@property(retain) NSArray *modes;
@property BOOL hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property(readonly) CGDirectDisplayID displayID;
@end

#pragma mark - 状态

static CGVirtualDisplay *gVirtual = nil;
static uint32_t gReconfigCount = 0;
static uint32_t gSerialSalt = 0;      // 每次重建虚拟屏都加一，绕开被降级的身份缓存

static void logLine(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    fprintf(stdout, "[%s] %s\n", [[df stringFromDate:[NSDate date]] UTF8String], s.UTF8String);
    fflush(stdout);
}

// 找出需要被镜像的"真实"显示器：排除虚拟屏，取像素面积最大的一块
static CGDirectDisplayID findPhysicalDisplay(CGDirectDisplayID exclude) {
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(0, NULL, &count) != kCGErrorSuccess || count == 0) return kCGNullDirectDisplay;
    CGDirectDisplayID ids[32];
    if (count > 32) count = 32;
    CGGetOnlineDisplayList(count, ids, &count);

    CGDirectDisplayID best = kCGNullDirectDisplay;
    size_t bestArea = 0;
    for (uint32_t i = 0; i < count; i++) {
        if (ids[i] == exclude) continue;
        size_t area = (size_t)CGDisplayPixelsWide(ids[i]) * (size_t)CGDisplayPixelsHigh(ids[i]);
        if (area > bestArea) { bestArea = area; best = ids[i]; }
    }
    return best;
}

static BOOL applyMirror(BOOL force) {
    if (!gVirtual || gVirtual.displayID == kCGNullDirectDisplay) return NO;
    CGDirectDisplayID phys = findPhysicalDisplay(gVirtual.displayID);
    if (phys == kCGNullDirectDisplay) return NO;

    // 已经镜像好了就别折腾，避免和系统设置打架
    if (!force && CGDisplayMirrorsDisplay(phys) == gVirtual.displayID) return YES;

    logLine(@"镜像缺失（phys=#%u mirrors=%u），重新接管", (unsigned)phys, (unsigned)CGDisplayMirrorsDisplay(phys));

    CGDisplayConfigRef cfg = NULL;
    if (CGBeginDisplayConfiguration(&cfg) != kCGErrorSuccess) { logLine(@"begin configuration 失败"); return NO; }
    CGError err = CGConfigureDisplayMirrorOfDisplay(cfg, phys, gVirtual.displayID);
    CGError done = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
    if (err != kCGErrorSuccess || done != kCGErrorSuccess) {
        logLine(@"镜像失败 err=%d done=%d", (int)err, (int)done);
        return NO;
    }
    logLine(@"已镜像 物理屏 #%u -> 虚拟 4K #%u", (unsigned)phys, (unsigned)gVirtual.displayID);
    return YES;
}

// 帧缓冲尺寸决定"看起来像"多少：fb/2 = 逻辑分辨率
//
// 注意：WindowServer 会按 (vendor, product, serial) 缓存显示器的能力集。
// 一旦某个身份曾以超规格尺寸创建过并被降级，之后再用同一个身份就永远只能
// 拿到降级后的尺寸。所以每次尝试换一个 serial，拿到对的尺寸才收手。
static BOOL createVirtualDisplayOnce(uint32_t fbW, uint32_t fbH, uint32_t attempt) {
    CGVirtualDisplayDescriptor *d = [CGVirtualDisplayDescriptor new];
    d.queue = dispatch_get_main_queue();
    d.name = [NSString stringWithFormat:@"HiDPI %ux%u", fbW / 2, fbH / 2];
    d.maxPixelsWide = fbW;
    d.maxPixelsHigh = fbH;
    d.sizeInMillimeters = CGSizeMake(597, 336);   // 27"

    d.vendorID  = 0x0610;
    d.productID = 0x777001;
    // 每次重建都换 serial：同一个身份如果曾被降级过，再也不会给出原始尺寸
    d.serialNum = 0x777001 + attempt + gSerialSalt;

    // 模式表的顺序有讲究：末尾放一个"小一档"模式，系统才会把 4K 当成首选，
    // 否则 120Hz 那张表会让它退回 1080p（实测如此）。
    NSMutableArray *modes = [NSMutableArray array];
    [modes addObject:[[CGVirtualDisplayMode alloc] initWithWidth:fbW height:fbH refreshRate:60.0]];
    [modes addObject:[[CGVirtualDisplayMode alloc] initWithWidth:fbW height:fbH refreshRate:120.0]];
    [modes addObject:[[CGVirtualDisplayMode alloc] initWithWidth:fbW * 2 / 3 height:fbH * 2 / 3 refreshRate:60.0]];

    CGVirtualDisplaySettings *s = [CGVirtualDisplaySettings new];
    s.modes = modes;
    s.hiDPI = YES;

    CGVirtualDisplay *v = [[CGVirtualDisplay alloc] initWithDescriptor:d];
    if (![v applySettings:s]) {
        logLine(@"身份 #%u 创建失败", (unsigned)d.serialNum);
        return NO;
    }

    // 注意：刚创建的显示器，本进程读到的尺寸是旧缓存，不能用来验尺寸。
    // 尺寸是否达标交给镜像之后的 system_profiler 检查。

    gVirtual = v;
    logLine(@"虚拟屏已创建 #%u (%ux%u, 逻辑 %ux%u)", (unsigned)v.displayID, fbW, fbH, fbW / 2, fbH / 2);
    return YES;
}

static BOOL createVirtualDisplay(uint32_t fbW, uint32_t fbH) {
    // 超过 4K 的帧缓冲 macOS 不接受，直接夹到上限，避免污染身份缓存
    if (fbW > 3840 || fbH > 2160) {
        logLine(@"帧缓冲 %ux%u 超出支持范围，改用 3840x2160", fbW, fbH);
        fbW = 3840; fbH = 2160;
    }
    for (uint32_t attempt = 0; attempt < 8; attempt++) {
        if (gVirtual) return YES;
        if (createVirtualDisplayOnce(fbW, fbH, attempt)) return YES;
        usleep(300 * 1000);
    }
    return NO;
}

static void onDisplayReconfig(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *ctx) {
    // 系统一次改动会连发多个回调，攒一下再处理，避免自己触发自己
    if (!(flags & (kCGDisplayAddFlag | kCGDisplayRemoveFlag | kCGDisplaySetModeFlag |
                   kCGDisplayBeginConfigurationFlag | kCGDisplayDesktopShapeChangedFlag |
                   kCGDisplayMovedFlag))) return;

    gReconfigCount++;
    uint32_t token = gReconfigCount;
    logLine(@"显示配置变化 display=%u flags=0x%x", (unsigned)display, (unsigned)flags);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (token != gReconfigCount) return;  // 有更新的改动，让最后一次统一处理
        applyMirror(NO);
    });
}

#pragma mark - 探活（子进程）

// 本进程的 CoreGraphics 连接在别人改过显示配置后会读到过期状态，
// 所以另起一个短命进程去问 WindowServer，拿到的才是真实拓扑。
static NSString *gExecPath = nil;
static int gBrokenStreak = 0;

// 期望的帧缓冲尺寸从启动参数带进来
static uint32_t gFbW = 3840, gFbH = 2160;

static int runSelfCheck(uint32_t wantW, uint32_t wantH) {
    uint32_t count = 0;
    if (CGGetOnlineDisplayList(0, NULL, &count) != kCGErrorSuccess || count == 0) {
        printf("broken reason=nodisplay\n");
        return 0;
    }
    CGDirectDisplayID ids[32];
    if (count > 32) count = 32;
    CGGetOnlineDisplayList(count, ids, &count);

    // 只剩虚拟屏自己 = 外接屏没插，什么都不用做
    if (count <= 1) { printf("idle\n"); return 0; }

    BOOL good = NO;
    NSMutableString *topo = [NSMutableString string];
    for (uint32_t i = 0; i < count; i++) {
        uint32_t master = CGDisplayMirrorsDisplay(ids[i]);
        CGDisplayModeRef m = CGDisplayCopyDisplayMode(ids[i]);
        size_t pxW = m ? CGDisplayModeGetPixelWidth(m) : 0;
        size_t pxH = m ? CGDisplayModeGetPixelHeight(m) : 0;
        size_t ptW = m ? CGDisplayModeGetWidth(m) : 0;
        size_t ptH = m ? CGDisplayModeGetHeight(m) : 0;
        if (m) CFRelease(m);

        [topo appendFormat:@"#%u:%zux%zu/%zux%zu(m=%u) ", (unsigned)ids[i], pxW, pxH, ptW, ptH, (unsigned)master];
        if (master == kCGNullDirectDisplay) continue;

        // 只有帧缓冲 = 2 倍逻辑尺寸才是真 HiDPI
        if (pxW == wantW && pxH == wantH && ptW * 2 == pxW && ptH * 2 == pxH) good = YES;
    }
    if (good) printf("ok\n");
    else printf("broken topo=%s\n", topo.UTF8String);
    return 0;
}

static void probeAndRepair(void) {
    if (gExecPath.length == 0) return;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:gExecPath];
    task.arguments = @[ @"--check",
                        [NSString stringWithFormat:@"%ux%u", gFbW, gFbH] ];
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = [NSPipe pipe];

    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        logLine(@"探活进程启动失败: %@", err.localizedDescription);
        return;
    }
    NSData *data = [pipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];

    NSString *out = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
    if ([out hasPrefix:@"ok"] || [out hasPrefix:@"idle"]) {
        if (gBrokenStreak > 0) logLine(@"HiDPI 已恢复");
        gBrokenStreak = 0;
        return;
    }

    gBrokenStreak++;
    logLine(@"探活失败(%d)：%@", gBrokenStreak, [out stringByTrimmingCharactersInSet:[NSCharacterSet newlineCharacterSet]]);
    if (gBrokenStreak < 2) return;   // 给一次宽限，避免拔插瞬间的抖动
    gBrokenStreak = 0;

    // 先试着重接镜像；不行就丢掉旧虚拟屏重建一个（新身份，绕开降级缓存）
    if (applyMirror(YES)) return;

    logLine(@"重建虚拟屏");
    gVirtual = nil;
    gSerialSalt += 16;
    if (!createVirtualDisplay(gFbW, gFbH)) {
        logLine(@"重建失败，重启守护进程");
        exit(1);   // KeepAlive 会拉起一个全新进程
    }
    usleep(800 * 1000);
    applyMirror(YES);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        char exeBuf[PATH_MAX];
        uint32_t exeSize = sizeof(exeBuf);
        if (_NSGetExecutablePath(exeBuf, &exeSize) == 0) {
            char resolved[PATH_MAX];
            gExecPath = [NSString stringWithUTF8String:realpath(exeBuf, resolved) ? resolved : exeBuf];
        }

        if (argc > 1 && strcmp(argv[1], "--check") == 0) {
            uint32_t w = 3840, h = 2160;
            if (argc > 2) sscanf(argv[2], "%ux%u", &w, &h);
            return runSelfCheck(w, h);
        }

        // 帧缓冲尺寸：默认 3840x2160（逻辑 1920x1080）。
        // 想要 1440p 逻辑（更小的 UI、2x 渲染），传 --fb 5120x2880
        uint32_t fbW = 3840, fbH = 2160;
        for (int i = 1; i + 1 < argc; i++) {
            if (strcmp(argv[i], "--fb") == 0) {
                unsigned w = 0, h = 0;
                if (sscanf(argv[i + 1], "%ux%u", &w, &h) == 2 && w >= 1280 && h >= 720) { fbW = w; fbH = h; }
            }
        }

        logLine(@"启动 (fb %ux%u)", fbW, fbH);
        gFbW = fbW; gFbH = fbH;
        // 每次启动都用一段全新的身份号，绝不落在被降级过的缓存上
        gSerialSalt = (uint32_t)(time(NULL) & 0x3FFF) * 64;
        // 必须连上 WindowServer，否则拿不到显示器状态
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

        if (!createVirtualDisplay(fbW, fbH)) { logLine(@"创建虚拟屏失败"); return 1; }

        CGDisplayRegisterReconfigurationCallback(onDisplayReconfig, NULL);

        // 给 WindowServer 一点时间把新显示器接进拓扑
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            applyMirror(YES);
        });

        // 看门狗：拔插 / 休眠唤醒 / 有人手动改分辨率时，几秒内把 HiDPI 接回来
        dispatch_source_t watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(watchdog,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                                  (uint64_t)(2.5 * NSEC_PER_SEC),
                                  (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(watchdog, ^{ probeAndRepair(); });
        dispatch_resume(watchdog);

        signal(SIGTERM, SIG_IGN);
        dispatch_source_t sig = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sig, ^{
            logLine(@"收到 SIGTERM，退出");
            exit(0);
        });
        dispatch_resume(sig);

        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}

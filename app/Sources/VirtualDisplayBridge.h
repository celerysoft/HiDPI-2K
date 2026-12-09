#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// 虚拟屏支持声明的刷新率档位（由高到低）。实测 144Hz 与物理屏 144Hz 面板完全一致，
/// 不存在「必须比物理屏略低」的限制 —— 早期版本只声明 60/120，那只是代码里的选择。
FOUNDATION_EXPORT NSArray<NSNumber *> *VDBSupportedRefreshRates(void);

/// 包装 CoreGraphics 的私有虚拟屏 API。
/// 一个实例 = 一块虚拟屏；调用 destroy 或实例释放后屏幕立刻恢复原生分辨率。
///
/// 身份策略：同一个帧缓冲尺寸在多次创建之间复用**固定的 serialNum**，
/// 因此 WindowServer 不会反复分配新的显示器 UUID 和 ICC 描述文件。
/// 只有确认身份被降级时才调用 resetIdentity 切到下一个槽位（槽位固定 4 个，有上限）。
///
/// 多显示器下同一几何尺寸会被多块物理屏共用，身份还必须再混入物理屏标识（盐值），
/// 否则两块同为 3840 × 2160 的虚拟屏会算出同一个 serialNum，被 WindowServer 当成同一块屏。
@interface VirtualDisplayBridge : NSObject

/// 物理屏标识盐值，取值 0…63，默认 0。必须在 create 之前调用。
///
/// 盐值与几何尺寸、槽位一起决定 serialNum，也决定槽位的持久化键 ——
/// 槽位键不带盐值的话，两块同尺寸屏会互相偷槽位，换身份重建时撞在一起。
- (void)setIdentitySalt:(uint32_t)salt;

/// 当前盐值（调试 / 日志用）。
@property (nonatomic, readonly) uint32_t identitySalt;

/// 创建 HiDPI 虚拟屏。帧缓冲 fbW×fbH，逻辑分辨率自动为它的一半。
///
/// @param refreshRate 建屏时使用的刷新率；0 表示用 60Hz
- (BOOL)createWithFramebufferWidth:(uint32_t)width
                            height:(uint32_t)height
                       refreshRate:(double)refreshRate
                             error:(NSError *_Nullable *_Nullable)error;

/// 把虚拟屏切到指定刷新率，**不销毁重建**。
///
/// 做法是对同一个 CGVirtualDisplay 对象重新 applySettings 一份新模式表。
/// 这是唯一可行且干净的路子：实测在同一个进程里，一个显示器身份销毁之后
/// 就再也建不回来了（第二次创建必失败），所以「销毁 + 重建来换档位」走不通。
/// 而重新 applySettings 可以反复切，displayID 不变，也不会产生新的显示器 UUID / ICC。
///
/// 注意：HiDPI 模式是按「模式表里最高的那一档」生成的，且不出现在
/// CGDisplayCopyAllDisplayModes 的枚举里。所以要某个刷新率的 HiDPI，
/// 模式表里 3840×2160 只能有那一档（外加一个更小的兜底模式）。
- (BOOL)applyRefreshRate:(double)hz;

/// 释放虚拟屏。物理屏会自行恢复原生分辨率。
- (void)destroy;

/// 切到下一个身份槽位（在 destroy 之后、create 之前调用）。
/// 槽位共 4 个且循环复用，所以每个几何尺寸最多占用 4 个显示器 UUID，不会无限增长。
- (void)resetIdentity;

/// 虚拟屏是否存活。
@property (nonatomic, readonly) BOOL isActive;

/// 虚拟屏的 CGDirectDisplayID，未创建时为 kCGNullDirectDisplay。
@property (nonatomic, readonly) CGDirectDisplayID displayID;

/// 虚拟屏当前实际刷新率，未知时返回 0。
@property (nonatomic, readonly) double refreshRate;

/// 当前模式是否真的是 HiDPI（帧缓冲 = 2 倍逻辑分辨率）。
/// 同一个帧缓冲尺寸下系统也会提供 1:1 模式，切档时如果只看刷新率，
/// 有可能停在 1:1 模式上，UI 会突然变成原始 4K 那么小。
@property (nonatomic, readonly) BOOL isRunningHiDPI;

/// 虚拟屏当前实际帧缓冲尺寸。
@property (nonatomic, readonly) CGSize framebufferSize;

/// 当前生效的 serialNum（调试/日志用）。
@property (nonatomic, readonly) uint32_t currentSerialNum;

@end

NS_ASSUME_NONNULL_END

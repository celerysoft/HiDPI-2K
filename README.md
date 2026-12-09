# 2K 显示器启用 HiDPI

DELL S2721DGF（2560 × 1440，27 英寸）默认按 1:1 像素映射：一个像素对应一个点，界面元素偏小，小字号边缘出现锯齿。本项目让 macOS 改用 4K 帧缓冲渲染，再把画面下采样到 1440p 面板，使界面按 1920 × 1080 逻辑尺寸呈现，并获得 Retina 级别的文字锐度。

提供两种入口：菜单栏 App（推荐）与命令行脚本。两者功能相同，不要同时启用。首次使用从「一、菜单栏 App」的安装一节开始；「与其他方案的区别」「已知限制」「实现要点」供需要判断可行性或修改代码时参考。

## 一、菜单栏 App（推荐）

### 安装

```bash
cd app
./build.sh --install      # 构建并安装到 /Applications，安装后自动启动
```

只构建不安装使用 `./build.sh`，产物位于 `app/dist/HiDPI.app`。

### 使用

点击菜单栏的显示器图标：

```
分辨率
  ✓ 2560 × 1440              ← 原生，1:1 像素映射
    1920 × 1080 (HiDPI)      ← 4K 帧缓冲，文字锐利
  ─────
  刷新率
  ✓ 144 Hz                   ← 与面板原生刷新率一致
    120 Hz
    90 Hz
    75 Hz
    60 Hz
    50 Hz
    30 Hz
  ─────
  虚拟屏幕：运行中 · 144Hz     ← 状态显示，不可点击
  ─────
  使用说明                    ← 打开图文说明窗口
  深度卸载…                   ← 把机器恢复到安装前
```

刷新率选择会被记住，下次启动和重新启用 HiDPI 时沿用。切换档位不会重建虚拟屏，因此不产生新的显示器身份，原因见「身份号必须稳定」。

状态栏图标：显示器轮廓表示 App 正在运行；右下角出现小圆点表示 HiDPI 正在生效。

选择过 HiDPI 之后，下次登录会自动恢复。拔插显示器或睡眠唤醒后，App 通过系统的显示配置回调感知变化并重新建立镜像；另有一条间隔 15 秒的低频巡检，用于补上可能漏掉的事件。空闲时几乎不占用 CPU。旧版每 2.5 秒 fork 一个子进程探活，那才是真正的负载来源。

睡眠唤醒的时序有单独处理：锁屏和登录窗口期间显示配置不属于当前会话，此时建屏和重连镜像都不会真正生效，所以 App 在睡眠、显示器休眠、会话切走时**完全停手**，等解锁、屏幕稳定 4 秒后才重新建立镜像，同时把修复预算清零。细节见「睡眠、唤醒与锁屏」。

检测到历史残留的 ColorSync 描述文件时，菜单会多出一行「清理 N 个残留色彩描述文件…」。点击后输入管理员密码即可清除。

### 卸载

菜单 →「深度卸载…」，依次执行：

1. 释放虚拟屏，显示器立刻恢复 2560 × 1440
2. 注销登录项
3. 删除偏好设置
4. 清理 `/Library/ColorSync/Profiles/Displays` 中遗留的 `HiDPI *.icc`，需要管理员密码
5. 删除 App 本体与日志

「切回 2K」和「深度卸载」对显示器的效果完全相同，都是回到 2560 × 1440；区别只在后者额外删除 App 和配置。只需要临时使用原生分辨率时，切回 2K 即可。

方案本身没有驱动、没有修改系统文件、没有触碰 SIP，删除后不会留下残留。

第 4 步不能省略。系统为每个虚拟显示器身份注册的 ICC 描述文件不会自行消失；旧版本累积的描述文件若不清理，`colorsyncd` 每次启动都要重新注册一遍，会持续拖慢系统。

## 二、命令行脚本（已废弃）

```bash
./install.sh              # 已废弃：只卸掉旧守护进程，然后提示安装 App
./uninstall.sh            # 仍然可用：停掉守护进程，立刻恢复原生 2560 × 1440
```

早期 CLI 守护进程在每次启动、每次重试时都会申请一个新的显示器身份，后果见「身份号必须稳定」。现在入口统一为菜单栏 App，`install.sh` 只负责清理残留。

App 启动时也会自动检测并清理 CLI 残留，避免两块虚拟屏同时存在。

## 原理

macOS 只在帧缓冲达到逻辑分辨率 2 倍及以上时提供 HiDPI 模式。1440p 面板无法接收 4K 信号，因此本项目用 `CGVirtualDisplay`（CoreGraphics 私有 API）创建一块 3840 × 2160 的虚拟屏并开启 hiDPI，逻辑分辨率即为 1920 × 1080；再把物理屏以 hardware-mirror 方式镜像到虚拟屏，由 GPU 完成下采样。

虚拟屏是进程内对象：进程存在，HiDPI 存在；进程退出，显示器立即回到原生 2560 × 1440。

```
应用按 1920 × 1080 逻辑绘制
      ↓
虚拟屏 3840 × 2160 帧缓冲（hiDPI = YES）
      ↓
GPU 硬件镜像 + 下采样
      ↓
面板 2560 × 1440 实际输出
```

## 与其他方案的区别

| 方案 | 做法 | 代价 |
|---|---|---|
| 本项目 | 运行时创建虚拟屏并镜像 | 镜像模式下无法扩展桌面；刷新率跟随虚拟屏声明的档位 |
| EDID override（RDM / SwitchResX 老教程） | 修改显示器能力表 | macOS 27 已失效 |
| 修改系统文件 | 写入 `/System/Library/Displays/.../Overrides` | 需要关闭 SIP 和 authenticated-root，Apple Silicon 还需进入 DFU |

### EDID override 的实测结论

`/Library/Displays/Contents/Resources/Overrides` 在 macOS 27 上依然存在，系统也依然读取它：写入的自定义分辨率确实会出现在模式列表中。但 `scale-resolutions` 的语义已退化为「添加普通 1:1 分辨率」，不再产生 2 倍帧缓冲。

实测记录：

| 写入内容 | 结果 |
|---|---|
| `scale-resolutions` 放 3840 × 2160 / 3200 × 1800 | 忽略，模式数不变 |
| 加 `dmdg` 键 | 模式数 +3，但全是普通分辨率 |
| 换成怪尺寸 2200 × 1238 | 出现，但 `pixelWidth == width`，非 HiDPI |
| 加 `scale-resolutions-4k`（系统里的新键） | 忽略 |
| 再加 `HiDPI` = true | 忽略 |
| 放面板装得下的 1280 × 720 / 960 × 540 | 出现，仍 `pixelWidth == width` |

结论：macOS 判断 HiDPI 的条件是固定的——帧缓冲必须达到逻辑分辨率的 2 倍，而 1440p 面板物理上只能输出 2560 × 1440。这条路在当前系统上走不通。

## 已知限制

1. 镜像模式：物理屏是虚拟屏的硬件镜像，因此不能再作为第二块独立桌面扩展。只接一块屏时无影响。
2. 刷新率：可选 144 / 120 / 90 / 75 / 60 / 50 / 30 Hz，默认 144 Hz，与面板原生刷新率一致。切换档位需要重建模式表，会出现一次短暂黑屏闪烁。
3. HDR、夜览、True Tone：在镜像关系下受虚拟屏能力集限制，可能与原生表现不同。
4. 帧缓冲上限 3840 × 2160：超过会被静默降级。1440p 逻辑分辨率加 2 倍渲染需要 5120 × 2880，做不到。
5. 系统升级风险：`CGVirtualDisplay` 是私有接口，未来版本可能改动。

## 实现要点

### 身份号必须稳定

`CGVirtualDisplay` 的身份 `(vendorID, productID, serialNum)` 会被 WindowServer 缓存能力集。同一身份一旦以超规格尺寸创建过并被降级，之后只能拿到降级尺寸。旧版本据此得出「每次重建要换一个新 serial」的结论，该结论已被实测推翻，代价很重。

WindowServer 每见到一个从未出现过的身份，就会做两件事：

1. 在 `/Library/Preferences/com.apple.windowserver.displays.plist` 的 `DisplayUUIDMappings_v3.UsedUUIDs` 中永久登记一个新的显示器 UUID；
2. 往 `/Library/ColorSync/Profiles/Displays` 注册一份 `HiDPI <w>x<h>-<UUID>.icc`。

这两个池子只增不减。旧版本在每次创建时执行 `_serialSalt += 16`，加上看门狗失败后销毁重建，两天内累积了 220 个 UUID 和 147 个 ICC 文件。后果是 `colorsyncd` 每次启动都要将它们全部重新注册一遍，CPU 占用达到 80%，整机失去响应后被看门狗强制重启。用户看到的现象是「电脑很卡，还会自己重启」。

正确做法是让 `serialNum` 由帧缓冲几何尺寸固定推导，同一块虚拟屏在所有创建和重建之间复用同一个身份。只有在怀疑身份被降级时才切换到下一个槽位；槽位总数固定为 4 个并循环复用，因此每个几何尺寸最多占用 4 个 UUID，始终有界。

### 模式表顺序

模式表末尾必须带一个「小一档」模式，否则系统会把 4K 当作非首选，退回 1080p。

### 状态读取

不能用本进程读取状态。主进程的 CoreGraphics 连接在显示配置被其他程序修改后会返回过期值，判断真实拓扑必须另起一个短命子进程（`--check`）向 WindowServer 查询。子进程放在后台队列执行，并带 3 秒硬超时。旧版在主线程上调用 `readDataToEndOfFile`，每 2.5 秒阻塞一次界面。

### 修复动作上限

每次重建虚拟屏都有让系统分配新 UUID 的风险，因此修复按「重连镜像 → 原身份重建 → 换身份重建」逐级升级，连续 3 次失败即停止并报错，交回用户处理。

重连镜像单独留了 3 次软重试（间隔 1.5 / 3 / 4.5 秒），不消耗重建预算。唤醒后头几次重连经常打空，那是 WindowServer 还没准备好，不该被算成修复失败。

### 睡眠、唤醒与锁屏

这是踩过坑的地方。早期版本只监听 `CGDisplayRegisterReconfigurationCallback`，没有电源和会话状态。macOS 唤醒时会连发一批显示配置回调，App 立刻去探活：此时物理屏还没起来、镜像被系统恢复成原生，探活必然报错。修复随即开始，三枪（1s / 2s / 4s 退避）全打在登录窗口还占着显示配置、密码还没输的窗口期——`CGCompleteDisplayConfiguration` 看着返回成功，实际不会落地。结果就是预算耗光、`stopObserving()`，弹窗被锁屏盖住，用户**输完密码进入桌面那一刻**才看到「自动修复连续失败 3 次」，而且 HiDPI 已经停手。

现在的做法：

1. 监听 `NSWorkspace` 的将睡眠 / 已唤醒 / 屏幕休眠 / 屏幕唤醒 / 会话切走 / 会话恢复，外加 `com.apple.screenIsLocked` / `screenIsUnlocked` 两条分布式通知。两个来源同时用，因为解锁通知有时会在屏幕仍锁着的时候冒出来（显示休眠再唤醒也会发一对），所以任何「恢复」动作都先查 `CGSessionCopyCurrentDictionary` 里的 `CGSSessionScreenIsLocked`，真锁着就继续等。
2. 睡眠、屏幕关闭、锁屏、会话切走期间 `isSuspended` 生效，探活和修复全部跳过；已经排队的重建在退避到点时也会被 `canRepairNow` 挡下。
3. 解锁后进入 4 秒静默期，然后只探一次活。修复预算在这里清零——正常的睡眠唤醒不该被算成修复失败。之前在连续失败后停过手的，也在这里重新开始监听。
4. 漏掉解锁通知也不会卡死：暂停期间挂一条 2 秒一次的轮询盯锁屏状态，最多 60 秒，期间系统通知一到就恢复。
5. 探活子进程会检查 `CGDisplayIsAsleep`，显示器睡着时直接返回 `asleep`，不参与任何判断。`.idle`（只剩虚拟屏自己）也要求连续两轮确认才释放虚拟屏，避免屏幕刚睡的瞬间被误判成「外接屏拔了」。

日志写在 `~/Library/Logs/HiDPI.log`（超过 256KB 转成 `.old`）。`NSLog` 在本 App 里只落 stderr，由 launchd 启动时直接丢弃，统一日志里查不到，所以额外补了这份文件。排查唤醒问题时先看它：正常序列是「收到系统通知 —— 系统睡眠」→「暂停自愈」→「恢复自愈（解锁），静默 4 秒」，中间不该出现 `重建虚拟屏`。

### 幂等

重复点击同一个菜单项不能触发重建。`apply()` 中原本的守卫写成 `guard newState != state || newState == .hidpi`，导致已处于 HiDPI 时再次点击会销毁重建，每点一次多一个身份。

### 显示变化监听

用 `CGDisplayRegisterReconfigurationCallback` 监听显示变化，比定时 fork 子进程准确且开销更低；再配一条间隔 15 秒的低频巡检，防止漏事件。

### 刷新率

- 「虚拟屏刷新率必须比物理屏略低」是错误的。早期版本据此只声明 60 和 120 两档，并写入文档。实测把 144 声明进模式表后，镜像关系下物理屏和虚拟屏都报 144.00 Hz，与 144 Hz 面板完全一致。硬件没有限制，只是模式表里没写那一档。
- HiDPI 模式只按模式表中最高的档位生成，且不出现在枚举结果里。`CGDisplayCopyAllDisplayModes` 对虚拟屏只列出 1:1 模式，真正的 HiDPI 模式查不到，只能从 `CGDisplayCopyDisplayMode` 读到当前生效的那一个。因此想切到 90 Hz 的 HiDPI，模式表中 3840 × 2160 只能保留 90 这一档。一次写入 144 / 120 / 90 / 60 全部档位，只会得到最高的那一档 HiDPI，其余档位退化为 1:1，切换后缩放丢失，界面会突然缩小到 4K 尺寸。
- 切换档位不能销毁重建，也不能依赖 `CGConfigureDisplayWithDisplayMode`。实测销毁虚拟屏后在同一个进程内重建必然失败，换身份槽位也只有前两次能成功，而 `CGConfigureDisplayWithDisplayMode` 因为枚举不到 HiDPI 模式，无法选中目标。唯一可行的方式是对同一个 `CGVirtualDisplay` 对象重新调用 `applySettings`，可以无限次来回切换，displayID 不变，HiDPI 保持，不产生新的 UUID 和 ICC。

### 进程退出

强制结束 App 会遗留虚拟屏。`kill -9` 不给 ARC 释放的机会，虚拟屏会成为孤儿一直挂到重启，同时继续占用它的 serial；下次启动用同一身份建屏会直接失败，`CGVirtualDisplay` 初始化返回 nil。因此：

1. 不要用 `kill -9` 关闭，正常退出或执行 `osascript -e 'quit app "HiDPI"'`；
2. App 自身有处理：建屏失败时自动切换到下一个身份槽位重试，最多 4 个。

### 登录项与签名

ad-hoc 签名变化后登录项会失效，但 `status` 仍报告正常。本 App 是 ad-hoc 签名的开发工具，每次 `build.sh` 都会产生新签名。BTM（Background Task Management）的登录项记录与签名绑定，签名变化后旧记录指向不存在的代码，而 `SMAppService.mainApp.status` 依旧返回 `.enabled`。按「已注册就跳过」的写法实现，会导致修改代码并重启后 App 不再自动启动。现在的做法是记录一份构建指纹（可执行文件 size 加 mtime），指纹变化时执行 unregister 加 register 重新登记。`sfltool dumpbtm | grep -A5 local.hidpi4k` 中 Generation 增长即表示重新登记过。

### 其他

- 必须连上 WindowServer：需要 `NSApplication` 才能获取显示器状态。
- 深度卸载不能删除自身：App 退出后由一个临时 bash 脚本等待 PID 消失，再执行 `rm -rf`。

## 目录结构

```
.
├── app/
│   ├── build.sh                     # 构建 / 安装
│   ├── Info.plist
│   ├── Sources/
│   │   ├── main.swift               # 入口 + --check 探活分支
│   │   ├── AppDelegate.swift
│   │   ├── StatusBarController.swift # 菜单栏与菜单
│   │   ├── VirtualDisplayController.swift # 虚拟屏生命周期 + 事件驱动自愈
│   │   ├── VirtualDisplayBridge.{h,m}  # CGVirtualDisplay 私有 API 封装 + 身份池 + 刷新率
│   │   ├── RefreshRates.swift        # 刷新率档位定义
│   │   ├── ColorSyncHygiene.swift    # 检测/清理残留 ColorSync 描述文件
│   │   ├── HelpWindowController.swift # 说明窗口（WKWebView）
│   │   ├── Uninstaller.swift
│   │   ├── Preferences.swift
│   │   ├── Log.swift                # ~/Library/Logs/HiDPI.log 文件日志
│   │   └── LegacyCleanup.swift      # 清理旧版 CLI 残留
│   └── Resources/
│       ├── help.html                # 说明页
│       └── AppIcon.icns
├── src/hidpi4k.m                    # CLI 版守护进程
├── install.sh / uninstall.sh        # CLI 版安装卸载
└── README.md
```

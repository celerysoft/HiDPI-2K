# AGENTS.md

面向在本仓库改代码的人（和 agent）。软件使用者请读 [README.md](README.md) —— 那里只讲怎么装、怎么用、有什么限制。

两者分工：**README 是产品说明书，AGENTS.md 是工程手册。** 实现细节、踩过的坑、调试方法一律写这里，不要塞回 README。

## 环境

- macOS 13.0+（`LSMinimumSystemVersion`），实测开发机为 Apple Silicon。
- 依赖只有系统自带的 `clang`、`swiftc`、`codesign`，无第三方包管理器。
- App 以 ad-hoc 签名分发，是开发工具，不走公证。

## 构建与验证

```bash
cd app
./build.sh              # 只构建，产物在 app/dist/HiDPI.app
./build.sh --install    # 构建 + 安装到 /Applications 并启动
```

`build.sh` 用 `set -euo pipefail`，`dist/` 每次全量清理重建。**不要**手工在里面加增量编译，代码量小（约 2000 行），全量只要 3 秒。

改完代码至少验证这三项，缺一项都不算改通：

1. `./build.sh` 退出码为 0，无 warning 级别的弃用报错；
2. `codesign --verify --verbose=2 dist/HiDPI.app` 报 `valid on disk` 且 `satisfies its Designated Requirement`；
3. 实际启动一次，确认菜单栏图标出现、切换 HiDPI 生效。涉及显示的改动必须在**真显示器**上验，`system_profiler SPDisplaysDataType` 能直接看到虚拟屏与镜像状态。

注意 `--install` 会 `pkill` 掉正在运行的旧版本。测试期间如果不需要替换 `/Applications` 里的正式版，用 `./build.sh` + `open dist/HiDPI.app`。

## 版本约定

语义化版本 `MAJOR.MINOR.PATCH`，tag 不带额外后缀描述：

| 变更类型 | 版本 | 例子 |
|---|---|---|
| 不兼容的行为或配置变更 | MAJOR | `v2.0.0` |
| 新功能，向后兼容 | MINOR | `v1.1.0` |
| 修 bug、文档、内部重构 | PATCH | `v1.1.1` |

```bash
git tag -a v1.1.0 -m "v1.1.0 — 一句话说明"
```

tag 名只允许 `v` + 三段数字。不要写 `v1.0-single-display` 这类带描述的 tag，描述放 `-m` 里。

发起 tag 的时机是**功能实测通过之后**，不是提交代码时。中途的小步提交留在 `main` 上，不要打 tag。

`CFBundleShortVersionString` 与 tag 保持一致：发版时同时改 `app/Info.plist` 的 `CFBundleShortVersionString`（三段式）和 `CFBundleVersion`（递增整数）。

当前版本线：

- `v1.0.0` — 单显示器基线。
- `v1.1.0` — 规划中：多显示器各自开启 1080p HiDPI。

## 提交规范

提交信息遵循 [Conventional Commits 1.0.0](https://www.conventionalcommits.org/zh-hans/v1.0.0/)，用中文书写。结构：

```
<type>[(scope)][!]: <描述>

[正文]

[脚注]
```

各段规则：

- **type** 必填，取 `feat` / `fix` / `docs` / `refactor` / `perf` / `test` / `build` / `ci` / `chore` / `style` 之一。
- **scope** 可选，写受影响的模块：`display`、`bridge`、`menu`、`build`、`docs`。改动跨多个模块就省略，不要写 `docs(docs)` 这种与 type 重复的 scope。
- **描述** 紧跟冒号加一个空格（`feat(display): 支持多显示器`），一句话说清做了什么，结尾不加句号。
- **正文** 可选，与描述之间空一行。按 **现象 / 定位 / 改法 / 验证 / 边界** 分节，按需取舍，别为了凑格式写空话。
- **脚注** 可选，与正文之间空一行。关联 issue 用 `Closes #123`，其他元信息用 `Token: value`。
- **不兼容变更**：type 后加 `!`（`feat(display)!: 更换配置存储格式`），并在脚注写 `BREAKING CHANGE: <影响与迁移方式>`。

一次提交只做一件事。多屏改造这类大改动拆成多个小提交，每个都保证能编译通过。不要写「WIP」「临时」「应该可以」。

示例：

```
fix(display): 唤醒后不再在登录窗口上重复修复

现象：睡眠唤醒后，用户输完密码进入桌面才看到「自动修复连续失败 3 次」。
定位：唤醒时系统连发一批显示配置回调，探活必然报错；三次重建预算全打在
锁屏期，此时 CGCompleteDisplayConfiguration 返回成功但不会落地。
改法：监听电源与会话通知，暂停期间跳过探活与修复；解锁后静默 4 秒再探
一次，并清零修复预算。
验证：合盖唤醒、显示器休眠、手动锁屏三种路径，日志中不再出现锁屏期间的
「重建虚拟屏」。
边界：解锁通知漏送达时靠 2 秒轮询兜底，最多 60 秒。
```

破坏性变更的写法：

```
feat(bridge)!: 虚拟屏身份改由物理屏标识参与推导

BREAKING CHANGE: 升级后首次启动会重新分配一次显示器 UUID，
旧的 residual ICC 需通过菜单「清理残留色彩描述文件」清除。
```

## 目录结构

```
.
├── app/
│   ├── build.sh                     # 构建 / 安装
│   ├── Info.plist
│   ├── Sources/
│   │   ├── main.swift               # 入口 + --check 探活分支
│   │   ├── AppDelegate.swift        # 生命周期
│   │   ├── StatusBarController.swift # 菜单栏与菜单
│   │   ├── VirtualDisplayController.swift # 虚拟屏生命周期 + 事件驱动自愈 + 探活子进程
│   │   ├── VirtualDisplayBridge.{h,m}  # CGVirtualDisplay 私有 API 封装 + 身份池 + 刷新率
│   │   ├── RefreshRates.swift        # 刷新率档位定义
│   │   ├── ColorSyncHygiene.swift    # 检测/清理残留 ColorSync 描述文件
│   │   ├── HelpWindowController.swift # 说明窗口（WKWebView）
│   │   ├── Uninstaller.swift
│   │   ├── Preferences.swift
│   │   ├── Log.swift                # ~/Library/Logs/HiDPI.log 文件日志
│   │   └── LegacyCleanup.swift      # 清理旧版 CLI 残留
│   └── Resources/
│       ├── help.html                # 说明页（面向用户，措辞要跟 README 一致）
│       └── AppIcon.icns
├── src/hidpi4k.m                    # CLI 版守护进程，已废弃，仅留档
├── install.sh / uninstall.sh        # CLI 版安装卸载，install 已废弃
└── README.md
```

## 架构

macOS 只在帧缓冲达到逻辑分辨率 2 倍及以上时提供 HiDPI。1440p 面板无法接收 4K 信号，所以用 `CGVirtualDisplay`（CoreGraphics 私有 API）建一块 3840 × 2160 虚拟屏并开 hiDPI，逻辑分辨率 1920 × 1080；再把物理屏以 hardware-mirror 方式镜像到虚拟屏，由 GPU 下采样。

```
应用按 1920 × 1080 逻辑绘制
      ↓
虚拟屏 3840 × 2160 帧缓冲（hiDPI = YES）
      ↓
GPU 硬件镜像 + 下采样
      ↓
面板 2560 × 1440 实际输出
```

虚拟屏是进程内对象：进程存在，HiDPI 存在；进程退出，显示器立刻回原生分辨率。没有驱动、不改系统文件、不碰 SIP。

三种状态共存于一个 `VirtualDisplayController`：虚拟屏（`bridge`）、镜像关系（`mirror()`）、自愈循环（`startObserving()` / `repair()`）。探活必须走子进程，见下。

## 关键约束

这些每一条都是踩坑换来的，改代码前先读完，别重犯。

### 身份号必须稳定

`CGVirtualDisplay` 的身份 `(vendorID, productID, serialNum)` 会被 WindowServer 缓存能力集。同一身份一旦以超规格尺寸创建过并被降级，之后只能拿到降级尺寸。

WindowServer 每见到一个从未出现过的身份，会做两件事：

1. 在 `/Library/Preferences/com.apple.windowserver.displays.plist` 的 `DisplayUUIDMappings_v3.UsedUUIDs` 永久登记一个新显示器 UUID；
2. 往 `/Library/ColorSync/Profiles/Displays` 注册一份 `HiDPI <w>x<h>-<UUID>.icc`。

这两个池子只增不减。旧版本每次创建执行 `_serialSalt += 16`，加上看门狗失败后销毁重建，两天内累积 220 个 UUID 和 147 个 ICC 文件，`colorsyncd` 启动时全部重注册，CPU 80%，整机冻死后被强制重启。用户看到的现象是「电脑很卡，还会自己重启」。

现行做法：`serialNum` 由帧缓冲几何尺寸固定推导，同一块虚拟屏在所有创建和重建之间复用同一身份；怀疑被降级时才切下一个槽位，槽位固定 4 个并循环复用，因此每个几何尺寸最多占用 4 个 UUID，始终有界。

改这块时留意：如果将来支持多显示器，身份推导要**把物理屏标识混进去**，否则两块同为 3840 × 2160 的虚拟屏会算出同一个身份。

### 模式表顺序

模式表末尾必须带一个「小一档」模式，否则系统会把 4K 当作非首选，退回 1080p。

### 探活必须在子进程里

不能用本进程读取状态。主进程的 CoreGraphics 连接在显示配置被其他程序修改后会返回过期值，判断真实拓扑必须另起一个短命子进程（`--check`）向 WindowServer 查询。子进程放在后台队列，带 3 秒硬超时。

旧版在主线程上调用 `readDataToEndOfFile`，每 2.5 秒阻塞一次界面。

### 修复动作上限

每次重建虚拟屏都有让系统分配新 UUID 的风险，因此修复按「重连镜像 → 原身份重建 → 换身份重建」逐级升级，连续 3 次失败即停止报错，交回用户处理。

重连镜像单独留 3 次软重试（间隔 1.5 / 3 / 4.5 秒），不消耗重建预算 —— 唤醒后头几次重连经常打空，那是 WindowServer 还没准备好，不该算修复失败。

### 睡眠、唤醒与锁屏

早期版本只监听 `CGDisplayRegisterReconfigurationCallback`，没有电源和会话状态。macOS 唤醒时连发一批显示配置回调，App 立刻探活：物理屏还没起来、镜像被系统恢复成原生，探活必然报错。修复三枪（1s / 2s / 4s 退避）全打在登录窗口还占着显示配置的窗口期 —— `CGCompleteDisplayConfiguration` 看着返回成功，实际不会落地。结果是预算耗光、`stopObserving()`，用户**输完密码进入桌面那一刻**才看到失败提示。

现行做法：

1. 监听 `NSWorkspace` 的将睡眠 / 已唤醒 / 屏幕休眠 / 屏幕唤醒 / 会话切走 / 会话恢复，外加 `com.apple.screenIsLocked` / `screenIsUnlocked` 两条分布式通知。两个来源同时用，因为解锁通知有时会在屏幕仍锁着的时候冒出来（显示休眠再唤醒也会发一对），所以任何「恢复」动作都先查 `CGSessionCopyCurrentDictionary` 里的 `CGSSessionScreenIsLocked`，真锁着就继续等。
2. 睡眠、屏幕关闭、锁屏、会话切走期间 `isSuspended` 生效，探活和修复全部跳过；已排队的重建到点也会被 `canRepairNow` 挡下。
3. 解锁后进入 4 秒静默期，然后只探一次活。修复预算在这里清零 —— 正常唤醒不该被算成修复失败。之前停过手的也在这里重新开始监听。
4. 漏掉解锁通知也不会卡死：暂停期间挂一条 2 秒一次的轮询盯锁屏状态，最多 60 秒，系统通知一到就恢复。
5. 探活子进程检查 `CGDisplayIsAsleep`，显示器睡着时返回 `asleep`，不参与判断。`.idle`（只剩虚拟屏自己）要求连续两轮确认才释放，避免屏幕刚睡时误判成「外接屏拔了」。

### 幂等

重复点同一个菜单项不能触发重建。`apply()` 中的守卫原本写 `guard newState != state || newState == .hidpi`，导致已处于 HiDPI 时再点会销毁重建，每点一次多一个身份。现在是纯 `guard newState != state`。

### 刷新率

- 「虚拟屏刷新率必须比物理屏略低」是**错的**。实测声明 144 后，镜像下物理屏和虚拟屏都报 144.00 Hz。早期据此只声明 60/120 两档并写进了文档，那只是代码里的选择。
- HiDPI 模式只按模式表**最高那一档**生成，且不出现在 `CGDisplayCopyAllDisplayModes` 的结果里，只能从 `CGDisplayCopyDisplayMode` 读到当前生效的那个。所以想切 90 Hz 的 HiDPI，模式表里 3840 × 2160 只能保留 90 这一档。一次写入 144/120/90/60 全部档位只会得到最高的那个 HiDPI，其余退化 1:1，切过去缩放丢失、界面突然缩到 4K 尺寸。
- 切档不能销毁重建，也不能靠 `CGConfigureDisplayWithDisplayMode`（枚举不到 HiDPI 模式，选不中目标）。实测销毁后在同进程内重建必然失败，换身份槽位也只有前两次能成。唯一可行方式是对同一个 `CGVirtualDisplay` 对象重新 `applySettings`，可无限次来回切，displayID 不变，HiDPI 保持，不产生新 UUID / ICC。

### 进程退出

`kill -9` 会遗留虚拟屏成为孤儿挂到重启，同时继续占用它的 serial，下次启动用同身份建屏直接失败（`CGVirtualDisplay` 初始化返回 nil）。所以不要用 `kill -9`，正常退出或 `osascript -e 'quit app "HiDPI"'`。App 自身有兜底：建屏失败时自动切下一个身份槽位，最多 4 个。

### 登录项与签名

ad-hoc 签名变化后登录项会失效，但 `SMAppService.mainApp.status` 仍报 `.enabled`。BTM 的登录项记录与签名绑定，签名变化后旧记录指向不存在的代码。按「已注册就跳过」实现会导致改代码重启后 App 不再自启。

现在的做法：记录构建指纹（可执行文件 size + mtime），指纹变化时 unregister + register 重新登记。`sfltool dumpbtm | grep -A5 local.hidpi4k` 里 Generation 增长即表示重新登记过。

### 深度卸载

不能删除自身。App 退出后由一个临时 bash 脚本等待 PID 消失，再 `rm -rf`。

### 必须连上 WindowServer

需要 `NSApplication` 才能获取显示器状态，因此 `main.swift` 里 `--check` 分支必须在 AppKit 初始化之前 `exit`。

## 实测结论：走不通的路

别重复尝试，这些都已经在 macOS 27 上验过。

**EDID override（RDM / SwitchResX 老教程）。** `/Library/Displays/Contents/Resources/Overrides` 依然存在，系统也依然读它，写入的自定义分辨率确实会出现在模式列表里。但 `scale-resolutions` 的语义已退化为「添加普通 1:1 分辨率」，不再产生 2 倍帧缓冲：

| 写入内容 | 结果 |
|---|---|
| `scale-resolutions` 放 3840 × 2160 / 3200 × 1800 | 忽略，模式数不变 |
| 加 `dmdg` 键 | 模式数 +3，但全是普通分辨率 |
| 换成怪尺寸 2200 × 1238 | 出现，但 `pixelWidth == width`，非 HiDPI |
| 加 `scale-resolutions-4k`（系统里的新键） | 忽略 |
| 再加 `HiDPI` = true | 忽略 |
| 放面板装得下的 1280 × 720 / 960 × 540 | 出现，仍 `pixelWidth == width` |

结论：macOS 判断 HiDPI 的条件固定 —— 帧缓冲必须是逻辑分辨率的 2 倍，而 1440p 面板物理上只能输出 2560 × 1440。这条路在当前系统上走不通。

**修改系统文件**（写入 `/System/Library/Displays/.../Overrides`）需要关闭 SIP 和 authenticated-root，Apple Silicon 还要进 DFU。代价远大于收益，不做。

## 调试

日志在 `~/Library/Logs/HiDPI.log`，超过 256 KB 转成 `.old`。

`NSLog` 在本 App 里只落 stderr，由 launchd 启动时直接丢弃，统一日志里查不到 —— 所以额外维护了这份文件日志。排查唤醒问题时先看它，正常序列是：

```
收到系统通知 —— 系统睡眠
暂停自愈（系统睡眠）
恢复自愈（解锁），静默 4 秒
```

中间不该出现「重建虚拟屏」。出现了就是有回调漏网。

查当前拓扑：

```bash
system_profiler SPDisplaysDataType        # 人眼确认虚拟屏与镜像
/Applications/HiDPI.app/Contents/MacOS/HiDPI --check   # 探活子进程的原始输出
```

查残留：

```bash
ls /Library/ColorSync/Profiles/Displays | grep HiDPI    # 累积的 ICC
defaults read /Library/Preferences/com.apple.windowserver.displays.plist | grep -c UsedUUIDs
```

## 已知限制

1. 镜像模式：物理屏是虚拟屏的硬件镜像，因此不能再作为第二块独立桌面扩展。只接一块屏时无影响。
2. 刷新率切换需要重建模式表，会出现一次短暂黑屏闪烁。
3. HDR、夜览、True Tone 在镜像关系下受虚拟屏能力集限制，可能与原生表现不同。
4. 帧缓冲上限 3840 × 2160，超过会被静默降级。1440p 逻辑分辨率加 2 倍渲染需要 5120 × 2880，做不到。
5. `CGVirtualDisplay` 是私有接口，系统升级可能改动。

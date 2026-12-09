# AGENTS.md

面向在本仓库修改代码的开发者与 agent。软件使用者请阅读 [README.md](README.md)，该文件只包含安装、使用与已知限制。

README 是产品说明书，AGENTS.md 是工程手册。实现细节、实测结论与调试方法写入本文件，不再写回 README。

## 文档与提交信息规范

编写、改写或审阅本项目文档（`README.md`、`AGENTS.md`、`app/Resources/help.html`）与 commit message 时，必须加载并遵循 `tech-doc-style-chinese` 技能。技能目录为 `~/.config/alma/skills/tech-doc-style-chinese`，入口文件为 `SKILL.md`。

适用规则要点：

- 一个段落承载一个信息点，源文件中一段一行，不在段落中间做硬换行。
- 中文与英文单词、阿拉伯数字、版本号、行内代码之间加一个半角空格；中文全角标点前后不加空格。
- 中文引号使用直角引号「」，嵌套引用使用『』。
- 默认不直接称呼读者，使用无主句或明确角色（开发者、实施人员）。
- 条件与风险写在动作之前；一个步骤包含一个主要动作，并写明动作对象。
- 同一概念使用同一首选术语，不为追求变化替换同义词。
- 不使用「兜底」「落地」「对齐」「赋能」「闭环」等空泛表达，改为写出具体机制。
- 不新增来源未提供的数字、时限、能力或结论；不确定性表达保持原样。

改写完成后运行检查器，要求 `error=0`、`warning=0`：

```bash
python3 ~/.config/alma/skills/tech-doc-style-chinese/scripts/lint_copy_rules.py \
    README.md AGENTS.md app/Resources/help.html
```

`style` 级提示需人工判断。`help.html` 中 CSS 字体名内的 ASCII 双引号属于误报，不修改。

`app/Resources/help.html` 面向软件使用者，措辞与 README 保持一致；实现细节只写入 AGENTS.md。

## 环境

- macOS 13.0 及以上（`LSMinimumSystemVersion`），开发机为 Apple Silicon。
- 依赖系统自带的 `clang`、`swiftc`、`codesign`，不使用第三方包管理器。
- App 以 ad-hoc 签名分发，属于开发工具，不进行公证。

## 构建与验证

```bash
cd app
./build.sh              # 只构建，产物位于 app/dist/HiDPI.app
./build.sh --install    # 构建并安装到 /Applications，随后启动
```

`build.sh` 启用 `set -euo pipefail`，每次全量清理并重建 `dist/`。代码量约 2000 行，全量构建约 3 秒，不引入增量编译。

代码改动完成后验证以下三项，缺少任一项不视为通过：

1. `./build.sh` 退出码为 0，且无弃用警告。
2. `codesign --verify --verbose=2 dist/HiDPI.app` 输出 `valid on disk` 与 `satisfies its Designated Requirement`。
3. 实际启动一次，确认菜单栏图标出现、切换 HiDPI 生效。涉及显示的改动必须在真实显示器上验证，`system_profiler SPDisplaysDataType` 可直接查看虚拟屏与镜像状态。

`--install` 会先终止正在运行的旧版本。测试期间若不替换 `/Applications` 中的正式版本，使用 `./build.sh` 构建后执行 `open dist/HiDPI.app`。

## 版本约定

采用语义化版本 `MAJOR.MINOR.PATCH`，tag 名不携带描述后缀。

| 变更类型 | 版本位 | 示例 |
|---|---|---|
| 不兼容的行为或配置变更 | MAJOR | `v2.0.0` |
| 新增功能，向后兼容 | MINOR | `v1.1.0` |
| 缺陷修复、文档、内部重构 | PATCH | `v1.1.1` |

```bash
git tag -a v1.1.0 -m "v1.1.0 — 一句话说明"
```

tag 名只允许 `v` 加三段数字。禁止使用 `v1.0-single-display` 一类带描述的 tag，描述写入 `-m`。

打 tag 的时机为功能实测通过之后，不在提交代码时打 tag。中途的小步提交留在 `main` 分支，不打 tag。

`CFBundleShortVersionString` 与 tag 保持一致。发版时同时修改 `app/Info.plist` 的 `CFBundleShortVersionString`（三段式）与 `CFBundleVersion`（递增整数）。

当前版本线：

- `v1.0.0`：单显示器基线。
- `v1.1.0`：规划中，多显示器各自开启 1080p HiDPI。

## 提交规范

提交信息遵循 [Conventional Commits 1.0.0](https://www.conventionalcommits.org/zh-hans/v1.0.0/)，使用中文书写，文风遵循本文件「文档与提交信息规范」一节。结构如下：

```
<type>[(scope)][!]: <描述>

[正文]

[脚注]
```

各段规则：

- **type** 必填，取 `feat`、`fix`、`docs`、`refactor`、`perf`、`test`、`build`、`ci`、`chore`、`style` 之一。
- **scope** 可选，填写受影响的模块：`display`、`bridge`、`menu`、`build`、`docs`。改动跨多个模块时省略 scope，不使用 `docs(docs)` 这类与 type 重复的 scope。
- **描述** 冒号后接一个空格，结尾不加句号，一句话说明本次改动的结果。
- **正文** 可选，与描述之间空一行。按「现象、定位、改法、验证、边界」分节，按需取舍，不填充无信息量的内容。
- **脚注** 可选，与正文之间空一行。关联 issue 使用 `Closes #123`，其他元信息使用 `Token: value`。
- **不兼容变更**：type 后加 `!`（`feat(display)!: 更换配置存储格式`），并在脚注写 `BREAKING CHANGE: <影响与迁移方式>`。

一次提交只做一件事。多屏改造一类的大改动拆分为多个提交，每个提交均保证可编译。禁止写入「WIP」「临时」「应该可以」等占位描述。

示例：

```
fix(display): 唤醒后不再在登录窗口上重复修复

现象：睡眠唤醒后，用户输入密码进入桌面才看到「自动修复连续失败 3 次」。
定位：唤醒时系统连续发出多个显示配置回调，此时探活必然报错；三次重建预算全部
作用于锁屏期间，而 CGCompleteDisplayConfiguration 在该阶段返回成功但不生效。
改法：监听电源与会话通知，暂停期间跳过探活与修复；解锁后静默 4 秒再探活一次，
并清零修复预算。
验证：合盖唤醒、显示器休眠、手动锁屏三条路径，日志中不再出现锁屏期间的
「重建虚拟屏」。
边界：解锁通知未送达时，由间隔 2 秒的轮询补充检测，最长 60 秒。
```

不兼容变更的写法：

```
feat(bridge)!: 虚拟屏身份改由物理屏标识参与推导

BREAKING CHANGE: 升级后首次启动会重新分配一次显示器 UUID，
遗留的 ICC 描述文件需通过菜单「清理残留色彩描述文件」清除。
```

## 目录结构

```
.
├── app/
│   ├── build.sh                     # 构建与安装
│   ├── Info.plist
│   ├── Sources/
│   │   ├── main.swift               # 入口与 --check 探活分支
│   │   ├── AppDelegate.swift        # 生命周期
│   │   ├── StatusBarController.swift # 菜单栏与菜单
│   │   ├── VirtualDisplayController.swift # 协调者：进程级资源、电源与会话状态、探活子进程
│   │   ├── DisplayUnit.swift         # 一屏一套：单个物理屏的虚拟屏生命周期与自愈
│   │   ├── VirtualDisplayBridge.{h,m}  # CGVirtualDisplay 私有 API 封装、身份池、刷新率
│   │   ├── RefreshRates.swift        # 刷新率档位定义
│   │   ├── ColorSyncHygiene.swift    # 检测与清理残留 ColorSync 描述文件
│   │   ├── HelpWindowController.swift # 说明窗口（WKWebView）
│   │   ├── Uninstaller.swift
│   │   ├── Preferences.swift
│   │   ├── Log.swift                # ~/Library/Logs/HiDPI.log 文件日志
│   │   └── LegacyCleanup.swift      # 清理旧版 CLI 残留
│   └── Resources/
│       ├── help.html                # 说明页，面向软件使用者
│       └── AppIcon.icns
├── src/hidpi4k.m                    # CLI 版守护进程，已废弃，仅留档
├── install.sh / uninstall.sh        # CLI 版安装卸载脚本，install.sh 已废弃
└── README.md
```

## 架构

macOS 仅在帧缓冲达到逻辑分辨率 2 倍及以上时提供 HiDPI 模式。1440p 面板无法接收 4K 信号，因此由 `CGVirtualDisplay`（CoreGraphics 私有 API）创建一块 3840 × 2160 虚拟屏并开启 hiDPI，逻辑分辨率为 1920 × 1080；再将物理屏以 hardware-mirror 方式镜像到虚拟屏，由 GPU 完成下采样。

```
应用按 1920 × 1080 逻辑绘制
      ↓
虚拟屏 3840 × 2160 帧缓冲（hiDPI = YES）
      ↓
GPU 硬件镜像与下采样
      ↓
面板 2560 × 1440 实际输出
```

虚拟屏是进程内对象：进程存在时 HiDPI 生效，进程退出后显示器立即回到原生分辨率。方案不含驱动，不修改系统文件，不关闭 SIP。

代码按「每屏一套控制器」分层：

- `DisplayUnit` 管一块物理屏：它自己的 `VirtualDisplayBridge`、镜像关系、`state`、`lastError`、修复预算（`brokeStreak`、`consecutiveRebuilds`、`softMirrorRetries`）。单元不注册任何回调，也不感知电源状态。
- `VirtualDisplayController` 管进程级资源：显示变化回调、探活子进程、15 秒兜底巡检、电源与会话通知、唤醒静默期。它通过 `DisplayUnitHost` 协议给单元提供 `DisplaysGate`（现在能不能动手）并接收单元上报的动作请求。菜单只与控制器交互。

当前版本仍是单显示器行为：`ensureActiveUnit()` 只认领像素面积最大的一块物理屏，其余忽略。单元集合、探活协议、身份推导尚未扩展到多屏，见「多显示器改造」。

状态判断必须通过子进程完成，原因见「探活必须使用子进程」。

## 关键约束

以下约束均来自实测，修改代码前需完整阅读。

### 显示器身份必须稳定

`CGVirtualDisplay` 的身份 `(vendorID, productID, serialNum)` 会被 WindowServer 缓存能力集。同一身份一旦以超出规格的尺寸创建过并被降级，后续只能获得降级后的尺寸。

WindowServer 每遇到一个未出现过的身份，执行两项操作：

1. 在 `/Library/Preferences/com.apple.windowserver.displays.plist` 的 `DisplayUUIDMappings_v3.UsedUUIDs` 中永久登记一个新的显示器 UUID。
2. 向 `/Library/ColorSync/Profiles/Displays` 注册一份 `HiDPI <w>x<h>-<UUID>.icc`。

这两处记录只增不减。旧版本在每次创建时执行 `_serialSalt += 16`，并在看门狗判定失败后销毁重建，两天内累积 220 个 UUID 与 147 个 ICC 文件。`colorsyncd` 启动时需重新注册全部记录，CPU 占用达到 80%，整机失去响应后被看门狗强制重启。可观察到的现象是「电脑很卡，还会自己重启」。

现行做法：`serialNum` 由帧缓冲几何尺寸固定推导，同一块虚拟屏在全部创建与重建之间复用同一身份。仅在确认身份被降级时切换到下一个槽位。槽位固定为 4 个并循环复用，因此每个几何尺寸最多占用 4 个 UUID。

支持多显示器时，身份推导必须将物理屏标识纳入计算，否则两块同为 3840 × 2160 的虚拟屏会得到相同身份。

### 模式表顺序

模式表末尾必须包含一个「小一档」模式。缺少该项时，系统将 4K 视为非首选模式，退回 1080p。

### 探活必须使用子进程

状态不能由本进程读取。主进程的 CoreGraphics 连接在显示配置被其他程序修改后会返回过期值，判断真实拓扑必须另起一个短命子进程（`--check`）向 WindowServer 查询。子进程放在后台队列执行，并设置 3 秒硬超时。

旧版在主线程调用 `readDataToEndOfFile`，每 2.5 秒阻塞一次界面。

### 修复动作上限

每次重建虚拟屏都存在让系统分配新 UUID 的风险，因此修复按「重连镜像、原身份重建、换身份重建」逐级升级，连续 3 次失败后停止并报错，交由用户处理。

重连镜像单独设置 3 次软重试，间隔为 1.5、3、4.5 秒，不消耗重建预算。唤醒后前几次重连经常失败，原因是 WindowServer 尚未准备完成，该情况不计为修复失败。

### 睡眠、唤醒与锁屏

早期版本只监听 `CGDisplayRegisterReconfigurationCallback`，未处理电源与会话状态。macOS 唤醒时连续发出多个显示配置回调，App 随即探活，此时物理屏尚未就绪、镜像已被系统恢复为原生模式，探活必然报错。修复动作按 1、2、4 秒退避执行三次，全部落在登录窗口仍占用显示配置的时段，`CGCompleteDisplayConfiguration` 返回成功但不生效。结果是修复预算耗尽并调用 `stopObserving()`，用户在输入密码进入桌面后才看到失败提示。

现行做法：

1. 监听 `NSWorkspace` 的系统睡眠、系统唤醒、屏幕休眠、屏幕唤醒、会话切走、会话恢复事件，同时监听 `com.apple.screenIsLocked` 与 `screenIsUnlocked` 两条分布式通知。两个来源同时使用，因为解锁通知有时在屏幕仍锁定时发出（显示休眠再唤醒也会发出一对）。任何恢复动作先检查 `CGSessionCopyCurrentDictionary` 中的 `CGSSessionScreenIsLocked`，屏幕仍锁定时继续等待。
2. 系统睡眠、屏幕关闭、锁屏、会话切走期间 `isSuspended` 生效，探活与修复全部跳过；已排队的重建在退避到点时由 `canRepairNow` 拦截。
3. 解锁后进入 4 秒静默期，随后仅探活一次，并在此时清零修复预算。正常的睡眠唤醒不计为修复失败。此前因连续失败停止监听的情况，也在此处恢复监听。
4. 解锁通知未送达时不会长期停留于暂停状态：暂停期间启动间隔 2 秒的轮询检查锁屏状态，最长 60 秒，系统通知到达后立即恢复。
5. 探活子进程检查 `CGDisplayIsAsleep`，显示器处于睡眠状态时返回 `asleep`，不参与判断。`.idle`（仅剩虚拟屏自身）要求连续两轮确认后才释放虚拟屏，避免屏幕刚进入睡眠时被误判为「外接屏已拔出」。

### 幂等

重复选择同一个菜单项不得触发重建。`apply()` 中的守卫原本写作 `guard newState != state || newState == .hidpi`，导致已处于 HiDPI 时再次选择会销毁并重建虚拟屏，每次多占用一个显示器身份。现为 `guard newState != state`。

### 刷新率

- 「虚拟屏刷新率必须低于物理屏」的说法不成立。实测声明 144 Hz 后，镜像关系下物理屏与虚拟屏均报告 144.00 Hz。早期版本据此只声明 60 与 120 两档并写入文档，该限制来自代码选择而非硬件能力。
- HiDPI 模式仅按模式表中的最高档位生成，且不出现在 `CGDisplayCopyAllDisplayModes` 的结果中，只能通过 `CGDisplayCopyDisplayMode` 读取当前生效的模式。因此切换至 90 Hz 的 HiDPI 时，模式表中的 3840 × 2160 只能保留 90 Hz 一档。同时写入 144、120、90、60 全部档位时只会得到最高档的 HiDPI，其余档位退化为 1:1，切换后缩放丢失，界面缩小到 4K 尺寸。
- 切换档位不能销毁重建，也不能通过 `CGConfigureDisplayWithDisplayMode` 完成，因为该接口枚举不到 HiDPI 模式，无法选中目标模式。实测销毁后在同一进程内重建必然失败，切换身份槽位也只有前两次成功。唯一可行的方式是对同一个 `CGVirtualDisplay` 对象重新调用 `applySettings`，可无限次来回切换，displayID 不变，HiDPI 保持，不产生新的 UUID 与 ICC。

### 进程退出

`kill -9` 会使虚拟屏成为孤儿对象并保留至系统重启，同时继续占用其 serial。下次启动使用同一身份创建虚拟屏时初始化返回 nil，创建失败。关闭 App 应使用正常退出或 `osascript -e 'quit app "HiDPI"'`。App 自身也有处理：建屏失败时自动切换至下一个身份槽位重试，最多 4 个。

### 登录项与签名

ad-hoc 签名变化后登录项失效，但 `SMAppService.mainApp.status` 仍返回 `.enabled`。BTM 的登录项记录与签名绑定，签名变化后旧记录指向不存在的代码。按「已注册则跳过」实现时，修改代码并重启后 App 不再自动启动。

现行做法：记录构建指纹（可执行文件 size 与 mtime），指纹变化时执行 unregister 与 register 重新登记。`sfltool dumpbtm | grep -A5 local.hidpi4k` 中 Generation 增长表示已重新登记。

### 深度卸载

深度卸载不能删除自身。App 退出后由临时 bash 脚本等待 PID 消失，再执行 `rm -rf`。

### 依赖 WindowServer 连接

获取显示器状态需要 `NSApplication`，因此 `main.swift` 中 `--check` 分支必须在 AppKit 初始化之前执行 `exit`。

## 多显示器改造

结论先写在这里：**多屏方案尚未验证，且当前这台机器在「两块外接屏同时在线」时就有系统级故障，与 App 无关。** 打开多屏前必须先解决或绕过该故障。

### 已确认：故障与 App 无关

2026-12-09 15:10 首次暴露：单屏 HiDPI 运行中接入第二台显示器（DELL U2515H，2560 × 1440），整机失去响应，拔屏后恢复。后续做了 5 轮对照实验：

| 条件 | ColorSync 查询 | 结果 |
|---|---|---|
| 单屏 S2721DGF，144 Hz | 10 分钟 8 次 | 正常 |
| 单屏 U2515H，60 Hz | 0 次 / 分钟 | 正常 |
| 双屏 + HiDPI 虚拟屏运行 | 约 24 次 / 分钟 | 失去响应 |
| 双屏，App 已退出、虚拟屏已释放 | 24 次 / 分钟 | 循环仍在 |
| 双屏，HiDPI.app 深度卸载、ICC 清空 | 60 次 / 分钟 | 循环仍在 |
| 双屏，两屏统一 60 Hz | 60 次 / 分钟 | 循环仍在 |

结论：触发条件只是**两块外接屏同时在线**，与分辨率、刷新率、HiDPI、ICC 均无关。App 退出、App 深度卸载、ICC 文件清空之后循环照旧，因此它不是本 App 引起的。

故障特征（可直接用于判断复现）：

- `colorsync.useragent` 约 59%、`colorsyncd` 约 41%，合计吃满一个核心；
- ColorSync 循环周期严格固定为 5.05 秒，子请求间隔按 `0.84 / 1.53 / 0.67 / 2.01` 秒四拍重复，误差在毫秒级；
- `colorsync.useragent` 采样热点集中在 `__CFBinaryPlistCreateObjectFiltered`，即反复解析同一份二进制 plist；
- WindowServer 在双屏下会反复重新生成显示模式表（每次 67 行 `Skip mode`），并可能出现 `kCGSDisplayDisplaySystemStateChanged` 风暴（一秒 125 条，seed 不变）；
- 拔掉任一块屏后数秒内自行恢复，CPU 归零，无需重启。

### 已排除的假设

| 假设 | 测试方式 | 结论 |
|---|---|---|
| ICC 池污染（老版本事故复发） | 查 `HiDPI *.icc` 数量与 `UsedUUIDs` | 4 个 ICC、40 条 UUID，没有堆积，不成立 |
| App 的修复逻辑在打转 | 查 `~/Library/Logs/HiDPI.log` | 该时段无「重建虚拟屏」记录，不成立 |
| 探活子进程产生副作用 | `--check` 连跑 5 次，统计 `WillReconfigure` | 计数保持 0，纯只读，不成立 |
| 第三方显示工具争抢镜像 | 查进程与 `BetterDisplay` 日志 | 系统内无此类进程，不成立 |
| 刷新率不一致 | 两屏统一到 60 Hz | 周期不变，只是子请求从 4 段变 5 段，不成立 |
| ICC 文件冲突 | 比对两份 `DELL S2721DGF*.icc` | 均为系统生成的 10 tag 通用描述文件，仅 UUID 不同，不成立 |

### 端口拓扑

`ioreg -lw0` 中可确认：

- 外接显示管道为 `dispext0,t8152` 与 `dispext1,t8152`，即支持两块外接屏。
- 内置 HDMI 口由 `dp2hdmi-gpio0`（`AppleARMIODevice`，`device_type = "dp2hdmi-gpio"`）驱动，**DP→HDMI 转换在机器内部**，不在线材里。因此接在该口的显示器会报告 `"Transport" = {"Upstream"="DP","Downstream"="HDMI"}`，这是正常现象，不代表用了外接转接器。
- 该路显示器 EDID UUID 为 `10AC72D0-…`（Dell = `10AC`，U2515H 产品号 = `72D0`）。

### 用户级显示布局的残骸

`~/Library/Preferences/ByHost/com.apple.windowserver.displays.<UUID>.plist` 存储每个用户保存过的显示配置，键为 `DisplaySets/Configs`。每次显示拓扑变化都会**追加**一条配置，从不回收。

2026-12-09 检查一台经历过旧版 UUID 风暴的机器，该文件累积了 **34 份配置**，引用的显示器 UUID 中约 24 个已不存在（对应虚拟屏销毁后的孤儿身份），其中一份配置甚至列了 **9 块显示器**，原点一直排到 13440。

删除该文件并重新登录后，实测结果：

| 指标 | 清理前 | 清理后 |
|---|---|---|
| `Generating modes`（2 分钟） | 12 次 | **0** |
| `Skip mode`（2 分钟） | 804 条 | **0** |
| `DisplaySystemStateChanged` 风暴 | 一秒 125 条 | **0** |
| WindowServer CPU | 40% 至 54% | 回落到常态 |
| 系统响应（`osascript` 计数进程） | 几乎无响应 | 0.28 秒 |
| ColorSync 循环 | 24 次 / 分钟 | 12 次 / 分钟 |

结论：**「整机完全无法操作」由这份残骸引起**，表现为 WindowServer 反复重枚举模式表并爆发通知风暴。清理后该症状消失，系统恢复可用。

但 ColorSync 的 5.05 秒循环**并未消失**，只是频率减半，`colorsync.useragent` 与 `colorsyncd` 仍合计占用约一个核心。这是与该残骸独立的另一个问题，详见下一节。

卸载缺口：确认 `Uninstaller.swift` 目前**没有**处理这个文件，深度卸载后残骸会保留。补这一步时需注意，该文件同时保存用户的合法显示布局（单屏、投影、临时拔插等），不能整体删除，应只移除引用了虚拟屏身份的条目，并在改动前备份。

该文件由 WindowServer 在内存中持有，**删除文件本身不会立即生效**：实测删掉后循环照旧，`plist` 也不会被重建，因为 WindowServer 只在注销或重启时才落地。

### 两个独立问题

排查过程中曾把两个现象混为一谈，实际是两条独立的成因，证据分辨清晰地指向不同处理方式：

| 现象 | 成因 | 影响 | 处理 |
|---|---|---|---|
| WindowServer 反复重枚举模式表、通知风暴 | 用户级显示布局残骸（34 份历史配置） | 整机无响应 | 清理 `ByHost` 下的显示布局，重新登录 |
| ColorSync 每 5.05 秒重建一次设备描述文件 | 未定位，双屏下必现 | 持续占用约一个核心 | 尚未解决 |

第二项的特征：周期严格 5.05 秒，`colorsync.useragent` 热点栈集中在 `__CFBinaryPlistCreateObjectFiltered`；单屏时为 0 次 / 分钟，双屏时稳定 12 至 24 次 / 分钟；调整分辨率、统一刷新率、更换端口均无效。

### 待验证方向

「线材性能不足」这个流行说法缺少证据支持：同一根 HDMI 线单独带 U2515H 跑 2560 × 1440 @ 60 Hz 完全正常，如果真的带宽不足，单屏就该出问题。

已验证并排除的维度：

- 端口：内置 HDMI 与两条 USB-C → HDMI 均复现；
- 刷新率：两块屏统一到 60 Hz 无效；
- 分辨率：2560 × 1440 与 1920 × 1080 混合无效；
- ICC 文件冲突：两份 `DELL S2721DGF*.icc` 均为系统生成的通用描述文件，仅 UUID 不同；
- 布局残骸：清理后 ColorSync 循环仍在，只是频率减半；
- 微信输入法：`WeType` 进程全部退出后查询次数与 CPU 无变化（11 至 12 次 / 分钟、59.8% 至 59.5%）；
- 卡住的 App：退出 `System Settings` 与 `Activity Monitor` 后同样无变化；
- 通用控制：关闭后重接副屏，卡顿立即复现；
- 动态视频壁纸：终止 `WallpaperAerialsExtension` 后三分钟实测仍为 12 次 / 分钟、59.6% 至 60.0%；
- 扩展桌面与镜像：切到硬件镜像后查询次数反而升到 14 至 23 次 / 分钟，说明与拓扑模式无关；
- `launchd` 定时任务：全部 `StartInterval` 中没有 5 秒级别的条目。

补充观察：`killall colorsyncd colorsync.useragent colorsync.displayservices` 之后进程会立刻重启并回到 59% + 41%，说明存在持续的外部触发源，不是进程内部的累积错误。

### 连续互通（Continuity）的嫌疑

`ContinuityCaptureAgent` 每分钟输出约 470 条日志，内容是持续发现「远程显示设备」：

```
RPRemoteDisplayDevice, AltDSID '…', IDS '…', CC 5,
SF 0x880382 < BLE Personal DuetSync WiFiP2P Owner ApplePay >
```

实测同一 Apple ID 下有 **2 个** 这样的设备被发现，`RPRemoteDisplayDevice` 的出现频率约为每 5 秒一次，与 ColorSync 的节拍一致。上层框架为 `com.apple.CMContinuityCapture` 与 `Rapport`，也就是通用控制与 Sidecar 所用的那一套。

同时确认这台 Mac mini 的显示管道只有 `disp0` + `dispext0` + `dispext1`，即**内置 1 路加外接 2 路**，当前两块外接屏已经把两个外接管道占满。若通用控制尝试再挂一块远程显示，将没有可用管道，这与「每 5 秒重试一次」的现象吻合。此解释目前**只是假设，未获证实**。

验证尝试与结果：

| 操作 | 结果 |
|---|---|
| `kill -TERM` 该 agent | launchd 立刻重新拉起，ColorSync 无变化 |
| `launchctl disable gui/<uid>/com.apple.cmio.ContinuityCaptureAgent` | 返回成功，但进程仍被拉起（另有 system 域任务） |
| `pkill` 配合上述 disable | agent 重启窗口内 CPU 短暂回落到 0.1% / 0.0%，随后三分钟内稳定回到 59% 与 12 次 / 分钟 |

结论：无法通过 CLI 有效验证。要证伪或证实，需要在系统设置里关闭「通用控制」，或临时关闭蓝牙（`bluetoothd` 正在持续做 BLE 扫描，Rapport 的发现依赖它）。注意本机鼠标为蓝牙连接的 Logitech Lift，关闭蓝牙会同时失去鼠标。

### 一项待核实的线索

`CGDisplayCopyColorSpace` 对 S2721DGF 返回的色彩空间没有名字，而 U2515H 返回 `kCGColorSpaceSRGB`。同时 `ColorSyncDeviceCopyDeviceInfo` 显示两块屏都未在 ColorSync 中登记。

但日志中每次重建都报 `succeeded`，且 ICC 文件的 mtime 在 12 秒内从 `16:45:41` 前进到 `16:45:52`，说明循环是「反复成功重建」而非「失败重试」。因此「色彩空间为空」是否能作为根因证据，尚未确认；对 HDR 显示器而言无名色彩空间也可能是正常表现。

### 剩余待测

1. 把壁纸从动态视频换成静态图片。终止 `WallpaperAerialsExtension` 无效，但 `WallpaperAgent` 仍会对每块屏查询，换成静态图能验证「壁纸渲染是否为请求方」。
2. 安全模式启动，或新建一个临时用户登录，用于判断是否第三方 agent 参与。这是目前唯一还没做过的隔离手段。
3. 把 U2515H 改接 USB-C → DP 线，S2721DGF 接内置 HDMI，交换两屏的端口路径。

判定依据统一为 ColorSync 查询频率（正常应为 0 至个位数每分钟）与 `Skip mode` 行数，不看主观卡顿感受。

排查过程中有一项曾经的判断需要更正：早期怀疑「旧 Mac 仍接在同一台显示器上」，但该机器早已拔线，当时的依据来自记忆而非现场证据。`ioreg` 中出现的 `VIA Labs` USB Hub 是显示器内置的集线器，与主机无关。

### 改造前必须遵守的两条

- 身份推导要混入物理屏稳定身份（`CGDisplayCreateUUIDFromDisplayID`，已由 `VirtualDisplayController.identity(of:)` 提供）。两块同为 3840 × 2160 的虚拟屏如果只按几何尺寸推导 `serialNum`，会算出同一个身份。
- 探活子进程要按显示器分别报告结论，并把每块屏的期望尺寸一起传下去。当前 `--check` 只认一个 `HiDPITarget.framebufferSize`，且「任意一块屏镜像正确」就返回 `ok`，多屏下会漏报。

## 实测结论：不可行方案

以下方案均已在 macOS 27 上验证，不需要重复尝试。

**EDID override（RDM 与 SwitchResX 早期教程）。** `/Library/Displays/Contents/Resources/Overrides` 仍然存在，系统仍会读取，写入的自定义分辨率确实出现在模式列表中。但 `scale-resolutions` 的语义已退化为「添加普通 1:1 分辨率」，不再产生 2 倍帧缓冲。

| 写入内容 | 结果 |
|---|---|
| `scale-resolutions` 放 3840 × 2160 / 3200 × 1800 | 忽略，模式数量不变 |
| 增加 `dmdg` 键 | 模式数量加 3，全部为普通分辨率 |
| 改为 2200 × 1238 | 出现，但 `pixelWidth == width`，非 HiDPI |
| 增加 `scale-resolutions-4k`（系统中的新键） | 忽略 |
| 再增加 `HiDPI` = true | 忽略 |
| 放入面板支持的 1280 × 720 / 960 × 540 | 出现，仍为 `pixelWidth == width` |

结论：macOS 判断 HiDPI 的条件固定，帧缓冲必须是逻辑分辨率的 2 倍。1440p 面板物理上只能输出 2560 × 1440，该方案在当前系统上不可行。

**修改系统文件**（写入 `/System/Library/Displays/.../Overrides`）需要关闭 SIP 与 authenticated-root，Apple Silicon 还需进入 DFU。代价大于收益，不采用。

## 调试

日志位于 `~/Library/Logs/HiDPI.log`，超过 256 KB 时转为 `.old`。

`NSLog` 在本 App 中只写入 stderr，由 launchd 启动时丢弃，统一日志中无法查到，因此额外维护了该文件日志。排查唤醒问题时优先查看该日志，正常序列为：

```
收到系统通知 —— 系统睡眠
暂停自愈（系统睡眠）
恢复自愈（解锁），静默 4 秒
```

该序列中不应出现「重建虚拟屏」。出现即表示存在未被拦截的回调。

查看当前拓扑：

```bash
system_profiler SPDisplaysDataType        # 确认虚拟屏与镜像状态
/Applications/HiDPI.app/Contents/MacOS/HiDPI --check   # 探活子进程的原始输出
```

查看残留记录：

```bash
ls /Library/ColorSync/Profiles/Displays | grep HiDPI    # 累积的 ICC 描述文件
defaults read /Library/Preferences/com.apple.windowserver.displays.plist | grep -c UsedUUIDs
```

## 已知限制

1. 镜像模式：物理屏是虚拟屏的硬件镜像，不能同时作为独立的第二桌面扩展。仅连接一块屏时无影响。
2. 切换刷新率需要重建模式表，会出现一次短暂黑屏闪烁。
3. HDR、夜览、True Tone 在镜像关系下受虚拟屏能力集限制，表现可能与原生模式不同。
4. 帧缓冲上限为 3840 × 2160，超出时系统会静默降级。1440p 逻辑分辨率搭配 2 倍渲染需要 5120 × 2880 帧缓冲，超出上限。
5. `CGVirtualDisplay` 为私有接口，系统升级可能变更。

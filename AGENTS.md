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
./build.sh              # 只构建，产物位于 app/dist/HiDPI 2K.app
./build.sh --install    # 构建并安装到 /Applications，随后启动
```

`build.sh` 启用 `set -euo pipefail`，每次全量重建。代码量约 2500 行，全量构建约 6 秒，不引入增量编译。

两种模式的产物位置不同：不带参数时落在 `app/dist/`；带 `--install` 时在 `mktemp -d` 出的临时目录里组装，用 `ditto` 复制到 `/Applications`，退出时由 `trap` 删除临时目录。安装模式不再在仓库里留副本，`app/dist/` 也不参与该流程。

代码改动完成后验证以下三项，缺少任一项不视为通过：

1. `./build.sh` 退出码为 0，且无弃用警告。
2. `codesign --verify --verbose=2 "dist/HiDPI 2K.app"` 输出 `valid on disk` 与 `satisfies its Designated Requirement`（`--install` 模式下构建脚本已自检同一项，看输出即可）。
3. 实际启动一次，确认菜单栏图标出现、切换 HiDPI 生效。涉及显示的改动必须在真实显示器上验证，`system_profiler SPDisplaysDataType` 可直接查看虚拟屏与镜像状态。

`--install` 会先终止正在运行的旧版本。测试期间若不替换 `/Applications` 中的正式版本，使用 `./build.sh` 构建后执行 `open "dist/HiDPI 2K.app"`。

## 版本约定

采用语义化版本 `MAJOR.MINOR.PATCH`，tag 名不携带描述后缀。

当前处于 `0.x` 阶段，对外部使用者尚未形成稳定契约。按语义化版本规范，`0.x` 期间任何变更都可能破坏兼容，因此版本位这样取：

| 变更类型 | 版本位 | 示例 |
|---|---|---|
| 不兼容的行为或配置变更 | MINOR | `v0.2.0` |
| 新增功能 | MINOR | `v0.2.0` |
| 缺陷修复、文档、内部重构 | PATCH | `v0.1.1` |

`0.x` 阶段没有 MAJOR 位，破坏性变更进 MINOR，与新增功能同一位。提交信息仍按约定带 `!` 与 `BREAKING CHANGE` 脚注说明影响与迁移方式，两者不冲突：脚注描述改了什么，版本位只记录进位。第一次被外部依赖时再进 `v1.0.0`。

```bash
git tag -a v0.1.0 -m "v0.1.0 — 一句话说明"
```

tag 名只允许 `v` 加三段数字。禁止使用 `v0.1-single-display` 一类带描述的 tag，描述写入 `-m`。

打 tag 的时机为功能实测通过之后，不在提交代码时打 tag。中途的小步提交留在 `main` 分支，不打 tag。

`CFBundleShortVersionString` 与 tag 保持一致。发版时同时修改 `app/Info.plist` 的 `CFBundleShortVersionString`（三段式）与 `CFBundleVersion`（递增整数）。

当前版本线：

- `v0.0.1`：单显示器基线，仓库初始化时的状态。
- `v0.1.0`：多显示器各自开启 1080p HiDPI；应用更名为 HiDPI 2K，bundle ID 改为 `local.hidpi2k`；移除色彩描述文件冻结功能。不兼容变更见提交 `08d3e61` 的 `BREAKING CHANGE` 脚注。
- `v0.1.1`：系统改写显示器 UUID 后沿用原单元与盐值，不再重复创建虚拟屏。
- `v0.2.0`：优先使用系统原生分数 HiDPI 档位，面板没有原生档位时才建虚拟屏；原生路径支持切换刷新率，档位偏好分两套；深度卸载可恢复原始分辨率。
- `v0.2.1`：移除废弃的 CLI 守护进程源码与安装卸载脚本，新增 Claude Code 适配入口。无行为变更。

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
│   │   ├── main.swift               # 入口与 --check、--native 只读分支
│   │   ├── AppDelegate.swift        # 生命周期
│   │   ├── StatusBarController.swift # 菜单栏与菜单
│   │   ├── VirtualDisplayController.swift # 协调者：进程级资源、电源与会话状态、探活子进程
│   │   ├── NativeHiDPI.swift         # 系统原生分数档位：SkyLight 模式表读取、切换与校验
│   │   ├── StatusRowText.swift       # 菜单文案：总概述行与每块屏的路径说明行
│   │   ├── DisplayUnit.swift         # 一屏一套：单个物理屏的虚拟屏生命周期与自愈
│   │   ├── DisplayIdentity.swift     # 物理屏身份到 serialNum 盐值的持久映射
│   │   ├── VirtualDisplayBridge.{h,m}  # CGVirtualDisplay 私有 API 封装、身份池、刷新率
│   │   ├── RefreshRates.swift        # 刷新率档位定义
│   │   ├── ColorSyncHygiene.swift    # 检测与清理残留 ColorSync 描述文件
│   │   ├── HelpWindowController.swift # 说明窗口（WKWebView）
│   │   ├── Uninstaller.swift
│   │   ├── Preferences.swift
│   │   ├── Log.swift                # ~/Library/Logs/HiDPI 2K.log 文件日志
│   │   └── LegacyCleanup.swift      # 清理旧版 CLI 残留
│   └── Resources/
│       ├── help.html                # 说明页，面向软件使用者
│       └── AppIcon.icns
├── tools/
│   ├── colorsync-registry-purge.sh   # 开发期清理 ColorSync 设备注册表缓存
│   └── native-hidpi-probe.swift      # 只读探测原生 HiDPI 档位（不建屏、不写文件）
├── CLAUDE.md                        # Claude Code 适配入口，仅转发到 AGENTS.md
└── README.md
```

## 架构

macOS 仅在帧缓冲达到逻辑分辨率 2 倍及以上时提供 HiDPI 模式。1440p 面板无法接收 4K 信号，因此需要一块 3840 × 2160 的帧缓冲承接渲染。实现分两条路径，先试代价低的一条。

**路径一：系统原生分数 HiDPI 档位。** 面板自己提供分数 HiDPI 模式时，直接切到该档位。没有虚拟屏、没有镜像，不产生显示器 UUID 与 ICC，并且是系统设置，App 退出后仍然生效。读取与切换见「系统原生 HiDPI 模式」。

**路径二：虚拟屏加硬件镜像。** 面板没有可用分数档位时，由 `CGVirtualDisplay`（CoreGraphics 私有 API）创建一块 3840 × 2160 虚拟屏并开启 hiDPI，逻辑分辨率为 1920 × 1080；再将物理屏以 hardware-mirror 方式镜像到虚拟屏，由 GPU 完成下采样。

```
应用按 1920 × 1080 逻辑绘制
      ↓
虚拟屏 3840 × 2160 帧缓冲（hiDPI = YES）
      ↓
GPU 硬件镜像与下采样
      ↓
面板 2560 × 1440 实际输出
```

虚拟屏是进程内对象：进程存在时 HiDPI 生效，进程退出后显示器立即回到原始分辨率。两条路径都不含驱动，不修改系统文件，不关闭 SIP。

路径按屏独立判定：`applyPreferredNativeHiDPI` 先查该屏的原生能力，可用就切系统档位并返回，该屏不进 `units`；不可用才建虚拟屏。因此同一台机器上可能一块屏走系统档位、另一块走虚拟屏。菜单不表达路径选择，只表达逻辑尺寸——同一套「1920 × 1080」在两个面板上可能落到不同路径。

`--native` 打印菜单拿到的原生档位数据，只读，不切换模式，用于核对判定结果。

代码按「每屏一套控制器」分层：

- `DisplayUnit` 管一块物理屏的虚拟屏：它自己的 `VirtualDisplayBridge`、镜像关系、`state`、`lastError`、修复预算（`brokeStreak`、`consecutiveRebuilds`、`softMirrorRetries`）。单元不注册任何回调，也不感知电源状态。只有走虚拟屏的屏才进 `units`。
- `VirtualDisplayController` 管进程级资源：显示变化回调、探活子进程、15 秒兜底巡检、电源与会话通知、唤醒静默期。它通过 `DisplayUnitHost` 协议给单元提供 `DisplaysGate`（现在能不能动手）并接收单元上报的动作请求。菜单只与控制器交互。
- `NativeHiDPI` 管系统原生档位：用 SkyLight 私有符号读取全量模式表、判定分数档位、切换模式并校验落点。查询与切换都不经过 `DisplayUnit`。
- `StatusRowText` 只管菜单文案：把某块屏的路径与尺寸拼成可扫读的一行。路径词固定为「原始」「系统 HiDPI」「虚拟屏」，不共用「原生」一词。

多显示器下每块在线物理屏各有一个 `DisplayUnit`，控制器用物理屏身份（UUID 字符串）作字典键，不用 `CGDirectDisplayID` —— 拔插一次 ID 就会变，身份不会。每块屏的虚拟屏、镜像关系、刷新率、启用状态与修复预算互相独立：一块屏的自愈预算耗尽只让这块屏停手，其余屏继续工作。

菜单每次打开都按当时的在线列表重建：顶部是「显示器」标题，其下每块屏一项、各带一个子菜单；另有「全部启用 HiDPI」「全部恢复原始分辨率」两项，已处于目标状态的屏跳过。菜单不再有顶部总概述行——屏名下面那行已经写了同样的信息，重复且措辞别扭；状态汇总只出现在状态栏图标的小圆点与悬浮提示里。菜单项文字不写「切回原生」——「原生」在本项目中已被「系统原生 HiDPI」占用，混用会让用户以为回到原始分辨率就等于关掉了系统档位。

子菜单分「分辨率」「刷新率」两段，各带段落标题、中间用分割线隔开。三个段落标题（`显示器`、`分辨率`、`刷新率`）共用 `sectionHeader(_:)`，字号一律取 `NSFont.menuFont(ofSize: 0)`、颜色交给 `isEnabled = false` 由 AppKit 置灰 —— 早前子菜单标题用的是 `smallSystemFontSize`，与主菜单的「显示器」不一致。

两段各自用一个制表位，两段之间不要求同列：分辨率段让各档的「·」上下成列，刷新率段让各档的「Hz」上下成列。它们是两类信息，各自对齐就够扫读，强行拉到同一列反而会把较窄的一段推得很远。

制表位由 `tabStop(for:)` 按该段最宽的一项实测宽度算，不写死像素值 —— 字号随系统偏好变化，写死会在「放大文字」下错位。分隔符「· 」属于说明列的正文，不单独占一个制表位 —— 它承担分隔语义，位置跟着说明列走。实测两块屏的子菜单：分辨率段 5 行的「·」都落在 824 至 827 像素，刷新率段 3 行的「Hz」都从 712 起，数值列起点均为 650。

屏名下面那行说明只写路径、逻辑尺寸与刷新率，不追加「退出后仍生效」「退出即恢复」。本 App 没有退出菜单项，用户关不掉它，这类后缀读起来是噪音；两条路径在 App 不在运行后的差别写在 README 与说明窗口里。

物理屏镜像到虚拟屏之后不再是 `NSScreen`，而显示器名只有 `NSScreen.localizedName` 一个来源。控制器因此把名字按物理屏身份记在偏好里，菜单优先用实时值，取不到时用上次记下的值。

相关调研记录在 `local/` 下（不纳入版本管理）。

虚拟屏路径的状态判断必须通过子进程完成，原因见「探活必须使用子进程」；系统原生档位由本进程直接读模式表，不经过探活。

## 系统原生 HiDPI 模式

2026-12-10 实测：部分面板本身就能提供分数 HiDPI 档位，既不需要虚拟屏，也不需要覆盖文件。这是首选路径，虚拟屏退为没有原生能力时的补充。早期判定「系统不提供 1080p HiDPI」有误，原因是只查了公开 API。

### 公开 API 看不到这些模式

同一时刻对 U2515H 查询，`CGDisplayCopyAllDisplayModes` 返回 36 个模式，其中 HiDPI 为 0；SkyLight 的 `CGSGetNumberOfDisplayModes` 报 79 个模式，其中 24 个是安全 HiDPI，含 4 个分数档。早期判定「系统不提供 1080p HiDPI」，与只查公开 API 有关。

### 读取与切换

`SkyLight.framework` 用 `dlopen` 加载，取四个符号：`CGSGetCurrentDisplayMode`、`CGSGetNumberOfDisplayModes`、`CGSGetDisplayModeDescriptionOfLength`、`CGSConfigureDisplayMode`。每条模式由 `CGSGetDisplayModeDescriptionOfLength` 填入 0xD4 字节缓冲区，偏移为实测布局：

| 字段 | 偏移 | 类型 |
|---|---|---|
| modeNumber | 0x00 | Int32 |
| flags | 0x04 | UInt32 |
| width | 0x08 | UInt32 |
| height | 0x0C | UInt32 |
| depth | 0x10 | UInt32 |
| refreshRate | 0x24 | UInt32 |
| ioFlags | 0xC0 | UInt32 |
| pixelsWide | 0xC8 | UInt32 |
| pixelsHigh | 0xCC | UInt32 |
| scale | 0xD0 | Float32 |

判据：

- 安全模式：`(ioFlags & 0x02) != 0 && (flags & 0x01) != 0`。
- HiDPI：`pixelsWide > width`。
- 原生面板候选：`ioFlags & 0x02000000` 非零且非 HiDPI。
- 分数 HiDPI：与原生尺寸同宽高比（差值小于 0.04），且 `width * 2 > nativeWidth + 8`、`width < nativeWidth - 8`。

切换用 `CGBeginDisplayConfiguration` → `CGSConfigureDisplayMode(config, displayID, modeNumber)` → `CGCompleteDisplayConfiguration`。

### 切换与校验

模式号每次重建模式表都可能变，不能缓存，每次切换都现查一遍。

提交用 `.permanently`：`.forSession` 会在注销后失效，与用户在系统设置里改分辨率的预期不一致。原生档位是系统设置，App 退出、重启都保持。长睡眠唤醒是唯一需要应用自己补回的场景，见「睡眠、唤醒与锁屏」第 6 条。

目标刷新率缺失时取差值最近的一档，差值相同时取较高档。切换后读回当前模式校验：逻辑尺寸与是否 HiDPI 都要与目标一致才算成功，否则退回原模式。系统有时接受配置却不生效，或落到同尺寸的 1:1 变体上，两种情况都会丢掉界面缩放，比切档失败更糟。

### 实测结果

环境为 Mac mini（Apple M6）、macOS 27.2.1（26B131），App 已停止、`/Library/Displays` 不存在：

| 面板 | 原生尺寸 | 安全 HiDPI | 分数档 | 已声明的最大帧缓冲 |
|---|---|---|---|---|
| DELL U2515H（`0x10ac`/`0xd072`） | 2560 × 1440 | 24 | 1344 × 756、1600 × 900、1920 × 1080、2048 × 1152，均 60 Hz | 5120 × 2880 |
| DELL S2721DGF（`0x10ac`/`0x41db`） | 2560 × 1440 | 47 | 同四档，144、120、60 Hz | 5120 × 2880 |

切到 `1920 × 1080` 后，`CGDisplayCopyDisplayMode` 报 `width=1920 height=1080 pixel=3840×2160`，`system_profiler` 报 `Resolution: 3840 × 2160` 与 `UI Looks like: 1920 × 1080 @ 60.00Hz`。没有虚拟屏、没有镜像、没有覆盖文件。`2048 × 1152`（帧缓冲 4096 × 2304）与 `2560 × 1440`（帧缓冲 5120 × 2880，75 Hz）同样可切换。

重启后、App 未运行时复测，模式数与分数档位完全一致（S2721DGF 144 个模式、U2515H 79 个模式，各 4 个分数档），确认这些档位不是历史运行虚拟屏留下的状态。同一轮复测中 `displayID` 被重新分配（两块面板的 ID 互换），与「显示器身份必须稳定」一节中「不能用 `CGDirectDisplayID` 作键」一致。

### 与虚拟屏方案的差异

- 原生档位是系统设置，App 退出后仍保持；虚拟屏是进程内对象，退出即回到原生。选择哪一种改变的是产品语义，不是实现细节。
- 原生模式少一跳下采样，渲染结果直接由 GPU 缩放到面板。GPU 占用与功耗的差异未量化。
- 原生模式下不存在镜像关系，「桌面重排」「主屏被抢」「双屏镜像下的 ColorSync 写盘循环」「`kill -9` 孤儿虚拟屏」「UUID 与 ICC 累积」这些约束都不适用。
- 可用档位由面板能力决定，不能像虚拟屏一样自定义任意逻辑尺寸。U2515H 的原生分数档最小逻辑尺寸是 `1344 × 756`，虚拟屏可以给出更小的逻辑尺寸换取更大的界面。

### 触发条件与探测工具

只有当全量模式表里没有可用的分数 HiDPI 时才需要虚拟屏。`tools/native-hidpi-probe.swift` 按这条判据输出结论：

```bash
swift tools/native-hidpi-probe.swift        # 摘要与判定
swift tools/native-hidpi-probe.swift --all  # 追加全部安全模式明细
```

该工具只读：不创建虚拟屏、不切换模式、不写文件。物理屏被镜像占用时读到的模式表属于虚拟屏，此时判定为「无法判定」，需退出 App 后重跑。

### 未验证项

以下各项在改代码前需要先确认，不能当作结论使用。

1. 单机单版本：只在 macOS 27.2.1 上验证，`LSMinimumSystemVersion` 声明的 macOS 13 至 16 未测。
2. `0xD4` 布局是实测结果，系统升级可能变化。解析必须校验，反常时丢弃整轮结果，不能按坏数据判定状态。
3. 原生模式与镜像模式的画质、GPU 占用与功耗未量化。
4. 原生模式下显示器休眠与拔插的恢复行为只做了手工验证，未覆盖矩阵。2026-12-10 实测：睡眠唤醒正常；拔掉副屏时主屏曾回退到原始分辨率一次，随后手动切回 1080p HiDPI、再插上副屏，两块屏都保持 HiDPI；此后反复拔插均未复现回退。触发条件不明，可能来自 WindowServer 在拓扑变化时的重排而非应用行为，需要带日志复现后再定性。长睡眠唤醒后的回退与补回见「睡眠、唤醒与锁屏」第 6 条，补回逻辑本身用屏幕休眠再点亮的路径验证过，完整的系统睡眠只做过一次人工验证。
5. 原生模式下刷新率档位的取舍已定为「按当前生效档位自身支持的档位裁剪」，不再跨档位补齐：U2515H 的 `1920 × 1080` HiDPI 只有 60 Hz，S2721DGF 同一逻辑尺寸有 144、120、60 三档，因此同一逻辑尺寸在两块屏上列出的档位不同。代价是切到 `2048 × 1152` 或 `1600 × 900` 之后可用档位会变，需要在目标档位下重新确认。
6. 长睡眠唤醒后模式表可能整体降级，档位不全。2026-12-11 实测：同一块 S2721DGF 的模式表由 144 个降到 79 个，所有档位的最高刷新率只剩 60 Hz（`2560 × 1440` HiDPI 还有 120 Hz），而 IOKit 的 `DisplayAttributes` 仍报 `MaximumRefreshRate = 144`。先用 `SLSConfigureDisplayEnabled` 关闭再打开这块屏没有恢复；此后几轮屏幕休眠与唤醒、并在 1:1 与 HiDPI 之间切换后，模式数恢复为 144，四个分数档重新带 144、120、60 Hz。确切的触发条件与恢复动作尚未定位，怀疑是长睡眠后 DisplayPort 链路重新训练时系统按降级的能力集重建了模式表。这期间菜单只列 60 Hz 是如实反映当前模式表，不是档位筛选的缺陷；偏好里存下的 144 Hz 不会被改写，表恢复后仍按 144 Hz 落地。

已排除项：原生分数档位与本机长期运行虚拟屏无关。重启后、App 未运行时复测，两块面板的模式数与分数档位与重启前完全一致（S2721DGF 144 个模式、U2515H 79 个模式，各 4 个分数档）。另一条独立依据是 WindowServer 按 `(vendorID, productID, serialNum)` 缓存能力集，本仓库虚拟屏身份为 `0x0610` / `0x777001`，与两块面板的 `0x10ac` 系列不同键。

## 关键约束

以下约束均来自实测，修改代码前需完整阅读。

除「显示器 UUID 可能被系统改写」与「刷新率」两节外，本节各条只作用于虚拟屏路径：系统原生档位没有虚拟屏身份、没有镜像关系，因此不涉及身份复用、桌面重排、镜像从属被重算与孤儿虚拟屏。这不等于原生路径没有坑——它的已踩结论写在「系统原生 HiDPI 模式」与「刷新率」里。

### 显示器身份必须稳定

`CGVirtualDisplay` 的身份 `(vendorID, productID, serialNum)` 会被 WindowServer 缓存能力集。同一身份一旦以超出规格的尺寸创建过并被降级，后续只能获得降级后的尺寸。

WindowServer 每遇到一个未出现过的身份，执行两项操作：

1. 在 `/Library/Preferences/com.apple.windowserver.displays.plist` 的 `DisplayUUIDMappings_v3.UsedUUIDs` 中永久登记一个新的显示器 UUID。
2. 向 `/Library/ColorSync/Profiles/Displays` 注册一份 `HiDPI <w>x<h>-<UUID>.icc`。

这两处记录只增不减。旧版本在每次创建时执行 `_serialSalt += 16`，并在看门狗判定失败后销毁重建，两天内累积 220 个 UUID 与 147 个 ICC 文件。`colorsyncd` 启动时需重新注册全部记录，CPU 占用达到 80%，整机失去响应后被看门狗强制重启。可观察到的现象是「电脑很卡，还会自己重启」。

现行做法：`serialNum` 由帧缓冲几何尺寸固定推导，同一块虚拟屏在全部创建与重建之间复用同一身份。仅在确认身份被降级时切换到下一个槽位。槽位固定为 4 个并循环复用，因此每个几何尺寸最多占用 4 个 UUID。

多显示器下几何尺寸不再唯一：两块 2560 × 1440 的物理屏会算出同一个 3840 × 2160 帧缓冲。`serialNum` 因此再混入一个「物理屏盐值」：公式为 `kSerialBase + geo * 4096 + salt * 64 + slot`，`salt` 取值 0 至 63，由 `DisplayIdentity` 按物理屏 UUID 分配并持久化，分配时取当前未被占用的最小整数。槽位的持久化键也带盐值（`serialSlot.<w>x<h>.<salt>`），否则两块同尺寸屏会互相抢占槽位，最终撞到同一个身份。

盐值是持久化记录，不是随机数：同一块屏跨重启、跨拔插都取到同一个值。代价是公式变化让旧版本算出的身份全部失效，每块屏升级后首次运行会各注册一个新的显示器 UUID 与一份新的 ICC 描述文件，一次性，不会随每次创建增长。

由此每块屏每个几何尺寸最多占用 4 个 UUID，接入 N 块同尺寸屏时身份总数上限为 4N。

### 显示器 UUID 可能被系统改写

同一块物理屏在运行期可能拿到新的显示器 UUID。实测 U2515H 在 `A6A30596-B617-42E8-AF13-8E87B80AB6EC` 与 `A24D4067-F23E-484B-88A3-71642AEC2209` 之间换过一次，两者的 EDID 完全相同：`com.apple.windowserver.displays.plist` 的 `UUIDEntryMap` 里两条记录指向同一个 EDID 键 `2C0E-C1C5D056E2C4`。换身份与睡眠唤醒、镜像重建相关，不能指望它稳定。

单元以 UUID 为键，UUID 一变就成了新屏。旧单元不会自己退场：`pruneDetachedUnits` 只清理 `state == .native` 的单元，跑着虚拟屏的旧单元被保留，于是同一块物理屏有两个单元。两个单元各自把这块屏镜像到自己的虚拟屏上，副屏上看到的是「一会儿有画面，一会儿只剩壁纸」，显示器列表里还多出一块 `HiDPI 1920 × 1080`。新身份同时会分配新盐值，白占一个显示器 UUID 与一份 ICC。

`CGDirectDisplayID` 还会被系统回收。旧单元手里的 displayID 可能已经分配给另一块屏，它按这个 ID 去探活与修复，等于把别人的屏抢过来镜像到自己的虚拟屏上。

现行做法：

1. 单元记下面板签名 `panelKey`，由 `CGDisplayVendorNumber`、`CGDisplayModelNumber` 与 `CGDisplaySerialNumber` 拼成。序列号为 0 的面板没有可用签名，此时只按 UUID 认。
2. `reconcileUnits()` 在启动恢复前、唤醒后、每轮探活前对齐单元。新身份在线、旧身份离线且签名相同时，把旧单元的 `identity` 与 `displayID` 就地改写到新身份上，虚拟屏、镜像关系与修复预算都不动。偏好按身份迁移（`identitySalt`、`enabled`、`refreshRate`、`nativeRefreshRate`、`displayName`、`nativeSize`、`nativeLogicalSize`、`layoutOrder`、`mainDisplayIdentity`），盐值跟着走，因此不产生新的显示器 UUID 与 ICC。旧身份的键保留，UUID 换回去时仍取到同一份配置。
3. `DisplayUnit` 在建立镜像与判定探活结果之前先确认 displayID 仍属于自己：`uuidStringOfDisplay` 与 `identity` 相同才继续。不属于时镜像直接跳过，探活判为 `idle`，连续两轮后释放虚拟屏，单元随后由清理逻辑移除。读不到 UUID 时不下结论，留到下一轮。

验证方法：临时构建读取一个文件，按序列号伪造 UUID；运行中写入文件再让显示器休眠唤醒。日志出现「系统给 … 换了显示器 UUID（… → …），沿用原单元与盐值」，拓扑仍是两块虚拟屏，`/Library/ColorSync/Profiles/Displays` 不新增文件。

### 主屏与桌面排列

建立虚拟屏会让 WindowServer 重排一次桌面，规则不由应用决定。实测两块 2560 × 1440 屏同时开启 HiDPI 后，后接入的虚拟屏占住原点 `(0,0)` 并成为主屏，原来的主屏被推到左边，用户看到的是「主屏跳到另一块屏上」。

现行做法分两步：

1. 启用之前记录一份原生布局：用 `CGMainDisplayID()` 找到当前主屏对应的物理屏身份，按各屏横坐标排出从左到右的顺序。只有「一块屏都没在跑虚拟屏」时才记录，否则桌面已经被重排过，记录的是坏布局。
2. 镜像建立之后，用一次 `CGBeginDisplayConfiguration` 把主屏那块屏放到原点，其余按记录的顺序依次向右排，再 `CGCompleteDisplayConfiguration`。

实现约束：

- 只给镜像集合的主屏设置原点，从属屏跟着主屏走，单独设会失败。
- 不能只凭 `CGDisplayMirrorsDisplay` 判断谁是从属屏。镜像刚建立或刚拆除的一小段时间里，从属关系还没反映到查询结果上，物理屏会短暂报 `mirror=0`，被误当成独立屏摆一次，原点就落到从属屏身上。改用「该屏所属单元是否处于 HiDPI」判断，这个状态由应用自己掌握，没有延迟。
- 虚拟屏的原点必须与镜像在同一个 `CGBeginDisplayConfiguration` 事务里提交。分两次提交时，后落地的那次镜像会让 WindowServer 把虚拟屏挪回原点 `(0,0)` 并抢走主屏，桌面整体左右跳一次，等下一次排布才摆回来 —— 用户看到的就是「所有屏都已经是 HiDPI 了，主屏还要往右跳一下再回来」。同一事务里提交，中途不存在「新屏占着原点」的状态。
- 排布必须等所有单元落定（镜像关系已建立）后再执行。逐块启用时第一块建完屏就排一次，第二块的镜像随后落地会把桌面再重算一次，等于白排。等待设 2 秒超时兜底，镜像失败时不能因此永不排布。

排布结果与目标一致时直接返回，不重复应用配置：每次重排都会触发一轮显示配置回调，无谓地动一次就是给自愈流程添噪音。

用户之后在系统设置里手工调整排列，不会写回这份记录；下一次重建虚拟屏时会按记录的布局摆回去。

菜单里的显示器顺序同样不能用 `CGMainDisplayID()` 决定：某块屏开启 HiDPI 后，它的物理屏是虚拟屏的镜像从属，系统会把主屏判给另一块屏的虚拟屏，菜单顺序随之跳动。排序改为优先使用记录的主屏身份，找不到时才退回系统当前主屏。

### 模式表顺序

模式表末尾必须包含一个「小一档」模式。缺少该项时，系统将 4K 视为非首选模式，退回 1080p。

### 探活必须使用子进程

状态不能由本进程读取。主进程的 CoreGraphics 连接在显示配置被其他程序修改后会返回过期值，判断真实拓扑必须另起一个短命子进程（`--check`）向 WindowServer 查询。子进程放在后台队列执行，并设置 3 秒硬超时。

多显示器下探活结果是「所有屏共用一份快照」，不是一屏一份结论。`--check` 只如实报告拓扑，每块在线显示器一行：

```
display 5 px=3840x2160 pt=1920x1080 mirror=0 asleep=0
display 1 px=3840x2160 pt=1920x1080 mirror=5 asleep=0
```

`px` 是帧缓冲尺寸，`pt` 是逻辑尺寸，`mirror` 是镜像主屏的 displayID（0 表示不是镜像从属）。全部显示器都睡着时额外输出一行 `asleep`。

判定由控制器按屏完成：物理屏睡着记为 `asleep`，物理屏不在快照里记为 `idle`，虚拟屏不在快照里记为 `mirrorBroken`，帧缓冲尺寸对但不是逻辑尺寸 2 倍记为 `notHiDPI`，HiDPI 正确且物理屏 mirror 指向该虚拟屏记为 `ok`。子进程一行都解析不出来时整轮结果丢弃，不能当成「所有屏都不在线」——否则每块屏都会被判成 `idle` 而拆掉虚拟屏。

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
6. 系统原生档位走系统设置，但长睡眠唤醒后不保证被沿用，需要应用自己补回。2026-12-11 实测约 19 小时睡眠后，两块 1440p 面板都回到 2560 × 1440 1:1。`captureNativeHiDPIState()` 在收到系统睡眠、屏幕休眠通知时，把当时处于原生 HiDPI 的屏及其逻辑尺寸记进 `nativeHiDPIAtSuspend`；`resumeAfterWake` 在静默期结束后调用 `restoreNativeHiDPI`，逐块确认，不在目标档位的用 `NativeHiDPI.apply` 切回去，切不动时按 3 秒、6 秒重试两次。目标尺寸取偏好 `nativeLogicalSize.<身份>`，唤醒后模式表变小时退回 1920 × 1080，再不行取该屏最大的一档。只补沉睡之前就在 HiDPI 的屏，用户手工改成 1:1 的屏不在此列。屏幕关闭再点亮这条路径实测由系统自己恢复，此时读回的状态已符合预期，不做任何切换，不产生闪烁。

### 幂等

重复选择同一个菜单项不得触发重建。`apply()` 中的守卫原本写作 `guard newState != state || newState == .hidpi`，导致已处于 HiDPI 时再次选择会销毁并重建虚拟屏，每次多占用一个显示器身份。现为 `guard newState != state`。

### 刷新率

- 「虚拟屏刷新率必须低于物理屏」的说法不成立。实测声明 144 Hz 后，镜像关系下物理屏与虚拟屏均报告 144.00 Hz。早期版本据此只声明 60 与 120 两档并写入文档，该限制来自代码选择而非硬件能力。
- HiDPI 模式仅按模式表中的最高档位生成，且不出现在 `CGDisplayCopyAllDisplayModes` 的结果中，只能通过 `CGDisplayCopyDisplayMode` 读取当前生效的模式。因此切换至 90 Hz 的 HiDPI 时，模式表中的 3840 × 2160 只能保留 90 Hz 一档。同时写入 144、120、90、60 全部档位时只会得到最高档的 HiDPI，其余档位退化为 1:1，切换后缩放丢失，界面缩小到 4K 尺寸。
- 切换档位不能销毁重建，也不能通过 `CGConfigureDisplayWithDisplayMode` 完成，因为该接口枚举不到 HiDPI 模式，无法选中目标模式。实测销毁后在同一进程内重建必然失败，切换身份槽位也只有前两次成功。唯一可行的方式是对同一个 `CGVirtualDisplay` 对象重新调用 `applySettings`，可无限次来回切换，displayID 不变，HiDPI 保持，不产生新的 UUID 与 ICC。
- 切换一块屏的刷新率会让 WindowServer 重算全部镜像从属：另一块屏的物理屏会退回它自己记录的小模式。实测切换 S2721DGF 到 120 Hz 后，U2515H 退到 800 × 600 @ 75 Hz，面板把画面自己放大，重连镜像才能恢复。改档后必须重连其余屏的镜像；探活也把「从属屏像素尺寸不等于虚拟屏」判为 `mirrorBroken`，作为事件漏掉时的一层自愈。
- 档位按屏独立保存。从未选择过的屏取物理屏当前刷新率向下取最近档位，取不到时用 60 Hz；不能把同一档位套到所有屏上，60 Hz 面板声明 144 Hz 会被系统拒绝或降级。
- 刷新率偏好分两套，键名不同：`refreshRate.<身份>` 给虚拟屏，`nativeRefreshRate.<身份>` 给系统原生档位。两者可用集合不同（原生按当前生效那一档裁剪，虚拟屏按面板原始分辨率上限裁剪），共用一份会让「原生下选 120」把虚拟屏也钉到 120，或让原生模式收到它这一档没有的档位。`Preferences.migrateIdentity` 迁移时两个前缀都要搬。面板有原生档位但当前还没切过去时，`setRefreshRate` 写的是原生那一套键，否则启用时读不到。
- 可选档位必须按面板上限裁剪：取该屏**原生分辨率**那一组模式里的最高刷新率，菜单只列出不超过它的档位。不能取全部模式的最大值 —— 实测 U2515H 的 75 Hz 只存在于 800 × 600、1024 × 768、1280 × 1024 这些尺寸上，2560 × 1440 只有 60 Hz，按最大值裁剪会列出选了也用不了的档位。原生像素尺寸在物理屏尚未镜像时记录（`Preferences.nativeSize`），镜像之后它报告的模式属于虚拟屏。存储的档位若超过上限，读取时夹到上限并在有原生尺寸记录时改写回偏好。

系统原生 HiDPI 路径的档位规则与虚拟屏不同，二者不能共用一套取上限的逻辑：

- 原生 HiDPI 下没有单元、没有虚拟屏，偏好里存下的档位不会自己生效。切换刷新率必须显式改系统模式（`NativeHiDPI.applyRefreshRate`），只写偏好会得到「菜单打了勾、屏幕没变」。同理，切入原生 HiDPI 时必须把存下的档位传给模式切换，否则 `apply` 取档位表里最高的一档，用户选的 60 Hz 在启用后被静默改成 144 Hz。
- 原生 HiDPI 的档位上限取**当前生效那一档模式自己**支持的刷新率（`Capability.currentRefreshRates`），不取面板原生分辨率那一组。实测 S2721DGF 的 2560 × 1440 有 144/120/90/60，1920 × 1080 HiDPI 只有 144/120/60，按面板上限列档位会给出按下去必然降级的 90 Hz。U2515H 的分数档只有 60 Hz，菜单在原生 HiDPI 下只列 60。
- 目标档位缺失时按差值最近的一档落地，差值相同时取较高档；`setRefreshRate` 在原生分支里先按当前档位的可用列表拒绝不可用值，正常情况下不会走到这条回退。
- 切完之后读回当前模式校验：仍是同一逻辑尺寸的 HiDPI 才算成功，否则退回原模式。系统有时接受配置却不生效，或落到同尺寸的 1:1 变体上，两种都会丢掉界面缩放。
- 与虚拟屏路径的区别：改原生档位不触发镜像重算，另一块屏不受影响。实测 S2721DGF 在原生 HiDPI 下 144 → 120 → 144 切换，U2515H 保持 60 Hz 且仍是 HiDPI，`--check` 中两块屏均 `mirror=0`。
- 原生尺寸只在三个条件同时成立时记录：屏幕醒着、不是别人的镜像从属、当前模式像素尺寸等于逻辑尺寸。显示器刚睡下或镜像刚拆掉的那一瞬间会报一档缩放模式，实测 S2721DGF 的 2560 × 1440 被记成 1920 × 1080，记错之后刷新率档位会按错误的尺寸组裁剪。
- 原生档位的存储值不因当前模式表缺档而改写。长睡眠唤醒后模式表降级时（见「未验证项」第 6 条），144 Hz 不在表里，菜单只列出 60 Hz，`preferredNativeRefreshRate` 取最接近的一档落地，但偏好里的 144 保留；模式表恢复后仍按 144 Hz 落地。虚拟屏路径相反，超过面板上限的存储值会被夹到上限并写回，两条路径在这一点的行为不同。

### 进程退出

`kill -9` 会使虚拟屏成为孤儿对象并保留至系统重启，同时继续占用其 serial。下次启动使用同一身份创建虚拟屏时初始化返回 nil，创建失败。关闭 App 应使用正常退出或 `osascript -e 'quit app "HiDPI 2K"'`。App 自身也有处理：建屏失败时自动切换至下一个身份槽位重试，最多 4 个。

孤儿虚拟屏还会被当成物理屏参与镜像是更麻烦的一面：它在 `NSScreen` 里照样出现，名字是 `HiDPI <宽>x<高>`。控制器因此按名字排除「不属于本进程的虚拟屏」（见 `physicalDisplays`），否则一次 `kill -9` 之后重开会被自己的幽灵屏拖乱桌面，还会连带轮换身份、白烧 UUID。

### 应用改名与偏好迁移

`v0.1.0` 起应用名由 `HiDPI` 改为 `HiDPI 2K`，bundle ID 由 `local.hidpi4k` 改为 `local.hidpi2k`。旧 ID 里的 `4k` 与实际用途相反：本 App 只对 1440p 面板有意义，4K 面板原生就有 HiDPI，用不上它。

改名牵动的四处：

1. `Info.plist` 的 `CFBundleExecutable`、`CFBundleName`、`CFBundleDisplayName` 与 `CFBundleIdentifier`。
2. `build.sh` 的 `APP_NAME`。可执行文件名带空格，所有路径引用都要加引号。
3. `Preferences.domainName` 与桥接层的 `kDefaultsSuite`。两处必须同步，否则桥接层按空域读槽位，每块屏都会算出新身份。
4. `Log.fileName`。

偏好不能随域改名一起丢。`Preferences.migrateLegacyDomainIfNeeded()` 在首次访问 `store` 时把旧域整份搬到新域再删掉旧域，`AppDelegate` 另在建菜单之前显式调一次。搬到的是 `identitySalt.*` 与 `serialSlot.*`，这两个丢了就等于所有屏重新分配身份，每块屏再注册一个 UUID 与一份 ICC —— 正是改名最容易踩的坑。新域已有内容时只清旧域、不覆盖。

`LegacyCleanup` 里保留两个 `local.hidpi4k` 常量，用途不同、不要合并：一个是旧版 CLI 守护进程的 LaunchAgent 标签（要删的东西），一个是旧偏好域（要搬的东西）。

改名不留残余：`build.sh --install` 与深度卸载都会停掉改名前那个实例、删除 `/Applications/HiDPI.app` 与旧日志。App 启动时也会按旧 bundle ID 让残留实例退出。

**改名会留下一处删不掉的残余：BTM 登录项记录。** 上一轮改名漏了这一步，系统设置的「登录项与扩展」里一直留着一行指向不存在路径的 `HiDPI`。

这条记录只有记录所属的 App 自己能通过 `SMAppService.mainApp.unregister()` 删除，`/private/var/db/com.apple.backgroundtaskmanagement/` 下的 `.btm` 是 root 数据库，`sfltool` 没有单项删除子命令。改名之后旧二进制已经不存在，就再没有调用者。因此**换 bundle ID 之前必须先让旧版执行一次 `unregister()`**，这是改名流程的一步，不能事后补。

已经漏掉时的补救：在原记录路径重建一个同 bundle ID 的临时壳，让它调用 `unregister()` 再删除。实测状态从 `.enabled` 变为 `.notRegistered`，`Disposition` 由 `enabled` 转为 `disabled`，记录不再生效。删除壳之后记录本身仍在数据库里（BTM 故意保留，防止 App 重新出现时静默恢复权限），但已不影响登录项列表。

**不要用 `sfltool resetbtm` 清个别记录**。它清空整个 BTM 数据库：所有后台项目的启用状态重置为默认，用户手动关掉的会被重新打开，且无法恢复（本机无 Time Machine 也无本地快照）。`sfltool <子命令>` 中 `resetbtm`、`archive`、`clear` 不带参数即执行，排查时不要用循环依次调用子命令来「看用法」。

虚拟屏的名字 `HiDPI <宽>x<高>` **保持不变**。它是 ColorSync 的 ICC 文件名来源（`HiDPI 1920x1080-<UUID>.icc`），改名会让同一身份重新生成一份不同文件名的 ICC，留下孤儿。品牌名与这个技术标识不需要一致。

### 登录项与签名

ad-hoc 签名变化后登录项失效，但 `SMAppService.mainApp.status` 仍返回 `.enabled`。BTM 的登录项记录与签名绑定，签名变化后旧记录指向不存在的代码。按「已注册则跳过」实现时，修改代码并重启后 App 不再自动启动。

现行做法：记录构建指纹（可执行文件 size 与 mtime），指纹变化时执行 unregister 与 register 重新登记。`sfltool dumpbtm | grep -A5 local.hidpi2k` 中 Generation 增长表示已重新登记。

### 深度卸载

系统原生档位是系统设置，删掉 App 不会改回原始分辨率，卸载流程必须显式切换。确认框下方提供「卸载后恢复原始分辨率」复选框，默认勾选；不勾选时保留当前 HiDPI 档位，适合保留设置以便重装。

切换顺序固定：先 `shutdown()` 释放虚拟屏，等待 0.8 秒让 WindowServer 把物理屏摆回桌面，再遍历在线显示器、对处于原生 HiDPI 的设备执行 `applyLogical(nativeSize, hiDPI: false)`。不能反过来：物理屏还在镜像虚拟屏时，它报告的模式表属于虚拟屏，取不到自己的原生尺寸。实测两块屏从 `1920 × 1080 HiDPI` 恢复到 `2560 × 1440` 1:1 均成功，再切回 HiDPI 也正常。

深度卸载不能删除自身。App 退出后由临时 bash 脚本等待 PID 消失，再执行 `rm -rf`。

早期版本冻结过的 ICC 带 `uchg` 标记，`find -delete` 删不掉，脚本必须先 `chflags nouchg` 再删除。否则卸载会提示成功，文件仍然存在。

### 双外接屏的 ColorSync 写盘循环

本机（Mac mini，两块外接 2560 × 1440）接双屏时曾出现 `colorsyncd` 每 5.05 秒重建一次设备描述文件。重建产物不幂等（ICC 头部的时间戳每轮刷新），写盘触发 fsevents，`colorsync.useragent` 被反复唤醒，两个进程合计占满约一个核心；活动监视器与系统设置的显示器页会卡死。调研记录见 `local/2026-12-09-colorsync-loop`，不纳入版本管理。

根因在 `/Library/Caches/ColorSync/com.apple.colorsync.devices`：每个 XPC 显示信息请求都要把这份二进制 plist 整份重新解析。当时注册表里累积了 148 个设备条目（在线设备只有 2 个，其余是旧版本反复更换虚拟屏身份留下的幽灵条目），文件 329,522 字节，采样热点落在 `__CFBinaryPlistCreateObjectFiltered`。删除缓存并重启三个 ColorSync 进程后，条目回落为 2 个、文件 2,374 字节，XPC 请求从 727 次/分降到 1 次/分，两个进程 CPU 归零，自定义描述文件的指派保留。

早期版本用 `chflags uchg` 冻结 `/Library/ColorSync/Profiles/Displays/*.icc` 压住这条链，菜单提供对应的锁定与解锁项。实测那只是把写入挡在门外：全部解锁后请求率不变（181 → 183 次/15 秒），CPU 反而更差。注册表瘦身后冻结已无必要，两项与相关代码均已移除。

现行做法是虚拟屏身份稳定复用（见「显示器身份必须稳定」），不再产生新的 UUID 与设备条目。实测连续五轮「全部切回原生 → 全部启用 HiDPI」（共十次切换），`com.apple.colorsync.devices` 大小、ICC 数量与 `UsedUUIDs` 条数均无变化，因此**不提供**应用内的注册表清理入口。

开发期反复启停 App 之后如果发现 ColorSync 进程异常占用，先确认注册表条目数，必要时执行：

```bash
./tools/colorsync-registry-purge.sh
```

脚本打印条目数与文件大小，条目超过 8 条时备份到 `/tmp`、删除缓存并重启 ColorSync 服务。缓存由系统自动重建。

诊断时注意 `ps -o %cpu` 是进程生命周期平均值，刚重启会误报，必须用 `top -l 2` 或 CPU 时间增量判断。

### 依赖 WindowServer 连接

获取显示器状态需要 `NSApplication`，因此 `main.swift` 中 `--check` 分支必须在 AppKit 初始化之前执行 `exit`。

## 实测结论：显示器覆盖文件

2026-12-10 更正本节早前的结论。早前记录「`scale-resolutions` 的语义已退化为添加普通 1:1 分辨率，不再产生 2 倍帧缓冲」，该结论来自编码方式用错，不成立。

### 编码

`/Library/Displays/Contents/Resources/Overrides/DisplayVendorID-<hex>/DisplayProductID-<hex>` 仍然被系统读取。`scale-resolutions` 的每个条目是 8 字节：两个大端 32 位整数，依次为帧缓冲的宽与高，即「看起来像」尺寸的 2 倍。

实测写入 `1792 × 1008` 与 `2304 × 1296`（编码为 `3584 × 2016`、`4608 × 2592`），模式数由 79 增至 81，两个档位都可切换。切到 `1792 × 1008` 后系统报 `Resolution: 3584 × 2016`、`UI Looks like: 1792 × 1008 @ 60.00Hz`。

### 激活

写入后系统不会立即重读。`IOServiceRequestProbe` 对 `IOMobileFramebufferShim` 返回 `0xe00002c7`（`kIOReturnUnsupported`），模式表不动。必须用 `SLSConfigureDisplayEnabled` 把该屏关掉再打开才能读到新档位，关闭前需确认仍有其他屏在线。

### 早前记录的观察表

下表来自编码有误的那次测试：把「看起来像」尺寸直接写进条目，实际声明的档位与预期不同，因此每行都不构成「该键失效」的证据。

| 写入内容 | 按 2 倍语义实际声明的档位 | 当时观察 |
|---|---|---|
| `scale-resolutions` 放 3840 × 2160 / 3200 × 1800 | 1920 × 1080、1600 × 900 | 忽略，模式数量不变 |
| 增加 `dmdg` 键 | 无 | 模式数量加 3，全部为普通分辨率 |
| 改为 2200 × 1238 | 1100 × 619 | 出现，但 `pixelWidth == width`，非 HiDPI |
| 增加 `scale-resolutions-4k`（系统中的新键） | 无 | 忽略 |
| 再增加 `HiDPI` = true | 无 | 忽略 |
| 放入面板支持的 1280 × 720 / 960 × 540 | 640 × 360、480 × 270 | 出现，仍为 `pixelWidth == width` |

第一行的「模式数量不变」可以解释：U2515H 原生已有 `1920 × 1080` HiDPI，档位已经存在，不是被忽略。第三行的观察与 2 倍语义不一致（按该语义声明的是 `1100 × 619`，高度为奇数），未复现，标记待确认。

### 不采用的理由

- 需要管理员权限写 `/Library`，与「不修改系统文件」的承诺冲突。
- 按显示器型号生效，不是按某一块屏：同型号的多台会一起变化。
- 写入后长期存在，卸载时要负责还原别人的文件。
- 在本机两块面板上，它能提供的能力已被原生档位覆盖，没有独占场景。

唯一可能独占的场景是面板被系统裁到只剩 2 倍一档（例如 1440p 只给 `1280 × 720`）。该场景未在本机验证。

## 实测结论：不可行方案

以下方案均已在 macOS 27 上验证，不需要重复尝试。

**修改系统文件**（写入 `/System/Library/Displays/.../Overrides`）需要关闭 SIP 与 authenticated-root，Apple Silicon 还需进入 DFU。代价大于收益，不采用。

## 调试

日志位于 `~/Library/Logs/HiDPI 2K.log`，超过 256 KB 时转为 `.old`。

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
/Applications/HiDPI 2K.app/Contents/MacOS/HiDPI 2K --check   # 探活子进程的原始输出，每块屏一行
/Applications/HiDPI 2K.app/Contents/MacOS/HiDPI 2K --native  # 菜单拿到的原生档位数据，只读
```

`--check` 只报告拓扑，不说明某块屏走的是哪条路径：两块屏都是 `px=3840x2160 pt=1920x1080 mirror=0` 时，可能一条走系统档位、另一条走虚拟屏（虚拟屏自己也不镜像回物理屏之外的显示器）。分辨路径看 `--native` 的「当前 … HiDPI」一行，或看菜单里屏名下面那句说明。

判断刷新率只看虚拟屏。物理屏作为硬件镜像从属时，`CGDisplayCopyDisplayMode` 报出的刷新率不反映实际输出：主屏虚拟屏固定为 144 Hz 时，从属屏在不同次启动里分别读到过 144 Hz 与 60 Hz，两种情况的镜像关系与画面都正常。

判断 ColorSync 循环是否复发，用 `top` 或 CPU 时间增量，不要用 `ps -o %cpu` —— 后者是进程生命周期平均占用，刚重启时会误报：

```bash
top -l 2 -o cpu -n 10 -stats pid,command,cpu    # colorsync.useragent 应接近 0
```

查看残留记录：

```bash
ls -lO /Library/ColorSync/Profiles/Displays | grep HiDPI    # 累积的 ICC 与 uchg 标记
ls -l /Library/Caches/ColorSync/com.apple.colorsync.devices # 正常 2 至 7 KB，百 KB 级说明条目膨胀
defaults read /Library/Preferences/com.apple.windowserver.displays.plist | grep -c UsedUUIDs
defaults read local.hidpi2k                                 # 盐值、槽位、按屏偏好
```

`UsedUUIDs` 只增不减，条数反映历史累积。修好身份复用之后它不再增长，但历史条目无法回收，删除它们需要改动 WindowServer 自己的偏好文件，不做。

## 已知限制

1. 路径按面板能力决定，用户不能强制选择。有原生分数档位的面板不会走虚拟屏，因此在这样的面板上拿不到列表之外的自定义逻辑尺寸。
2. 镜像模式（仅虚拟屏路径）：每块物理屏镜像到自己的虚拟屏，屏与屏之间仍可扩展桌面；但一块物理屏不能同时作为虚拟屏的镜像目标与独立桌面使用。
3. 切换刷新率需要重建模式表，会出现一次短暂黑屏闪烁。档位按屏独立保存，默认跟随各面板当前刷新率。原生路径下可用档位按当前生效的那一档裁剪，同一逻辑尺寸在两块面板上可能列出不同档位。
4. HDR、夜览、True Tone 在镜像关系下受虚拟屏能力集限制，表现可能与原始分辨率不同。原生路径不受这层限制。
5. 帧缓冲上限来自本实现而非系统：`VirtualDisplayBridge` 拒绝超过 3840 × 2160 的帧缓冲，因此虚拟屏路径在 1440p 面板上只提供 1920 × 1080 一档。实测 U2515H 在原生模式下可运行 5120 × 2880 帧缓冲（`2560 × 1440` 逻辑，75 Hz）与 4096 × 2304 帧缓冲（`2048 × 1152` 逻辑）。有原生分数档位的面板不受该上限影响。
6. `CGVirtualDisplay` 与 SkyLight 的模式表结构均为未公开接口，系统升级可能变更。SkyLight 侧已有布局校验：解析异常时丢弃整轮结果并退回虚拟屏。

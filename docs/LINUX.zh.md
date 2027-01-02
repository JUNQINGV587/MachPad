# Linux 工具链：没有 Mac，把 macOS arm64 应用转成 iPad 应用

状态：**2026-12-22 已实机验证**（iPad Pro 13" M5，iPadOS 27.4），全程在 Linux 上完成；
已验证 HelloUIKit（UIKit + Scene 生命周期）、AppKit+Metal 探针、用 `tools-linux/convert_app.py` 转换的 Cocoa 应用，
以及一个完整规模的商业应用（自有 arm64 macOS 版，Linux 工具链转换、xtool 签名、
`pymobiledevice3 apps install --streaming` 安装）。

## 1. 主机准备

- Linux x86_64，工具链 + SDK 约占 8–10 GB，应用/游戏另算。
- **Swift 6.4.x 工具链**（提供 clang 21、`llvm-nm`、`llvm-objdump` 等）。从
  <https://www.swift.org/install/linux/> 下载压缩包，解压到 `~/toolchain/swift-6.4.3`，把 `usr/bin` 加入 PATH
  （或设 `SWIFT_BIN`）。它**没有** `llvm-lipo`/`otool`/`install_name_tool`/`vtool`/`dyld_info`，MachPad 用
  Python + LIEF 替代。
- **usbmuxd + libimobiledevice 工具**（`idevicepair`、`ideviceinfo`、`idevicesyslog` 等）。
  Debian：`apt install usbmuxd libimobiledevice-utils`；Fedora/Bazzite：`dnf install usbmuxd libimobiledevice-utils`。
  （Debian 的 usbmuxd 只支持 USB，见 §7。）
- **Python 3.11+** 与 venv：
  ```bash
  python3 -m venv ~/ipad-poc/pmd3
  ~/ipad-poc/pmd3/bin/pip install pymobiledevice3 lief
  ```
  实测版本：pymobiledevice3 11.81.0、LIEF 1.0.0。
- **xtool 1.26+**（<https://github.com/xtool-org/xtool>）。下载 `xtool-x86_64.AppImage`；没有 FUSE 时：
  `chmod +x xtool-*.AppImage && ./xtool-*.AppImage --appimage-extract`，把 `squashfs-root/AppRun` 软链成 `xtool`。
- **Xcode 27.x `.xip`**（如 27.3）：浏览器登录任意（免费）Apple ID 后，从
  <https://developer.apple.com/download/all/?q=Xcode> 下载。不要解压。

## 2. SDK 与设备

```bash
# Xcode.xip -> Darwin SDK bundle（含 iOS/macOS/模拟器 SDK 与打过补丁的 ld64.lld）
xtool sdk install /path/Xcode_27.3.xip --slim
xtool sdk status        # -> darwin.artifactbundle installed
swift sdk list          # -> darwin

# iPad：USB、解锁、开启开发者模式、信任本机
idevicepair validate
~/ipad-poc/pmd3/bin/pymobiledevice3 mounter auto-mount
~/ipad-poc/pmd3/bin/pymobiledevice3 mounter query-developer-mode-status   # true

# 登录用于签名与安装（免费 Apple ID 可用；需 2FA；可能询问是否吊销旧开发证书）
xtool auth login        # 模式 1 = 密码 / 模式 0 = API Key（付费）
```

SDK 默认落在 `~/.swiftpm/swift-sdks/darwin.artifactbundle`，内含
`Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk`、
`MacOSX.platform/Developer/SDKs/MacOSX.sdk` 和 `toolset/bin/ld64.lld`。

注意：
- `xtool auth` 的 anisette 服务偶尔 503（`ani.sidestore.io`），可改用
  `XTL_OMNISETTE_URL=https://ani.sidestore.app xtool auth login ...`。
- 免费团队每台设备最多 **3 个侧载 App**（报错 `ApplicationVerificationFailed … code 3892346913`）；先卸载旧测试 App：
  `xtool uninstall --udid <UDID> --usb <bundle-id>`。
- 描述文件 7 天过期（重新安装即续期）。`xtool install` 会把 bundle id **改写**为 `XTL-<TEAM>.<原 id>`，启动时用它。
- Linux 上 `xtool launch` 不可用（不支持 DDI/debugserver），改用 pymobiledevice3：
  ```bash
  P=~/ipad-poc/pmd3/bin/pymobiledevice3
  $P developer dvt launch '<bundle-id>'            # 打印 pid
  $P developer dvt process-id-for-bundle-id <id>
  $P developer dvt screenshot shot.png
  idevicesyslog -u <UDID> | grep -E 'PROBE|SHIM'
  ```

## 3. `tools-linux/` 环境变量

`tools-linux/toolchain.py` 按上方布局自动发现；也可用环境变量覆盖：

| 变量 | 含义 | 默认 |
| --- | --- | --- |
| `DARWIN_ARTIFACTBUNDLE` | 含 `toolset/` 与 `Developer/Platforms/…` 的目录 | `~/.swiftpm/swift-sdks/darwin.artifactbundle` |
| `IPHONE_SDK` / `MACOS_SDK` | 显式指定 SDK 目录 | 从 bundle 推导 |
| `SWIFT_BIN` | 含 `clang`、`llvm-nm` 的目录 | `~/ipad-poc/toolchain/swift-6.4.3/usr/bin`、`/opt/swift-6.4.3/usr/bin` 或 `dirname $(which swift)` |
| `CLANG` / `LLVM_NM` / `LD64_LLD` | 显式工具路径 | 来自 `SWIFT_BIN` / bundle 的 `toolset/bin/ld64.lld` |

链接时**必须**用 SDK bundle 的 `toolset/bin/ld64.lld`（指向 `orig/ld64.lld` 的包装脚本）；Swift 工具链
自带的 `ld64.lld` 无法读取 Xcode 27 的 `.tbd`（`unknown target arm64e.x1-ios`）。`tools-linux` 使用
`-Wl,-arch,arm64 -Wl,-platform_version,ios,17.0,27.1`（macOS 二进制用 `macos,14.0,27.3`）。

## 4. 转换应用

```bash
python3 tools-linux/convert_app.py /path/My.app out/My-ios.app com.example.my --ipa
```

选项（语义同上游）：`--ipa`、`--exclude PATH`、`--allow-network`、`--no-controller-replay`、
`--no-metal-hud`、`--trace CLASS.SELECTOR`、`--redirect-app-parent HOME_REL`、`--report-memory-gb N`、
`--bounded-reservations`、`--keep-original LIB`、`--entitlement KEY`、`--redirect PATH_PART=HOME_REL`、
`--touch-gestures native|map`、`--engine-touch`、`--main-executable NAME`（`CFBundleExecutable` 是启动器时，用
`Contents/MacOS/NAME` 当 bundle 主程序）。
上游的 `--profile/--identity/--team` 已去掉，签名交给 xtool。

流程：

1. **布局**：`Contents/` → `out/Mac/Contents`；framework 扁平化到 `out/Frameworks`；主程序移到 bundle 根；丢弃
   `Contents/Info.plist` 与 `_CodeSignature`。`Info.plist` 由 Mac plist 与 `tools-linux/shim/Info-ios.plist` 合并
   （加入 `UIApplicationSceneManifest` 与内存/网络/trace 开关）。
2. **Mach-O**：Python 解析 fat 取 arm64 薄片（无需 `llvm-lipo`）；LIEF 把 `LC_BUILD_VERSION` 改成 iOS 17.0 / SDK 27.1
   并去除签名。
3. **缺口分析**：解析 iPhoneOS SDK 的 `.tbd`（`gap.py`），用 `lief.MachO.Binary.bindings` 读导入（符号/库/weak），
   判断哪些库要生成 shim 或重导出（`AudioUnit → AudioToolbox`、`Cocoa → libShim_AppKit`）。
4. **分类**：ObjC 父类来自 MacOSX SDK 头文件（`objc_classes.py`，`@interface X : Y`）；查不到则按 `NSObject`。
   函数/数据按命名启发式区分。
5. **桩与 shim**：为缺失符号生成 ObjC 桩（`resolveInstanceMethod:` 打印 `SHIM MISSING`），加上
   `tools-linux/shim/overrides/` 手写覆盖；用 clang 21 编成 `libShim_<Name>.dylib`
   （`-target arm64-apple-ios17.0 -isysroot iPhoneOS.sdk -fobjc-arc`，`-framework Foundation UIKit QuartzCore
   CoreGraphics Metal GameController`，重导出，外加 `compat.c`）。
6. **Load commands**：LIEF 改写 dylib 路径（`@rpath/libShim_<Name>.dylib`、iOS 系统路径、扁平 framework 路径），
   缺 `LC_RPATH @executable_path/Frameworks` 就补上，并重写主程序。LIEF 重建 `__LINKEDIT` 后可能让
   `LC_SYMTAB.stroff` 不再对齐，所以这一步写完后再调用 `align_string_pool`（当字符串区位于文件末尾时，
   它会把未签名的文件补长 0-7 字节并更新 `__LINKEDIT`）。
7. **IPA**：把 `Payload/<App>.app` 打成 `<out>.ipa`（未签名），由 `xtool install` 签名安装。打包前转换器
   会把 Mac 的 `.icns`（`CFBundleIconFile` / `CFBundleIconName`）转成 15 张 PNG 放到 bundle 根目录，并写
   `CFBundleIcons` / `CFBundleIcons~ipad`（转换器所用 Python 需有 Pillow；没有也能装，但图标是空白）。

重建单个 shim 到已知良好 IPA 是同一脚本的子命令：

```bash
python3 tools-linux/convert_app.py rebuild-shim <Name> --ipa <known-good.ipa> [--mac-app <path.app>] ...
```

gap 步骤有两个来源。`--mac-app <path.app>` 跑与完整转换相同的 gap 分析（.app 内全部 Mach-O），
gap 符号按库名匹配到 shim：二进制为 framework 记录的安装路径未必使用与规范路径相同的版本目录
（如 `Versions/C` 与 `Versions/A`），按精确路径查找会静默丢掉整个 gap。只给 `--ipa` 时仅扫描
转换后二进制绑定到 shim dylib 的符号，可能少于完整转换的 gap 面；shim 导出的类集合必须与完整
转换一致时用 `--mac-app`。签名前 gate 会拒绝相对已知良好包丢失 objc 类的重建 dylib；
门禁还校验导出符号的类型一致性：两个 dylib 都定义的符号必须保持相同的函数/数据类别，
常量被重新导出成函数（或函数被导出成数据）都会被拒绝。

### 签名：离线 rcodesign 优先，xtool 回退

`rebuild-shim` 在能解析出签名材料时优先用 `rcodesign`（apple-codesign 的 Rust 工具）签名：
签名不需要 USB 连接、不需要已配对设备；配合 `--no-install` 时整个签名流程可以在没有 iPad 的
机器上跑完。`--signer auto`（默认）在 rcodesign、密钥/证书、描述文件、entitlements 全部可解析
时走 offline，否则回退到旧的 `xtool install` 路径；`--signer offline` / `--signer xtool` 强制
单一路径（显式 offline 缺材料时会给出精确的缺失清单，不会静默回退）。

auto/offline 下的材料来源：

- **rcodesign**：`--rcodesign PATH`；否则查 `PATH`；再否则按路径排序取第一个
  `~/ipad-poc/tools/apple-codesign-*/rcodesign`。
- **密钥/证书**：给了 `--sign-key`（PEM）+ `--sign-cert`（DER）就用它们；否则扫描
  `~/.config/xtool` 下 `data` 子目录中能被 plistlib 解析、且同时含 `privateKey.data`（PEM 字节）与
  `certificate`（DER 字节）的文件——解析失败的跳过，命中多个报错要求显式参数。运行时物化到
  `<out>/signing/`（0600）后使用。
- **描述文件**：`--sign-profile`；否则取 `--ipa` 内嵌的
  `Payload/<App>.app/embedded.mobileprovision`，写到 `<out>/signing/`。
- **entitlements**：`--sign-entitlements`；否则解析描述文件内嵌 XML plist（`<?xml` 到
  `</plist>` 之间）的 `Entitlements` 字典，写成 XML plist 到 `<out>/signing/entitlements.plist`。

签名步骤把 IPA 解到 `<out>/sign-<label>-staging/`，注入描述文件，执行
`rcodesign sign <App>.app --pem-file ... --certificate-der-file ... --entitlements-xml-file ...
--timestamp-url none`（日志 `<out>/sign-<label>.log`），确认 `_CodeSignature/CodeResources`
存在后把 `Payload/` 树重新打成目标 IPA。离线签名磁盘峰值约为 IPA 的 4 倍（原包 + 工作副本 +
staging + 签名产物）；xtool 路径维持 2.2 倍。

### 无线设备发现

`rebuild-shim --udid` 显式给 UDID。未给时 preflight 先试 `pmd3 usbmux list`（USB）；抽不到——
或 `--dry-run`（从不碰设备）——时回退环境变量 `PYMOBILEDEVICE3_UDID`（8 位十六进制 + 16 位
十六进制的 UDID 格式）。若 `PYMOBILEDEVICE3_REMOTEPAIRING` 不为 `1`，preflight 会提示设置它
（走 Wi-Fi RemotePairing 需要；工具不会替你改环境）。只有需要安装时才要求设备：离线签名 +
`--no-install` 完全不需要设备。
## 5. 从零构建并运行探针

```bash
SWIFT_ROOT=$HOME/toolchain/swift-6.4.3 \
DARWIN_ARTIFACTBUNDLE=$HOME/.swiftpm/swift-sdks/darwin.artifactbundle \
bash examples/probe-linux/build.sh          # -> examples/probe-linux/out/MacProbe-unsigned.ipa

yes yes | timeout 150 xtool install --udid <UDID> --usb examples/probe-linux/out/MacProbe-unsigned.ipa
P=~/ipad-poc/pmd3/bin/pymobiledevice3
$P developer dvt launch 'XTL-<TEAM>.com.example.macprobe'
$P developer dvt screenshot probe.png
idevicesyslog -u <UDID> | grep PROBE
```

预期日志：`PROBE device OK queue OK layer OK`、`PROBE runtime shader OK`、`PROBE pipeline OK`、
`PROBE window shown OK`；截图是粉色底上的彩色渐变三角形。

## 6. 踩坑记录

- **iOS 27 强制 UIScene**：旧式 `AppDelegate` 窗口启动即崩 `EXC_BREAKPOINT`
  （`___UIApplicationEvaluateRuntimeIssueForNoSceneLifecycleAdoption_block_invoke`）。必须加
  `UIApplicationSceneManifest` + `SceneDelegate`（见 `examples/hello-uikit/` 与 shim 的 `ShimSceneDelegate`）。
- **没有 Metal 编译器**：slim SDK 无 `metal`/`metallib`。探针改为用 `newLibraryWithSource:` 在 iPad 上运行时编译
  MSL（日志 `PROBE runtime shader OK`），或做 clear-only 兜底。
- **GameController 符号**：编译 AppKit shim 必须加 `-framework GameController`；上游 `probe/build.sh` 没有，
  会报 `_GCMouseDidConnectNotification` / `_OBJC_CLASS_$_GCController` 未定义。
- **`compat.c`**：Swift Linux 工具链没有 Darwin compiler-rt；`AppKit_RuntimeHooks.m` 引用的
  `__isPlatformVersionAtLeast`/`__isOSVersionAtLeast` 由 `tools-linux/shim/compat.c` 提供。注意下划线：C 里的
  `_isPlatformVersionAtLeast` 生成的符号是 `__isPlatformVersionAtLeast`。
- **AppKit shim 很精简**：根视图默认黑色；`NSButton`/`NSTextField` 只是桩。UI 验证请用图层（`CATextLayer`、
  `layer.backgroundColor`）；自绘/自渲染的游戏才是目标。
- **签名空间**：转换器新增 `LC_RPATH` 时，若原可执行文件 load commands 与首个 section 间只剩很少空隙，
  xtool 签名会报 `insufficient room to write code signature load command`。编译应用时加
  `-Wl,-rpath,@executable_path/Frameworks`（转换器就不再追加）或预留足够空间。
- **`dyld: mis-aligned LINKEDIT string pool`**：LIEF 重写后 `LC_SYMTAB.stroff` 可能不是 8 的倍数（某大型游戏
  的主程序、`libMediaDecoders.Mac.dylib`、`libsteam_api.dylib` 都出现过）。转换器现在在 LIEF 写回后重新
  对齐；旧版转换出的 App 可在重签前对所有 Mach-O 调用 `macho.align_string_pool`。
- **超大 IPA 撑爆 xtool 内存**：`xtool install` 的上传器（`IPAUploader.upload`）用 `Data(contentsOf:)`
  把整份签名 IPA 读进内存。30+ GB 的游戏即使在 16 GB 机器上也会在 `Connecting` 阶段报
  `Cannot allocate memory`。某大型游戏的绕法：在 `xtool install` 签名/打包期间，把
  `~/.cache/xtool/pid-*/dir-staging-*/staging/app.ipa` 硬链接出来（命令退出时会删掉），再用
  `pymobiledevice3 apps install --streaming <signed.ipa>` 安装（按 zip 条目流式传输；31 GB 经 USB 约 21 分钟）。
- **长任务要能扛住 SSH 断开**：`setsid`/`nohup` 仍属于 logind 会话作用域，SSH 一断就被杀。在 Bazzite 上
  用 `systemd-run --user --unit=... --collect --property=StandardOutput=append:...`（或 tmux/screen）。
- **xtool 安装卡住**：替换仍在运行的同 id App 时，日志停在 `[Installing] 100%`（实际往往已安装，但命令不返回）。
  先卸载旧版本，并套 `timeout 150`。
- **缺 zip**：`convert_app.py` 与示例脚本都用 Python `zipfile` 打包。
- **anisette 503**：设 `XTL_OMNISETTE_URL=https://ani.sidestore.app`。
- 最低部署目标 iPadOS 17.0；实测 iPadOS 27.4（build 24D5036h，ProductType iPad17,3）。
- **动态库注入必须进 bundle**：免费团队签名下环境变量 `DYLD_INSERT_LIBRARIES` 不生效；把 dylib 放进容器
  `Documents/` 再 `dlopen` 报 `code signature invalid`。只有放进 app bundle（`Frameworks/`，主二进制以
  `@rpath` 的 `LC_LOAD_DYLIB` 引用）才会被加载。同 bundle id 的迷你载体（主二进制 + `Frameworks/` + 约 7 个
  Mac dylib，约 33 MB）签名安装 <4 分钟，远小于全量约 21 分钟；同 bundle id 更新会保留数据容器与存档。
  免费团队的 3 个 App 名额包含测试 App。
- **设备 /tmp 配额（EDQUOT）**：`pymobiledevice3 syslog live` 不加过滤时，日志量大的游戏（os_log 洪峰
  约 5 MB/s）会把设备 `/tmp` 写满到 `EDQUOT`（Errno 122），之后 syslog 输出全为 0 字节。必须加
  `--match` 过滤并限时 ≤60s；取回后确认文件非空、PNG 截图含 `IEND` 块。0 字节先查配额，并清理设备
  `/tmp` 里的旧目录。
- **os_log 的 default 级进不了 syslog**：`os_log(OS_LOG_DEFAULT)` 的 default 级不会出现在 syslog；
  `dvt launch --stream` 只收 stdout/stderr（NSLog 格式），不中继自定义 subsystem 的 os_log。要可采集的
  日志，用 `os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_INFO, "… %{public}@")` 或 NSLog，并加静态首/尾
  标记验证通道。
- **MetalFX 帧插值（`shim/overrides/MetalFX.m` 的原型）**：开关文件放在应用的 `Documents/` 或
  `Library/Application Support/` 的任意子目录下（`mfxfi.txt`；`1`/`on`/`true`/`yes` = 开，缺省关）；
  `mfxblit.txt` 切换 async（默认）/sync。在一个 GPU 已经吃满的大型应用上，Render Scale 0.5 下 FI 开比 FI 关更慢，
  所以缺省保持 OFF；插值计数在涨但 CAFPS 不加（插值帧未上屏，根因未定位）。注意：`MTLFXTemporalScaler` 是
  `@protocol`，`NSClassFromString` 返回 nil 属正常，要查描述符类。

- **手柄：GameController → IOHID 泛化桥接（`shim/overrides/IOKit.m`，两份 shim 目录同步）**：用
  `GCController` 做数据源实现 `IOHIDManagerCreate/Open/ScheduleWithRunLoop/RegisterDeviceMatchingCallback`、
  `IOHIDDeviceCopyMatchingElements`（虚拟测试手柄 21 个元素：按钮 1..15 + 6 根轴）、`IOHIDElementGet*`、
  `IOHIDValueCreateWithIntegerValue/GetIntegerValue`、`IOHIDDeviceGetProperty`（PrimaryUsagePage/PrimaryUsage、
  VendorID/ProductID/VersionNumber/Product/Manufacturer/Transport/LocationID/SerialNumber），
  并在 observers 安装时 `setenv("SDL_GAMECONTROLLERCONFIG", "03000000362800000100000000000000,OUYA Game
  Controller,a:b0,b:b1,x:b2,y:b3,leftshoulder:b4,rightshoulder:b5,leftstick:b6,rightstick:b7,start:b8,back:b9,
  guide:b10,dpup:b11,dpdown:b12,dpleft:b13,dpright:b14,lefttrigger:a2,righttrigger:a5,leftx:a0,lefty:a1,
  rightx:a3,righty:a4,")` 让 SDL 的手柄映射认得这个身份。
  手边没有真手柄时用虚拟测试通道：把 `attach` / `detach` / `btn <i> <0|1>` / `axis <i> <val>` 写到设备上
  `<bundle>/Documents/shim_pad.txt`，shim 的定时器会读走（SDL 的 `SDLJoystick` run loop 收到设备新增回调）。
  验证：某应用的 SDL（2.0.x darwin joystick 驱动）会走 `matchCb` → `IOHIDDeviceGetProperty` →
  `IOHIDDeviceCopyMatchingElements`（日志 `SHIM IOHID copy elements dev#N count=21`）。
  已知边界：有些应用本体不轮询 SDL 摇杆；游戏内手柄动作走的可能是 Steam 桩里的
  `SteamInput/SteamController` 虚表（`shim/steam/steam_api_stub.c`）+ 设备上
  `<bundle>/Documents/shim_ctrl.txt` 的动作名通道。有些引擎启动时还会查 `/<lang>/ControllerMappings.txt`
  （文件不存在时日志 `SHIM missing file (stat): /en/ControllerMappings.txt`）。

- **屏幕虚拟手柄覆盖层（`shim/overrides/AppKit.m`，共享 shim）**：没连实体手柄时，shim 在应用窗口上悬浮一层
  触屏按键：Back/Start/LB/RB/LT/RT/X/Y/A/B + 方向键 + 左摇杆。触摸走 `ShimHidVirtualPadSet` 同一条虚拟手柄通道，
  所以没有真手柄应用也能看到手柄；连上 `GCController` 时覆盖层自动隐藏、断开恢复。左摇杆用**浮动原点**
  （落指处为圆心，偏转 = 位移/半径，死区 6%）；早先固定圆心 + 12% 死区，手指在圆里按基本为 0，看着像失效。
  日志走 `SHIMLog`，默认关（要开就放 `Documents/shim_debug.txt`）。**启动时别留 `Documents/shim_pad.txt`**：
  应用启动瞬间自己枚举 HID 时可能直接崩；等主菜单出来再 attach。游戏自己的手柄模式不认时，
  实际驱动靠翻译层（摇杆移动指针，A=左键、B=右键、X=Enter、Y=Esc）。

- **原生触摸直接喂引擎自己的 Pointer 事件（`--engine-touch`，共享 shim）。** 引擎自带触摸管理器的应用
  应该收引擎自己的 Pointer 事件而不是 NSEvent 鼠标事件。加 `--engine-touch`（Info.plist 写 `SHIMTouchPointer`）后，
  `ShimHostView` 对 UITouch 只发这些事件——不走 SDL touch、不做触摸→鼠标翻译、不装 UIKit 手势识别器——并设
  `multipleTouchEnabled = YES`（否则 UIView 只上报第一根手指，双指捏合到不了触摸管理器）。
  该开关默认关闭，其他应用保持旧的鼠标翻译。

## 7. 局限与下一步

- 真实游戏需要你**自有的 arm64 macOS 版本**；Intel-only/32 位、Mono/JIT、DRM/反篡改、商店客户端校验
  均不在范围内。
- 免费 Apple ID 只能获取免费 entitlements；`com.apple.developer.kernel.increased-memory-limit` 与扩展地址空间
  需要付费团队或预置 entitlements（大游戏可能需要）。
- 从 Steam 获取 macOS 版：`steamcmd +@sSteamCmdForcePlatformType macos +login <账号> +app_update <id>`，或
  [DepotDownloader](https://github.com/SteamRE/DepotDownloader) `-app <id> -os macos`（需自己的账号登录）。
  MachPad 不打包、不解密游戏内容。
- USB 最稳。`xtool --network` 需要带 Wi-Fi 的 `usbmuxd`（如 usbmuxd2）且先做过 USB 配对；Debian 的 usbmuxd 无网络支持。
- Apple 许可条款限制 Xcode 及其 SDK 只能在 Apple 硬件上使用，Linux 上运行属灰色地带。仅限自有设备/自有正版，不要再分发 IPA。

## 8. 真机回归验证（`tools-linux/device_verify.py`）

可复用、与应用无关的回归验证工具：按脚本化场景驱动已安装的应用跑在配对设备上，
任何偏离都会明确报错。所有行为都在 JSON 场景里声明——工具本身不内置任何设备、
bundle id、坐标、主机名或应用名——因此同一套脚本可以验证 shim 上运行的任何应用。

### 前提

- 通过 USB 可达的已配对设备（`usbmuxd` + libimobiledevice，见 §1），且 `PATH`
  中有 `pymobiledevice3`（或场景 `pymobiledevice3` 键指定的确切命令）。
- Python 3.11+，截图/屏幕对比步骤需要 **Pillow**
  （`python3 -m pip install Pillow`）。缺 Pillow 时这些步骤会明确失败——绝不静默通过。
- `transport.mode: "ssh"` 时：需要一台能经 SSH 看到设备的主机，以及
  `identity_file` 或 `password_file` 之一。密码经 `SSH_ASKPASS` 交给 ssh，
  绝不会出现在命令行里。

### 运行验证

```bash
python3 tools-linux/device_verify.py run \
    --scenario tools-linux/examples/device_walkthrough.example.json \
    --artifacts ./artifacts
```

退出码：`0` 通过 · `1` 验证失败（某步骤、崩溃规则或最终崩溃闸门失败）·
`2` 用法/IO 错误（如场景文件缺失）· `3` 自检失败或场景非法 · `4` 内部错误。
非零退出永远意味着「未通过验证」；工具绝不会把失败降级为通过。`--help` 打印用法。

### 场景 schema

`bundle_id` 与非空 `steps` 列表必填；其余都有合理默认值。未知键会被拒绝，
拼写错误会快速失败而不是被忽略。

| 键 | 含义 |
|---|---|
| `bundle_id` | 被测应用的 bundle id（必填） |
| `process_name` | `cleanup.stop_process` 使用的进程名 |
| `transport` | `{"mode": "local"}`（默认）或 `{"mode": "ssh", "ssh": {...}}` |
| `transport.ssh` | `host`、`user`、`port`、`identity_file`/`password_file`、`extra_options`、`remote_scratch` |
| `pymobiledevice3` | 命令前缀，默认 `["pymobiledevice3"]` |
| `launch` | `argv_template`（默认 `["developer","dvt","launch","--stream","{bundle_id}"]`）与 `timeout_s` |
| `self_check` | 版本/设备/已装应用/崩溃列表探测命令的覆盖项（版本探测默认 `pymobiledevice3 version`） |
| `timeouts` | `initial_s`（启动等待，默认 120）、`total_s`（硬停，默认 900）、`per_command_s`（默认 120）、`poll_s`（默认 2） |
| `input_hook` | `path`（容器内相对路径）、`actions`、`clear_first` |
| `steps` | 有序的检查步骤列表（见下） |
| `screenshot_argv_template` | 默认截图命令；`{path}` 占位符 |
| `logs` | `[{remote_path, save_as, argv_template?}]`，供 `log_check` 拉取 |
| `crash_rules` | `patterns`：正则；新增崩溃命中任一正则即失败 |
| `crash_pull_reports` / `crash_pull_argv_template` | 把命中的崩溃报告拉取到 `artifacts/crashes/` |
| `cleanup` | `files`：容器内相对路径白名单；`stop_process`：杀掉 `process_name` |

模板占位符：处处可用 `{bundle_id}` / `{process_name}`，截图目标用 `{path}`，
日志拉取用 `{remote}` / `{local}`，崩溃拉取用 `{name}` / `{out_dir}`。

步骤类型：

- `launch_and_wait` —— 启动，然后轮询进程 id，直到存活或 `initial_s` 超时。
- `wait` —— `seconds`。
- `screenshot` —— `name`（保存到 `artifacts/screenshots/`），可选
  `argv_template`。
- `input` —— `text`，或当 `text` 缺省时取 `input_hook.actions` 的下一条队列；
  可选 `clear_first`。钩子文件会被推送到应用容器的 `input_hook.path`。
- `process_alive` —— `expect_alive`（默认 true）。
- `screen_compare` —— `reference` 参考图，`mode: match`（默认；差异比例超过
  `max_diff_ratio`（默认 0.05）即失败）或 `changed`（差异比例低于
  `min_diff_ratio`（默认 0.01）即失败）；可选 `region [x, y, w, h]` 与
  `pixel_tolerance`（默认 24）。
- `overlay_absent` —— 当屏幕仍与 `reference` 匹配（差异比例 ≤
  `max_diff_ratio`，默认 0.02）时失败，即已知的遮挡层仍在屏幕上。
- `crash_check` —— 当出现相对基线新增、且命中 `crash_rules.patterns` 的崩溃
  报告时失败。
- `log_check` —— `source`（某个 `logs[].save_as`）或内联 `remote_path`；
  `expect` 子串必须存在，`forbid` 子串必须不存在。

截图参考图依次在 `artifacts/screenshots/`、artifacts 目录、以及按给定路径解析。

### 产物

`--artifacts` 下：`transcript.log`（每条命令含退出码与输出尾部；
`password=`/`token=`/`api_key=` 之类的值会脱敏）、`screenshots/`、`logs/`、
`crash_baseline.txt`、`crash_new.txt`，以及 `summary.json`（逐步状态、崩溃
增量、清理报告、结论行）。

### 崩溃看增量，不看总数

运行**之前**已存在的崩溃报告会记为基线，永远不会让检查失败；只有运行期间
新增、且命中 `crash_rules.patterns` 的报告才会。最终崩溃闸门会在最后一步之后
再查一次，因此晚到的崩溃仍会让本次运行失败。

### 清理边界

清理只触碰场景声明的内容：`cleanup.files` 白名单（向这些容器路径推送一个空
文件），以及 `stop_process` 时声明的 `process_name`。它绝不卸载、绝不清空数据
容器、绝不触碰未声明的路径。清理在成功与失败时都会运行；清理错误会被记录，
但绝不会掩盖结论。

## 9. 音频桥接（macOS 应用）

macOS 应用通过音频图（AUGraph/AudioUnit）发声、通过 CoreAudio HAL 枚举设备。
这两条路径在 iOS 上都没有同形对应物：macOS 输出单元（`auou/def`、`auou/genr`）
在 iOS 上没有对应组件，打开即失败，系统音频 XPC 服务还会在后台不断重试、刷屏
日志。三层通用覆盖层补上这个缺口。转换器按库名自动加载
（`shim/overrides/<Name>.m`），无需额外链接参数或手工编译步骤。

### 覆盖层做什么

- `CoreAudio.m` —— 在 CoreAudio HAL 上呈现一个假的内置输出设备
  （`AudioObjectGetPropertyData*` / `AudioObjectSetPropertyData` 接口面）：
  设备与流枚举、采样率（48 kHz、float32 立体声）与声道布局查询全部有应答，
  先探测设备的应用能找到一个可信的输出，而不是直接失败。
- `AudioToolbox.m` 与 `AudioUnit.m` —— 把 AUGraph/AudioUnit 输出单元改写为
  iOS RemoteIO 单元（`auou/rioc`），吞掉 `CurrentDevice` 属性设置（由假设备
  应答），并在音频图启动前以 Playback 类别激活 `AVAudioSession`。
  `AVAudioSession` 通过 `dlopen` + `objc_msgSend` 触达，因此 shim 不新增
  链接依赖。
- 音频文件与队列播放（`AudioFile`、`AudioQueue`）不受影响，仍走真实系统库。

两个覆盖目录（`shim/overrides/` 与 `tools-linux/shim/overrides/`）持有逐字节
一致的副本，与 shim 树其余部分保持同步。`AudioUnit` 沿用既有的
`AudioUnit → AudioToolbox` 重导出规则（第 4 节）；每个音频覆盖层与所有其它
覆盖层一样，编译进各自的 `libShim_<Name>.dylib`。

### 边界

- 只做音频：这些覆盖层绝不触碰签名、账户、provisioning 或 bundle id。
- 源码与此文档不含任何应用专用名称、私有路径或凭据；全部以通用
  macOS/iOS 音频 API 表述。
- 日志有上限：每次调用的 shim 日志在固定行数后停止，渲染回调统计只在固定
  检查点输出。
- 真机发声是单独的验证步骤：本节描述的是源码层面的桥接；依赖它的应用在
  视为可用之前，仍需在真机上确认实际出声。

## 10. 原生文本输入桥接

macOS 的文本输入经由平台文本系统到达应用：文本框成为第一响应者，系统键盘与
输入法（含中文 IME 组合）把已提交文本送进文本客户端的
`insertText:replacementRange:`，按键事件由 `-[NSView interpretKeyEvents:]`
解释。iPad 上 shim 的假 AppKit 没有这套机制，于是文本框能聚焦、显示光标，
却没有键盘，文本也永远到不了应用。AppKit 覆盖层（`libShim_AppKit`）内置
一个通用桥接（`shim/overrides/AppKit.m`，与 `tools-linux/shim/overrides/`
逐字节一致），不依赖任何具体应用或引擎：

- **检测** —— 应用文本子系统开始编辑时，会创建平台文本客户端（实现
  `insertText:replacementRange:` 的 AppKit 视图，例如 SDL 的 cocoa 字段编
  辑器），加入窗口并调用 `makeFirstResponder:`。shim 的假 `NSWindow`/`NSView`
  用类查询 + 实现检查识别这一契约（缺失符号桩也会按需装上同一选择器，所以
  解析到的方法实现不能是桩），把客户端交给桥接；权威目标是窗口
  `makeFirstResponder:` 聚焦的客户端——无关的 `addSubview:` 客户端不会覆盖已
  聚焦的字段编辑器——客户端被移出父视图时再拆除。
- **输入面** —— 桥接给引擎一个真实但近乎不可见的 `UITextField` 作为 UIKit
  输入面：屏幕底部 1×1 点、alpha 0.02，自动更正、自动大写、拼写检查与智能
  引号全关。真实文本框是唯一能在应用 active、窗口 key 时可靠唤起系统键盘
  （含中文 IME 组合）的 UIKit 视图（手写的 `UITextInput` 视图在真机上从未
  弹出过键盘）。字段 delegate 经
  `textField:shouldChangeCharactersInRange:replacementString:` 捕获已提交
  文本，按平台文本系统的原样转给引擎客户端的 `insertText:replacementRange:`；
  组合态用 `markedTextRange` 判断、以小标签预览、组合期不提交；键盘退格被
  重新注入为硬件删除键事件。文本归引擎所有，字段自身不累积文本。
- **延迟创建（冷启动安全）** —— 引擎在启动期、应用尚未 active 时挂上文本
  客户端。此刻创建 UIKit 输入面并使其成为第一响应者，会与 CoreFoundation
  通知中心的惰性初始化及引擎自身的启动注册竞态（文本输入系列卡观察到的
  冷启动 SIGSEGV）。因此 attach 只记录客户端指针：不创建视图、不触碰第一
  响应者，等应用 active 且启动完成后（attach 后 ≥2 秒延迟创建，每秒复查、
  至多 15 秒）才创建，或由 `kb` / `text` 调试命令按需创建。桥接不经 shim
  的钩子注册路径注册任何 `NSNotificationCenter` 观察者；钩子仍对每次转发
  注册加同一把锁串行化、丢弃异常输入，shim 自身的通知 post 也共用该锁
  （post 与注册竞态撕裂同一惰性状态）。桥接唯一的注册是 block API 的
  `UIKeyboardWillShow` 诊断，在延迟创建时执行——竞态窗口之后。
- **调试通道** —— 脚本输入文件接受 `text <utf8>`（经桥接真实投递路径送文本）、
  `mark <text>` / `unmark`（经预览标签暂存并提交组合；真实 IME 组合无法从调试
  通道驱动——方法限制）、`del`（注入删除键）、`kb`（按需创建输入面并唤起键盘），
  无需 IME 即可自动化验证中文文本；这些命令只在调试通道，不改变产品行为。
- **文本投递** —— 已提交文本（`insertText:`，含多字节 IME 输出）按平台文本
  系统的原样转给引擎客户端的 `insertText:replacementRange:`；组合文本在用户
  选定候选词前留在本地。退格被重新注入为硬件键盘路径使用的同一种按键按下
  事件，应用自身的按键处理（选区、字段限制）看到的是真实按键。
- **物理键盘** —— `-[NSView interpretKeyEvents:]` 现在把自插入字符转给接收者
  的文本客户端契约，物理键盘经应用既有路径产出文本。
- **拆除** —— 客户端消失或第一响应者移走时，桥接让隐藏字段 resign，并把
  第一响应者还给根控制器（硬件键盘路径恢复）。

边界：桥接基于契约——无内存地址、偏移、应用名或私有路径；自动更正与自动大写
关闭（编辑归应用管）；组合文本预览是普通标签，不是富文本视图；隐藏字段是
诊断级输入面（1×1、近乎不可见），产品级字段界面不在范围内。它在现有
`libShim_AppKit` 管线内编译；真机键盘行为（IME 组合、候选栏、焦点切换）必须
在设备上确认之后，依赖它的应用才算可用。

## 11. 系统集成桥接：剪贴板、弹窗与文件选择器

macOS 应用通过 NSPasteboard（剪贴板）、NSAlert（弹窗）与 NSOpenPanel /
NSSavePanel（文件选择器）接触系统。AppKit 覆盖层现在把这四者桥接到对应的
UIKit 实现：

- **NSPasteboard → UIPasteboard** —— +generalPasteboard /
  +pasteboardWithName:、changeCount（shim 自有计数，每次变更递增）、
  clearContents、declareTypes:owner:、addTypes:owner:、setString:forType: /
  stringForType:、types、writeObjects: 与 readObjectsForClasses:options:
  （NSString / NSURL）。内容按字符串桥接：文本走 UIPasteboard.strings，
  文件 URL 走其绝对字符串。
- **NSAlert → UIAlertController** —— messageText / informativeText / alertStyle
  / icon 保留；addButtonWithTitle: 追加按钮（第一个默认样式，第二个 cancel
  样式）。runModal 在当前 UI 上下文呈现弹窗并阻塞等待调用方选择，返回
  NSAlertFirstButtonReturn (1000)、NSAlertSecondButtonReturn (1001)、
  NSAlertThirdButtonReturn (1002)…；beginSheetModalForWindow:
  completionHandler: 非阻塞呈现并以同一按钮序号回调。
- **NSOpenPanel / NSSavePanel → UIDocumentPickerViewController** —— runModal
  呈现 import 模式选择器，选中返回 NSModalResponseOK (1) 与所选
  URLs / URL，取消返回 NSModalResponseCancel (0)。allowsMultipleSelection、
  allowedFileTypes（扩展名尽力映射为 UTI）与 allowedContentTypes 生效；
  nameFieldStringValue / canCreateDirectories 仅记录并写日志——iOS 选择器
  不能预命名文件或创建目录，这两项保持尽力而为。

等待逻辑复用 shim 的 UIKit 上下文：游戏线程即主线程（UIKit 经
ShimStartUIKitOnFiber 跑在独立栈上，或直接由 -[NSApplication run] 进入），
模态等待用 CFRunLoopRunInMode 泵主运行循环——与 -[NSApplication
nextEventMatchingMask:...] 用的是同一个泵——因此呈现弹窗不会卡死游戏循环。
每条路径都有兜底：没有可呈现的视图控制器、或等待超过 120 秒时，桥接写日志
（含调用方帧栈，与旧的仅日志 NSAlert 桩一致）并返回经典桩默认值，不会挂死
应用。

调试通道（shim_input，仅调试用——产品行为不受影响）：pbwrite <utf8...> 写
系统剪贴板字符串，pbread 读回并记录内容/长度，alert <标题>|<内容> 经桥接
弹出 NSAlert，pick 经桥接弹出 NSOpenPanel；alertok / pbdismiss / pickcancel /
pickok 以程序方式结束当前屏幕上的弹窗/选择器（本设备无法向系统弹窗注入点按），
使真机运行能确定性验证每个桥接。pickok 把 Documents 下第一个文件作为选择结果，
runModal 即返回 OK 与真实 URL。

边界：桥接是通用 macOS API 面——无应用名、无可执行偏移、无私有路径；剪贴板
按字符串桥接文本与 URL（富类型不在范围）；保存面板在 iOS 上不能预命名文件；
弹窗/选择器等待上限 120 秒，超时回退桩默认值。真机验证（剪贴板往返、弹窗
呈现/结束与调用方返回值、选择器取消/选中）按构建记录在私有 proof 日志。


## 12. 触觉桥接（ForceFeedback / HIDAPI 震动）

macOS 应用通过两条路径触发的震动：ForceFeedback 框架（FF* C API，源自
DirectInput）与 SDL 的 HIDAPI 震动（经 IOHIDDeviceSetReport 的输出报告）。
两条路径在 iOS 上都不存在：ForceFeedback 框架没有对应物，IOHID 输出报告也
无处可去（桩返回 -1，应用因此记录发送错误）。两个通用覆盖层把两条路径都
桥接到 iOS 原生触觉：

- **ForceFeedback.m**（`libShim_ForceFeedback`）—— 实现生成桩层过去只回
  0/NULL 的全部十个 FF* 入口。设备/效果生命周期（FFCreateDevice →
  FFDeviceCreateEffect → FFEffectSetParameters → FFEffectStart →
  FFDeviceSendForceFeedbackCommand / FFDeviceReleaseEffect →
  FFReleaseDevice）由有界句柄表维护（8 设备、16 效果，槽位复用、重放前
  先停——不泄漏），FFEffectStart 触发共享触觉 helper。能力查询
  （FFDeviceGetForceFeedbackCapabilities / _Property）返回显式失败，绝不
  写入布局无法验证的调用方缓冲区；FFIsForceFeedback 返回 0，保持与桩
  构建相同的引擎可见行为。签名出处：有公开原型注释的入口遵循
  ForceFeedback.h API；其余按防御方式处理（参数不透明、不解引用无法验证
  的调用方内存）——见文件头注释。
- **IOKit.m** —— IOHIDDeviceSetReport（SDL HIDAPI 震动的落点）现在尽力
  解析输出负载（电机字节；原始负载写日志），触发同一 helper 并返回 0，
  震动路径得以完成而不是记录发送错误。IOHIDDeviceGetReport 保持 -1 桩：
  能力探测继续回答「无报告」。

共享 helper（`ShimHapticsFire`，由 `libShim_ForceFeedback` 导出）播放
UIImpactFeedbackGenerator（按强度 light/medium/heavy；冲击事件是瞬时的，
较长的「持续」请求在本路径退化为单次脉冲），并在运行时探测 CoreHaptics
（dlopen + 类/方法存在性 + 带守卫的 `+supportsHaptics` 类调用）以记录
可用性。本构建未接 CoreHaptics 的 pattern 播放：构建工具的 framework
列表不在本次改动范围内，而且在 iPad 硬件（无 Taptic Engine）上
CHHapticEngine 本来也会报告不支持触觉。带 Taptic Engine 的设备是真实
pattern 播放的后续目标。

**硬件限制（如实记录）：** iPad 没有 Taptic Engine——物理震动属设备能力
限制，不是桥接失败。桥接通过日志验证（helper 被调用、走的路径、
CoreHaptics 探测结果），而不是通过「感受到」的震动。

调试通道（shim_input，仅调试用——产品行为不受影响）：
`rumble [low] [high] [ms]` 触发一次震动（强度 0..1，默认 0.7/0.7/300ms）
并记录所走路径；`rumble stop` 停止运行中的 pattern。FF/HID 桥接的每次
调用与结果都经 SHIMLog 记录——默认关闭，在应用容器创建
`Documents/shim_debug.txt` 开启（至多每秒复查一次），删除即关闭。

边界：桥接是通用 macOS API 面——无应用名、无可执行偏移、无私有路径；
句柄表有界；能力查询拒绝写入无法验证的缓冲区；真机验证（探测日志、
重复触发稳定性、基线界面）按构建记录在私有 proof 日志。
## 13. 帧节奏：CVDisplayLink → CADisplayLink 桥接

macOS 应用通过 CoreVideo 的 CVDisplayLink 控制渲染节奏：为显示器创建
link、查询其名义刷新周期、并（可选）在每次刷新收到输出回调。iOS 没有
CVDisplayLink——原生机制是 CADisplayLink。CoreVideo 覆盖层
（`libShim_CoreVideo`）把 CVDisplayLink C API 桥接到 CADisplayLink：

- **创建**（CVDisplayLinkCreateWithCGDisplay / CreateWithActiveCGDisplays /
  CreateWithCGDisplays）返回不透明句柄，背后是一个保存显示器 id、回调与
  状态的小对象。Create 交出 +1 引用、Release 配对释放
  （CFBridgingRetain/CFRelease），因此反复创建/释放既不泄漏 run loop 计时器
  也不留野指针——link 持有其 target，句柄一定活过任何待处理的主线程
  invalidate。
- **Start / Stop / IsRunning** 驱动加入主 run loop
  （NSRunLoopCommonModes）的 CADisplayLink，preferredFrameRateRange 为
  60..maximumFramesPerSecond。所有 run loop 操作都调度到主线程（调用方已在
  主线程时直接执行）。Stop 暂停 link（恢复便宜），Start 恢复；只有 Release
  会 invalidate。
- **GetNominalOutputVideoRefreshPeriod** 返回 CVTime{1, 屏幕刷新率, 0}：把
  帧预算算成 timeScale/timeValue 的应用得到屏幕刷新率——ProMotion 屏为
  120，60 Hz 屏为 60（彼处行为不变）。
  GetActualOutputVideoRefreshPeriod 以 double 返回同一周期（秒/帧）。
  GetCurrentTime 填写 CVTimeStamp（version 0；videoTimeScale = 刷新率、
  videoRefreshPeriod = 1、videoTime 按帧计数、hostTime = mach_absolute_time()、
  rateScalar = 1.0）。
- **SetOutputCallback** 保存回调；每个 tick 以 macOS 兼容的 CVTimeStamp
  对（inNow/inOutputTime）与 flags 调用它。回调返回非 kCVReturnSuccess 会
  暂停 link（macOS 语义）。从不设回调的应用保持 link 状态存活（帧仍计数；
  屏幕保持抬升的节奏）。

与场景级 ProMotion 请求的关系：AppKit.m 在窗口场景连接时添加一个全局
CADisplayLink（ShimRequestHighRefreshRate），让 iPadOS 把屏幕抬到 60 Hz
以上。桥接在每个 CVDisplayLink 句柄 Start 时添加一个 CADisplayLink；两者
共存——各自设置 preferredFrameRateRange 60..maximumFramesPerSecond，只会
强化（绝不冲突）场景请求。60 Hz 屏幕上两者都不抬升，保持 vsync 节奏。

验证：存在 `Documents/shim_debug.txt` 时，SHIMLog 打印
create/start/stop/invalidate/dealloc 及存活句柄计数，另有前 2 个 tick 与之后
每 300 个 tick 一条（带所用刷新率）；泄漏检查比较反复进出后的存活计数。

边界：桥接是通用 macOS API 面——无应用名、无可执行偏移、无私有路径；
句柄不透明，macOS API 为 NULL 安全处入口亦 NULL 安全；use-after-release
为未定义行为，与 macOS 契约相同。
## 14. 网络桥：libcurl → NSURLSession

macOS 应用经 libcurl 访问网络（遥测、云同步、webhook）。iOS 没有 libcurl，
且转换出的应用默认不得联网，因此转换时在 Info.plist 写入
`SHIMBlockNetwork=true`（`convert_app.py --allow-network` 可翻转）。
override `shim/overrides/libcurl.m` 在 NSURLSession 之上实现 curl 的
easy/multi/slist 接口面：

- **句柄**保存 URL、方法、头、体、超时、重定向策略、TLS 校验开关、
  写/头回调指针与错误缓冲。`curl_easy_setopt` 覆盖 HTTP 栈实际用到的
  选项编号（URL、POSTFIELDS/SIZE、HTTPHEADER、WRITEFUNCTION/WRITEDATA、
  HEADERFUNCTION、ERRORBUFFER、TIMEOUT/CONNECTTIMEOUT(_MS)、
  FOLLOWLOCATION、MAXREDIRS、SSL_VERIFYPEER/VERIFYHOST、USERAGENT 等）；
  未知选项返回 CURLE_OK 并记录一次日志。`curl_easy_reset`/`duphandle`
  与 `curl_slist` 系列均已提供。
- **curl_easy_perform** 构造 NSMutableURLRequest（TLS 默认校验证书与主机名；
  CURLOPT_SSL_VERIFYPEER=0 放宽，等同 curl -k），用临时（ephemeral）
  NSURLSession data task 执行，调用方在信号量上等待、完成回调在会话自有
  队列运行。调用方绝不会是会话线程，因此即使调用方是主线程也无死锁；
  应用未设超时有安全上限兜底。响应体与头经 WRITEFUNCTION/HEADERFUNCTION
  按 curl 语义回传（写回调未消费完 offered 字节即以 CURLE_WRITE_ERROR
  失败）。
- **结果**进入 getinfo（RESPONSE_CODE、EFFECTIVE_URL、TOTAL_TIME、
  SIZE_DOWNLOAD、HEADER_SIZE 等）；失败把 NSURLError/状态码映射为 CURLE_*
  并把消息写入 ERRORBUFFER；curl_easy_strerror 反向映射。多句柄可并行
  驱动（每次 perform 独立会话/队列；仅日志加锁）。
- **网络开关属于打包层而非 shim 层。** SHIMBlockNetwork=true 时全局阻断
  协议让每个会话加载失败、传输降级为 CURLE_COULDNT_CONNECT——转换器承诺
  的优雅离线行为。要让某个构建真正联网，用 --allow-network 转换或在打包
  时把 plist 键置 false；桥接随即执行真实请求。

调试通道（shim_input，需 `Documents/shim_debug.txt`）：`http <url>` 经桥接
发 GET，`httppost <url> <body>` 发 POST；日志行只含 host、状态码、字节数
与错误码——绝不含头、体、令牌或凭据。

边界：通用 libcurl 接口面——无应用名、无硬编码地址或凭据、不记录敏感
内容；重定向跟随以 NSURLSession 行为为准（公共 API 不提供拒绝跟随的
手段），cookie/FTP/SMTP 选项接受但不复现。
## 15. 游戏服务桥：成就与云存档

把进度绑在平台服务上的游戏（Game Center 成就、iCloud 云存档）在服务缺失时
往往直接不可用。游戏服务桥让这类路径离线也能走通，并在平台能力确实缺失时
优雅降级。

### 桥接做什么

* `shim/overrides/AppKit_GameServices.m`（与其余 `AppKit_*.m` 一样编入
  `libShim_AppKit.dylib`）暴露一组 C 接口（`ShimGS_*`）：成就上报/清除/查询/
  进度，云存档 put/get/del/exists/size/list。GameKit 用 `dlopen` 运行时加载、
  绝不链接，shim 的依赖集合（rebuild-shim 门禁的 deps 检查）因此不变；桥接
  也不定义任何 Objective-C 类，门禁的导出类集合比较保持平稳。云后端是
  `NSUbiquitousKeyValueStore`（Foundation 自带），兜底是 `Documents/cloudsave/`
  目录。
* `shim/steam/steam_api_stub.c` 把 `STEAMUSERSTATS_INTERFACE_VERSION012`
  （引擎实际请求的版本——已在游戏二进制中按字符串核实）与 `...013`、以及
  `STEAMREMOTESTORAGE_INTERFACE_VERSION001` 映射到 vtable：逐个记录被调用的
  槽位并经 `dlsym(RTLD_DEFAULT, ...)` 路由到桥接。槽位索引按 Steamworks SDK
  头文件声明顺序推断（未经真实客户端验证），逐槽日志可供真机运行确认或
  纠正映射；不确定的槽保持零桩。

### 降级策略与 entitlement 边界

桥接全部运行时探测：GameKit 类/选择器缺失、本地玩家未认证、键值存储抛异常，
都意味着"不可用"——此时各入口返回失败码、按去重原因各记一次日志，引擎保持
原有离线行为（桥接缺席时 steam 桩返回原零桩结果）。两条平台边界要写明：

* **Game Center** 需要 `com.apple.developer.game-center` entitlement。
  免费/个人签名 profile 不带它，此类 profile 上本地玩家永远无法认证，成就
  保持未上报——桥接会如实记录，而不是伪造成功。
* **iCloud 键值存储**需要 iCloud/ubiquity 容器 entitlement。缺失时
  `NSUbiquitousKeyValueStore` 仍可作为本地存储工作（数据留在应用容器内）但
  永不同步；状态行会注明。若存储直接抛异常，桥接回退 `Documents/cloudsave/`。

这里不伪造任何服务：无令牌、无假玩家、无虚构同步。仅面向用户拥有的游戏，
且桥接是通用的——不含应用名、地址或凭据。

调试通道（shim_input，需 `Documents/shim_debug.txt`）：`ach <id>` 上报成就；
`achstatus` 打印 GameKit 可用性/认证状态/云后端与原因；`cloudput <key> <value>`
写一个云存储键；`cloudget <key>` 读回（日志含大小与截断预览）；`clouddel <key>`
删除一个键。

## 16. 场景生命周期：旋转、分屏、外接屏

默认情况下，转换后的应用以 `UIRequiresFullScreen=true` 和单场景清单打包：
场景锁定在设备全屏、单一方向。这是对 Mac 应用最安全的配置（单窗口、单尺寸、
无多任务意外），但也意味着应用无法旋转、无法被 iPad 多任务调整尺寸。本节记录
让旋转与尺寸变化安全的可选场景生命周期支持。

### Plist 配置

`Info-ios.plist` 模板（`tools-linux/shim/`、`shim/`、
`examples/probe-linux/`——保持字节一致）现在设置：

* `UIRequiresFullScreen` 为 `false`，允许 Slide Over / Split View /
  Stage Manager 调整场景尺寸；
* `UISupportedInterfaceOrientations`（竖屏、左横屏、右横屏）与
  `UISupportedInterfaceOrientations~ipad`（全四向，含倒置竖屏），允许系统
  旋转场景。

`UIApplicationSupportsMultipleScenes` 刻意保持 `false`。已评估但放弃外接屏
场景配置（`UIWindowSceneSessionRoleExternalDisplay`）：启用多场景后系统可能
为外接显示器连接第二个场景，而围绕单一全屏窗口构建的 Mac 应用对第二场景没有
明确行为——出现不可用第二画面的风险大于收益。shim 仍做了防御（见下）：若平台
真的送来外接屏场景，只记录日志并忽略，而不是崩溃或抢走主窗口。

### Shim 行为

`shim/overrides/AppKit.m`（字节一致镜像到
`tools-linux/shim/overrides/`）新增：

* **方向报告**：根视图控制器实现 `supportedInterfaceOrientations`（iPad 全
  方向、iPhone 除倒置外全方向）与 `shouldAutorotate` = YES，系统才会旋转并
  调整场景。
* **变化扇出**：`viewWillTransitionToSize:withTransitionCoordinator:`、
  `viewDidLayoutSubviews`、`traitCollectionDidChange:` 检测尺寸/方向/特征
  变化。每次变化时，shim 把 UIKit 窗口 frame 同步到实时屏幕边界，重新同步每个
  游戏窗口的逻辑 frame（经 `ShimLogicalScreenBounds`，读实时边界），并重发
  `NSWindowDidResizeNotification`（`ShimNotify ... @"DidResize"`）——与引擎
  在 macOS 上处理窗口 resize 所用的通知相同。引擎重新查询
  `[NSScreen mainScreen] frame`（现在返回实时边界）并重建渲染目标。触摸注入
  在事件时读取同一组实时辅助函数，因此无需单独失效坐标缓存。
* **日志**：`SHIM scene resize ...`、`SHIM scene orientation ...` 与几何
  快照（`SHIM scene screensize ...`），含窗口/屏幕/逻辑边界、显示缩放与方向。
* **外接屏**：`scene:willConnectToSession:` 检查 `session.role`；外接屏场景
  只得到一个普通窗口和一行日志——不挂游戏窗口、不装虚拟手柄、不请求
  ProMotion、不做启动交接。主场景不受影响。

### 调试通道

两个新的 `shim_input` 命令（向 `Documents/shim_input.txt` 推文件）：

| 命令 | 作用 |
| --- | --- |
| `screensize` | 记录当前窗口/屏幕/逻辑边界、显示缩放与方向 |
| `orient l\|p\|u\|d` | 经 `requestGeometryUpdateWithPreferences:`（iOS 16+，`respondsToSelector` 保护）请求几何更新（左横屏/竖屏/倒置/右横屏）；失败只记日志，绝不致命 |

### 局限

* 尺寸变化支持已通过静态检查与调试通道验证；完整的真机旋转/分屏运行留给设备
  验证环节（卡 15b）。
* 引擎对运行中尺寸变化的反应取决于引擎本身：有的引擎在
  `NSWindowDidResizeNotification` 上干净地重建渲染目标，有的可能需要自己的
  resize 路径。shim 提供通知与实时边界；某个引擎能否正确重绘是引擎特有的。
## 17. 原生崩溃上报

转换后的应用运行在 iOS 上，过去会产生 macOS 崩溃报告的故障，现在只会在
设备崩溃日志里留下系统 `.ips` 文件——shim 侧没有任何故障位置痕迹。shim
现在为两条故障路径都加上默认崩溃报告：硬件信号与未捕获 ObjC 异常。报告
是通用的：不含应用名、地址或私有路径，也绝不改变正常执行。

### 信号路径（`shim/overrides/libSystem.m`）

构造器为六个致命信号（`SIGSEGV`、`SIGBUS`、`SIGABRT`、`SIGILL`、`SIGFPE`、
`SIGTRAP`）安装兜底处理器，带 `sigaltstack` + `SA_ONSTACK` + `SA_SIGINFO`，
即使故障冲破了线程栈也能运行。安装了自己 handlers 的游戏保持现有行为：
shim 的 `sigaction` 钩子仍把它们包成 `ShimFault`（记录日志，然后委派或
落到默认动作）。默认处理器只在没有安装任何 handler 时触发。触发时它：

* 向 stderr 打印一行 `SHIM CRASH signal N (...) si_addr=... tid=... time=...
  pc=... lr=...`，并把同样内容追加到应用容器内的
  `Documents/shim_crash.log`（固定文件名；只在首次崩溃时创建）；
* 经帧指针链最多走 32 帧，每帧用 `dladdr` 符号化（模块 basename + 相对
  偏移 + 符号名）；
* 恢复 `SIG_DFL` 并重抛信号，让 iOS 仍写它的 `.ips` 报告、进程照常
  死亡——崩溃绝不吞掉。

处理器按构造就是 async-signal-safe：经真实 libc 的 `write(2)`（shim 自己的
`open`/`stat`/`dladdr` 覆盖经 `RealLibc` 绕过）、无 malloc、无锁、无
Foundation。处理器自身崩溃会被检测，内核默认动作照常进行。无崩溃时零
开销：不碰文件、不改行为。

### 异常路径（`shim/overrides/AppKit.m`）

构造器安装未捕获异常处理器（`NSSetUncaughtExceptionHandler`），把异常
name、reason 与 `callStackSymbols`（最多 32 帧）记录到 stderr 与同一个
`Documents/shim_crash.log`，然后转给之前的处理器（若有），所以什么都不
吞掉、应用安装的处理器照常运行。异常仍按原样传播。

### 调试通道

三个 `shim_input` 命令（需 `Documents/shim_debug.txt`）故意崩溃进程，
端到端验证报告：

| 命令 | 作用 |
| --- | --- |
| `crashsegv` | 触发 `SIGSEGV`（信号路径） |
| `crashabort` | 触发 `SIGABRT`（信号路径） |
| `crashexc` | 抛出未捕获 `NSException`（异常路径） |

### 与系统 `.ips` 的关系与限制

* 系统 `.ips` 崩溃报告仍会写——shim 在重抛前恢复默认动作，所以什么都没
  丢；shim 报告是附加证据，不是替代。
* `Documents/shim_crash.log` 在应用容器内、追加写；它是诊断证据，不是
  永久日志——想要干净读取就在运行之间清掉。
* 帧遍历用帧指针链（async-signal-safe）；不带帧指针编译的引擎可能给出
  更少帧——pc/lr 对总会记录。
* 真机验证（crashsegv/crashabort/crashexc 产生报告行、容器文件与系统
  `.ips`）按构建记录在私有 proof 日志。
## 18. 模组平台服务：UGC 桥接

支持用户生成内容的游戏会通过 Steam API 查询平台创意工坊服务。没有 Steam
客户端时，这些调用原本只返回通用零桩，游戏内「额外内容」/模组界面因此一
直是空的，也没有诊断线索。`shim/steam/steam_api_stub.c` 现在以安全降级方式
回答常见的 `ISteamUGC` 查询，并逐槽记录日志。

### 桥接做什么

* `vt_ugc` 是新 vtable，覆盖推断的 `ISteamUGC` v015 布局（槽位序号按
  Steamworks SDK 头声明顺序推断；未对真实客户端验证）。
  `STEAMUGC_INTERFACE_VERSION015`（引擎实际请求的版本，子进程二进制字符串
  已验证）与 `...021` 都映射到它。
* 已回答槽位安全降级：`GetNumSubscribedItems`→0、`GetSubscribedItems`→0、
  `GetItemState`→0（无/未安装）、`GetItemInstallInfo`/`GetItemDownloadInfo`
  →false 且出参填 0、`GetItemTitle`/`GetItemMetadata`/`GetQueryUGCResult`
  →0/NULL、`SubscribeItem`/`UnsubscribeItem`/`SetUserItemVote`→0、
  `DownloadItem`→false、`CreateQueryUGCRequest`/`GetQueryUGCNumItems`→0、
  `GetItemUpdateProgress`→0。未知槽保持零桩。
* 每个已回答槽位通过 `gs_log_slot(2, slot, ...)`（tag `ugc`）记录一次，
  真机运行可确认或修正推断的映射；日志行顺序揭示引擎真正调用的槽位。
* 指针参数仅在既有 `gs_ptr_ok()` 判定为合理用户态指针时才写入，错误句柄
  绝不会写坏调用方内存。

### 行为与边界

* 启动与非 UGC 路径不变：未知接口仍回落全零 `vt_default`；从不请求 UGC
  接口的进程看不到任何差异。
* 桥接是通用的：无应用名、无私有路径、无凭据。
* 槽位序号是推断；逐槽日志是修正通道。真机验证（哪些槽触发、顺序如何）
  按构建记录在私有 proof 日志。

## 19. 能力与内存日志真实性

shim 通过日志行向应用上报设备能力与内存，这些日志必须说真话。两类行：

* **真实探针**记录调用方实际收到的值。`supportsFamily` 与
  `supportsTextureSampleCount` 查询真实 Metal 设备
  （`[d supportsFamily:]` / `supportsTextureSampleCount:`）并原样记录该值。
  `SHIM Metal featureSet yes:` 汇总行在钩子安装后通过被钩取的方法查询生成，
  列出的正是调用方看到的值。
* **刻意覆盖**必须显式标注。macOS 家族特性集（`fs >= 10000`）在 iOS 上不存在；
  引擎在设备能力检测时会询问它们。`shim/overrides/Metal.m` 对该家族强制返回
  YES，让应用把 GPU 当作 macOS 级处理。强制分支的日志写作
  `override: force YES (macOS family; iOS GPU lacks it natively)`——绝不
  引用底层的 0 再附带自相矛盾的 "reporting 1"。强制分支照旧返回 YES；只有
  日志文本变了，渲染行为不变。

内存上报遵循同一规则。设置 `SHIMReportedMemoryGB`
（`convert_app.py --report-memory-gb`）时覆盖生效，每条携带被覆盖值的日志都写
`override` 并并排打印真实值：

* `SHIM sysctl hw.memsize override: reporting N GB (real M GB)`（及 mib 形式）
  —— `libSystem.m` 拦截 `hw.memsize` / `hw.physmem` 的 `sysctlbyname` /
  `sysctl`。
* `SHIM reporting N GB of RAM override: NSProcessInfo physicalMemory forced via
  SHIMReportedMemoryGB` —— `AppKit_RuntimeHooks.m` 替换
  `-[NSProcessInfo physicalMemory]`。

没有 plist 键就没有覆盖：真实 sysctl 值原样通过，不记覆盖行。`SHIM STATS`
行从不是覆盖：`mem` 是 `task_info(TASK_VM_INFO).phys_footprint`，`avail` 是
`os_proc_available_memory()`——都是运行中进程的真实测量。

所有能力/内存行都走 `SHIMLog`（默认关；`Documents/shim_debug.txt` 开启），
即仓库统一的日志规则。静态守卫在 `tools-linux/tests/test_log_truth.py`：日志
文本与实际返回值一致、覆盖显式标注、真实查询支撑日志值、双镜像字节一致、无
应用专有内容泄漏。

真机验证（哪些行出现、覆盖标注在位、汇总与逐调用行一致）按构建记录在私有
proof 日志。

## 20. 动态库加载：dlopen 路径重定向

shim/overrides/libSystem.m 里的 libc 文件调用重定向覆盖 open/stat/access/...，
但游戏用绝对路径 dlopen() 一个库时根本不经过它们：dyld 自己解析路径。为虚拟化
文件系统构建的引擎交给 dlopen() 的正是它们用于数据的那套前缀路径（SHIMPathRedirects
的键）；没有钩子时加载器对每个候选路径都报 "no such file"。

shim 现在 interpose 了 dlopen 与 dlopen_preflight（libSystem.m 里的 __DATA,__interpose
表）。被拦截的入口把路径先过与 libc 文件调用相同的 Redirect() 链——SHIMPathRedirects、
app 父目录重定向、大小写不敏感匹配——再把改写后的路径交给真实加载器；真实加载器
通过真实 libc 解析，shim 永不重入自己的入口。NULL 或空路径原样通过；改写后的路径
放在线程局部缓冲区里，不同线程上的并发加载互不冲突。重定向不认识的路径原样传递，
系统库加载不受影响。

加载失败时，被拦截的入口回退到 bundle 内同名库：取请求路径的 basename，先试
`<bundle>/Frameworks/<basename>`，再试 `<bundle>/<basename>`，返回第一个加载成功的。
bundle 路径直接交给真实加载器，回退永不重入重定向链（无递归），所有尝试都在同一个
重入守卫之下。回退覆盖**每一次**失败的 `dlopen`/`dlopen_preflight`，而不只是被重定向
的路径：引擎可能把重定向链不认识的库名或路径（例如扩展玩法模块）交给 `dlopen()`，
没有回退时这类失败是静默的——调用方只拿到 NULL，模块就此缺失。dyld 初始化窗口与
重入窗口保持纯直通：那里触碰配置或文件系统不安全。每个入口与结果都会写 stderr
（`SHIM dlopen <stage>: in=...`，stage 有 pass / redirected / direct / fallback-hit /
fallback-miss 及 preflight 对应项），前提是 `Documents/shim_debug.txt` 存在；日志只含
路径，不含敏感数据。`dlopen_preflight` 同样处理（它只探测不加载）。

静态守卫在 tools-linux/tests/test_system_integrations.py：interpose 表在两个覆盖树
都存在、两树保持字节一致、真实加载器解析永不调用 shim 自己的被拦截符号，回退先试
Frameworks/ 再试 bundle 根、不重入重定向链，且断言回退同时挂在被重定向与非重定向
两条失败路径上。

### dlsym 拦截（SHIMDlsymSlot）

Win32 仿真引擎用 dlsym(RTLD_NEXT, "chdir"/"open"/...) 按名字解析 libc 函数。真实
libSystem 在加载顺序里排在 shim dylib 之前，这些查找会绑定到真实 libc，绕过上面所有
路径重定向。拦截 dlsym 本身也帮不上忙：查找发生在 shim 自己的代码运行之前。

shim 改为改写主可执行文件里的一个槽位。转换器把可执行文件的 _dlsym 懒指针偏移写进
Info.plist（SHIMDlsymSlot，十六进制字符串）。加载时构造器（ShimPatchGameDlsym）从
主镜像头解析该偏移，把 shim_dlsym 写进去。shim_dlsym 用本 dylib 回答重定向链覆盖的
文件函数（open/fopen/stat/lstat/access/chdir/mkdir/rmdir/unlink/remove/rename/
readlink/realpath/statfs/opendir/freopen/utimes），其余一律转发给真实 dlsym（经真实
libc 解析）。其他镜像保持各自的绑定不变，影响范围只有一个可执行文件。

SHIMDlsymSlot 缺席时构造器是 no-op：不需要该钩子的应用不受影响。被改写的槽位会写
到 stderr（SHIM dlsym slot patched:），启动日志能看出钩子是否已挂载。

### 虚拟根映射（VirtualRootMap）

Win32 层以 "/" 寻址资产树的引擎会构造出 /Assets/...（某个顶层资产目录）这类绝对路径，
它们指向原机器的根，在本机磁盘上并不存在。没有映射时每次探测都报 ENOENT。

VirtualRootMap（RedirectOnly 的最后一环）把这类绝对路径映射到转换后的布局：跳过真实
系统根（/var/、/usr/、/System/ 等）与已存在的路径，然后依次探测数据容器（Documents、
Documents/Assets）与 app 包平台根子目录（Contents/Resources、Contents/Assets、
Contents）；第一个存在的探测结果生效。都不匹配时回退到容器内可写默认路径。chdir/
open/stat 链由此能在设备上解析引擎的虚拟资产根。

## 参考

- 上游：<https://github.com/zorrobyte/macos-on-ios-public>（MIT），commit `c2562a33`
- xtool：<https://github.com/xtool-org/xtool>；Linux 安装：<https://xtool.sh/documentation/xtooldocs/installation-linux>
- Playport 的 Linux-only 构建说明：<https://github.com/playportdev/playport/blob/main/docs/decisions/0002-linux-only-build.md>
- pymobiledevice3：<https://github.com/doronz88/pymobiledevice3>
- LIEF：<https://lief.re/>

# HarmonyOS 工程

本目录是 dsh-Go 的 HarmonyOS / OpenHarmony 壳工程（oh-flutter + ArkTS）。它与 `runtime/ohos/`（原生运行时、libnode、打包脚本）和 `tooling/ohos/`（构建、签名、审计脚本）配合使用；Android 构建不读这里。

本仓与上游 dsh-Go 的结构性差异（新增哪些目录、改了哪些核心文件、rebase 时保留什么）见 [CHANGES-FROM-UPSTREAM.md](CHANGES-FROM-UPSTREAM.md)。

## 构建链路总览

从改代码到装上手机一共七个环节。**只有 Dart AOT 必须在 macOS 上做**（GitHub Actions 的 macos runner），其余环节在 Linux 或 Windows 上都能完成。

```mermaid
flowchart TD
    dev["① 开发机 · 任意系统<br/>写 Dart、ArkTS 壳与构建脚本"] --> push["② git push 到 ohos/** 分支"]
    push --> ci["③ GitHub Actions · macOS runner<br/>编 Dart AOT"]
    ci --> aot["artifact：ohos-aot-&lt;sha&gt;<br/>arm64-v8a/ + flutter_assets/"]
    dev --> nat["④ Linux 构建机（容器 dsh-ohos-build）<br/>build-hap-libs.py → 5 个 .so<br/>compose-runtime.py → dsh-runtime-rawfile.zip"]
    aot --> pack["⑤ 打包机（Linux）<br/>check-arkts.sh --full + hvigor<br/>拼出未签名 HAP"]
    nat --> pack
    pack --> unsigned["未签名 HAP<br/>audit-hap.py 逐项核对"]
    unsigned --> sign["⑥ 签名机 · 任意有 JDK 的机器<br/>AGC 调试证书 + 调试 Profile<br/>hap-sign-tool.jar sign-app"]
    sign --> install["⑦ 手机 · HarmonyOS / OpenHarmony<br/>hdc install + aa start"]
```

图里 ①②④⑤⑥⑦ 都能在 Linux 或 Windows 完成；只有 ③ 被限制在 macOS，因为 3.47 配套的 `gen_snapshot`、`frontend_server` 只发布了 macOS 版。

**各环节的替代路径与验证状态**（区分「已验证」「未验证」「已证不可行」）：

| 环节 | 已验证做法 | 其他路径 |
|---|---|---|
| ① 开发 | Windows 上用 build 脚本；Linux 同样可改 | macOS 开发（理论可行，未实测） |
| ② 推送 | `git push` 到 `ohos/**` 触发 CI | `workflow_dispatch` 手动触发（未在本仓配） |
| ③ Dart AOT | GitHub Actions macos-latest → `ohos-aot-<sha>` | 本机 macOS 直接 `flutter build hap`（应与 CI 等价，未对比验证）；Linux 用 OBS 的 3.12.2 `gen_snapshot`（快照格式不匹配，**已证不可行**）；Windows 回退 OBS 3.12.2（kernel 130/138 不匹配，**已证不可行**） |
| ④ 原生库 | 全量构建 libnode（约 80 分钟） | `ensure-libnode.sh` 按输入指纹复用旧产物（已验证 exit 0，可省 80 分钟）；ccache 加速（构建脚本未启用，未实测） |
| ⑤ 打 HAP | `check-arkts.sh --full` + 公开 hvigor | DevEco Studio 直接打开 `app/ohos`（缺 flutter-hvigor-plugin，**不可行**）；上架用 Command Line Tools 的 HarmonyOS 分支重打（未验证，本机只有 OpenHarmony 公开 SDK） |
| ⑥ 签名 | AGC 调试证书 + 调试 Profile + `hap-sign-tool.jar` | 发布证书签名（未验证，作者没有发布证书）；自建 p12 + 自签 Profile（鸿蒙不允许自签 Profile，未验证） |
| ⑦ 安装 | `hdc install` 签名包 + `aa start` | 手机文件管理器打开 HAP（待确认）；应用市场上架（未上架，需发布证书 + 审核） |

用 [oh-flutter](https://atomgit.com/oh-flutter/flutter_flutter) 3.47.9-ohos 构建，最低 API 26（模板的 `compatibleSdkVersion`，也是这一版 Flutter 引擎的要求）。

```sh
FLUTTER_OHOS=/path/to/flutter-ohos/bin/flutter \
DSH_OHOS_NATIVE_LIBS=/path/to/hap-libs/arm64-v8a \
DSH_NODE_HEADERS=/path/to/node-v24.22.1/src \
  tooling/ohos/build-hap.sh
```

`DSH_OHOS_NATIVE_LIBS` 是 `runtime/ohos/native/build-hap-libs.py` 的输出（见 `runtime/ohos/node/BUILD.md`），只在本次构建放进 `entry/libs/arm64-v8a`，缺任何一个库都直接失败。

## 下载与安装（unsigned HAP）

- Release 页面的 HAP 是 **unsigned** 的：仓库不保存任何签名材料（证书、Profile、p12 密钥都不入库），所以别人下载后不能直接安装。
- 安装顺序：先按下面的「签名」小节用 AGC 调试证书签一遍，再 `hdc install`；或者在文件管理器中打开签名后的 HAP。
- 伙伴素材包（工坊角色包所需的 Live2D 运行库）是专有资产，**不入仓库**；公开 CI 产物因此是 `-nopack.hap`（`.github/workflows/ohos-hap.yml` 注释原文：`no licensed companion pack; release maintainers inject whale-girl.zip locally before publishing.`）。某个 Release 的 HAP 是否内置该素材包，以该 Release 的说明为准。

## 现状

- 测试包从 2026-11-06 起在 HBN-AL00、2026-11-29 起在 HBP-AL00（均为 HarmonyOS 7.0.0.111 / API 26）上旁加载安装运行，本机引擎、远程主机、语音、通话都在用；还没有上架应用市场。各通道的协议和尚待真机确认的边界在 `docs/design/harmonyos/`，总览是那里的 `README.md`。
- 和 Android 的差别按功能处理：能做的直接用同一套界面，做不到的由 `androidSystemFeaturesProvider` 隐藏，用户能看到的差别写在 `docs/guide/harmony/`。没有手机操控（换成系统操作）、App 外的宠物和悬浮条、无障碍。
- 仓库里的权限是联网、读网络状态、振动、麦克风、持久文件授权（`FILE_ACCESS_PERSIST`）及远程连接可选静音模式所用的普通后台权限（`KEEP_BACKGROUND_RUNNING`）。文件走系统选择器，不申请 `READ_MEDIA`。读剪贴板（`READ_PASTEBOARD`）和本机任务保活（`KEEP_BACKGROUND_RUNNING_SYSTEM`）是受限权限，只在 debug/device 签名的包里由 `tooling/ohos/hap-distribution.py` 加上，应用市场版本没有。
- 远程连接默认使用系统短时任务。开启静音实验后，退后台时额外尝试音频长时任务，只写全零 PCM；系统可能通知、拒绝或中止，不保证延长后台时间，也不重试当前后台周期。
- 图标是 1024px 分层图，来自 `app/assets/brand/tile.svg`；三个备用图标和两个快捷方式图标由 `tooling/ohos/make-launcher-icons.py` 生成。
- 长按桌面图标有新对话和语音输入。最近对话发不到桌面，公开的 `shortcutManager` 没有发布接口。语音输入只在系统说明是桌面快捷方式拉起时才开麦克风，其他应用带同样参数只会开新对话。
- 设置 › 主题可以换桌面图标（`bundleManager.setAlternateIcon`），也可以把自己的图片做成桌面快捷方式（AppGallery Kit，见 `docs/design/harmonyos/platform-channels.md`，真机表现待确认）。
- 伙伴小屋有一张 2×4 的桌面卡片（`CompanionFormAbility`、`ets/widget/pages/CompanionCard.ets`），点开回到小屋；卡片只在 App 运行时更新。
- 冷启动有启动动画（`dsh/launch`），设置 › 主题可以换自定义启动画面。系统启动页的图标不能跟着备用图标换，所以系统启动页上总是默认图标。

## 签名

签名材料（证书 `.cer`、Profile `.p7b`、密钥库 `.p12`）不放进仓库；本仓库的脚本默认从 `~/keys/dsh-ohos` 读取，那只是作者本机的路径，你可以换成自己的目录。

1. **取 UDID**：`hdc shell bm get -u` 输出的是 64 位 UDID；`hdc list targets` 里的是 16 位序列号，AGC 会拒收，别混用。
2. **AGC 准备材料**：在 AppGallery Connect 里添加设备（填上面的 64 位 UDID）→ 创建调试证书（`.cer`）→ 创建调试 Profile（`.p7b`）→ 下载；本地还要有一个对应别名的 p12 密钥库。
3. **本地签名**（`hap-sign-tool.jar` 在 Command Line Tools 的 `sdk/*/toolchains/lib` 下）：

```sh
java -jar hap-sign-tool.jar sign-app -mode localSign \
  -keyAlias <别名> -signAlg SHA256withECDSA \
  -keystoreFile dshgo.p12 -keystorePwd <pwd> \
  -appCertFile dshgo-debug.cer -profileFile dshgo-debugDebug.p7b \
  -inFile entry-default-unsigned.hap -outFile dshgo-signed.hap

java -jar hap-sign-tool.jar verify-app -inFile dshgo-signed.hap
```

4. **装机**：`hdc install dshgo-signed.hap`，或手机上用文件管理器打开签名后的 HAP。
5. **启动**：`hdc shell aa start -a EntryAbility -b com.xuduanfeng.dshgo`（bundleName 以 `AppScope/app.json5` 为准；本 fork 默认是 `com.xuduanfeng.dshgo`）。

注意事项：

- 调试 Profile 只认 AGC「设备管理」里登记过的 UDID。换一台手机要重新添加设备、重新下载 Profile，否则安装会报签名/设备不匹配。
- p12 密码不要写进日志、截图或提交。
- 锁屏时 `aa start` 会报 `10106102 The device screen is locked`，先解锁再启动；开发者模式不能自动解锁。
- `hdc install` 报 `install failed due to grant request permissions failed` 时，先确认用的是带调试 Profile 的签名包；受限权限只在 debug/device 签名包里开启。

## 测试包

Linux 上就能从源码打到装上手机，只有 Dart 产物要借 macOS runner：

1. 推到 `ohos/**`（或 `claude/harmonyos-ohos`），`.github/workflows/ohos-compile.yml` 编出 `ohos-aot-<sha>`（`arm64-v8a/`、`flutter_assets/`）。
2. 本机准备原生库（`runtime/ohos/native/build-hap-libs.py`，见 `runtime/ohos/node/BUILD.md`）和运行时（`runtime/ohos/package/compose-runtime.py`，输出 `dsh-runtime-rawfile.zip`）。
3. `check-arkts.sh --full --hms-stubs --aot … --native … --runtime … --node-headers …` 打出未签名 HAP，并用 `audit-hap.py` 逐项核对。
4. `tooling/ohos/device.sh install <hap>` 用仓库外的签名材料（默认 `~/keys/dsh-ohos`，AGC 调试证书和 profile）签名并装到连着的手机；`device.sh log` 取日志。第一次在新手机上装见 `docs/design/harmonyos/first-device.md`。

伙伴包不在仓库里。要让测试包带上它，用 `tooling/ohos/bundle-companion-pack.py --aot <ohos-aot-sha> --pack <zip> --out <dir>` 把它加进 Dart 产物，再把 `--out` 交给第 3 步的 `--aot`（见 `docs/design/companion.md`）。

## 依赖

插件的鸿蒙实现在 `pubspec_overrides.ohos.yaml`，按 tag 锁定，只在构建 HAP 时生效。`material_ui`、`cupertino_ui`、`xterm`、`gpt_markdown` 没有鸿蒙 fork，它们的 `switch (defaultTargetPlatform)` 因为多出 `TargetPlatform.ohos` 而编不过，构建时由 `tooling/ohos/vendor_platform_switches.py` 复制到 `.vendor` 并让 `ohos` 走 android 分支。框架里长按振动、长按拖选的放大镜、滚动时工具栏淡出直接读 `defaultTargetPlatform`，`ThemeData.platform` 改不到，由 `tooling/ohos/patch_framework.py` 在 SDK 里改这几处分支（Dart 由 Actions 编译，所以要走那边才生效）。`flutter_webrtc` 没有鸿蒙实现，远程连接会自动退回中继。`share_plus`、`connectivity_plus` 没有可用的公开 fork，由 ArkTS 侧实现它们的通道（`HmsSharePlugin.ets`、`ConnectivityPlugin.ets`）。

## 宿主

| 步骤 | Linux | macOS arm64 |
|---|---|---|
| `flutter create` / `pub get` / `analyze` / `test` | 可以（要先去掉 pub 缓存里 `fluttertpc_dart_native` 对 `Abi.ohos*` 的引用：官方 Dart 没有这些成员，定制 Dart 没发 Linux 版） | 可以 |
| `flutter build hap` | 不行：3.47 配套的 `gen_snapshot`、`frontend_server` 只发布了 macOS 版，OBS 上的 Linux 版还是 Dart 3.12.2，快照格式对不上 | 可以 |
| `hdc install`、真机调试 | 可以 | 可以 |

`hvigor`、`ohpm` 来自 HarmonyOS Command Line Tools（要登录华为账号下载），版本跟 DevEco 26.0.0。OpenHarmony 公开 SDK 只够编原生库，打不了能装到华为手机的 HAP。

## ArkTS 检查

```sh
JAVA_HOME=/path/to/jdk tooling/ohos/check-arkts.sh --sdk /path/to/ohos-sdk/linux
```

真编译，不是类型擦除：公开源的 hvigor 6.26.9 → restool → ets-loader 严格 ArkTS → es2abc → 未签名 HAP，不用登录，下载一次后可以断网跑。它在临时副本上工作，诊断按文件写进 `<work>/diagnostics.txt`，有错误或有文件没进字节码就退出 1；警告默认不算失败，`--werror` 才算。`--with-forks` 把 `pubspec_overrides.ohos.yaml` 的七个 fork 一起编。

`--full` 再往前一步，打出除签名外完整的 HAP：Dart 产物来自 Actions 的 `ohos-aot-<sha>`，原生库来自 `build-hap-libs.py`，运行时来自 `compose-runtime.py`，`libdsh_host.so` 由 hvigor 走 `entry/src/main/cpp/CMakeLists.txt` 现编。之后 `tooling/ohos/audit-hap.py` 把 HAP 里的每个库、每个运行时文件和输入逐一核对。

```sh
JAVA_HOME=/path/to/jdk tooling/ohos/check-arkts.sh --sdk /path/to/ohos-sdk/linux --full \
  --aot /path/to/ohos-aot-sha --native /path/to/hap-libs/arm64-v8a \
  --runtime /path/to/dsh-runtime-rawfile.zip --node-headers /path/to/node-v24.22.1/src
```

- 这个 HAP 的 `compileSdkType` 是 OpenHarmony。加上签名就能装到华为手机上运行（上面的测试包就是这样来的），但上架应用市场要用 Command Line Tools 走 HarmonyOS 分支重打。
- `entry/build-profile.json5` 的 `ignoreResourcePattern` 不能删：restool 默认丢掉所有以点开头的文件，运行时清单里有 180 个，缺一个安装就失败。
- 用的是 OpenHarmony 分支，公开 SDK 只有这个。HMS 才有的 API 靠 `--hms-stubs` 的非官方声明编过调用方；设备上用的是系统自带的真 HMS，每项能力以真机结果为准，真 HMS SDK 没在这里编过。
- 不带 `--full` 的 HAP 不能运行：没有原生库，没有 Dart 产物。
- 工具不查的东西：权限名、分层图标的键名和图片内容；`entry` 下与 `AppScope` 同名的资源会被遮蔽，改坏了也不报。依赖里的部分类型错误会被降成警告。

## 配套插件（可选，非官方）

以下插件由同一作者维护，独立仓、MIT 许可，不在本移植仓的 AGPL 范围内。

**本仓不内置用量面板**：状态条、费用面板与每轮费用脚注全部由 `dsh-go-usage-hud` 插件提供，装插件才显示（1.4.1+13 起；更早的 fork 版本曾把同一份功能内置在桥里，与插件同时启用会重复出现两个「复制用量」按钮）。

| 插件 | 用途 | 安装 |
|---|---|---|
| `dsh-go-usage-hud` | 状态条、用量与费用面板、每轮费用脚注（需安装，本仓不内置） | 插件管理器搜索 `dsh-go-usage-hud`，或 `plugin_manager install_bundle dsh-go-usage-hud@latest --registry=https://registry.npmjs.org/` |
| `dshgo-session-admin` | 列出 / 永久删除本机会话（需引擎 `dshGoDeletionVersion = 2`，本仓 1.4.x 已含） | 同上，包名 `dshgo-session-admin` |
| `dshgo-transcript-import` | 把已有聊天记录导入成新的 DSH 会话（任意 DSH 宿主可用） | 桌面/网页：`dsh plugin --profile web add dshgo-transcript-import`；dsh-Go：插件管理器 |

三个包都已在 npm 发布。dsh-go-market 的市场收录 PR（#229/#230/#231）还在等维护者合并，合并前按上表命令行安装，合并后可直接在「适配 DSH Go」分区搜索。

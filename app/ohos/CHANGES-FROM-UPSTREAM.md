# 与上游的差异 · Changes from upstream

> 基线：`ccch1mneyyy/dsh-Go` `main`（2026-11-30 抓取）。本仓 `main` 相对上游：**ahead 54 / behind 66**，**163 个文件**（修改 139、新增 23、删除 1）。
> 数字会随上游前进而变化，以 [compare](https://github.com/ccch1mneyyy/dsh-Go/compare/main...xuduanfeng:dsh-Go:main) 为准；本文件只列**结构性差异**，不逐 commit。
>
> English abstract: this fork is upstream dsh-Go + a HarmonyOS / OpenHarmony port (`app/ohos`, `runtime/ohos`, `tooling/ohos`) + small engine and plugin-kit enhancements. Per-subsystem deltas are in the tables below; the bridge itself differs by **two lines**.

## 1. 一句话定位

本仓 = 上游 dsh-Go 1.4.1 主线 + 鸿蒙 / OpenHarmony 移植 + 少量引擎与插件 SDK 增强。Android 部分跟随上游（上游改动通过 rebase 带入），鸿蒙部分是本仓独有。

## 2. 新增

| 路径 | 是什么 |
|---|---|
| `app/ohos/` | HarmonyOS ArkTS 壳与 oh-flutter 工程：生命周期、Loopback HTTP、附件文件插件、UTD 类型声明、shortcuts、`module.json5` |
| `runtime/ohos/` | 鸿蒙专用运行时：插件安装器 / store / preload、发布通道、进程与文件系统适配、`compose-runtime.py` 打包 |
| `runtime/ohos/vendor-overrides/` | 4 个上游包的本地覆盖（`dsh-api-session-controller`、`dsh-attachment-local`、`dsh-client-file-upload`、`dsh-experimental-inspector` 的 worker）+ `apply.sh` + `SHA256SUMS` |
| `tooling/ohos/` | 构建、签名、审计脚本（`build-hap.sh`、`check-arkts.sh`、`device.sh`、`audit-hap.py` 等）与 `fork-fixes/` 补丁（含图片选择器修复） |
| `docs/guide/harmony/` | 鸿蒙版使用说明（中文 18 页 / English 18 页） |
| `app/lib/state/host_read_state.dart` | 主机已读状态同步：列表红点、后台回合完成后不被误标已读 |
| `app/lib/state/image_probe.dart`、`ohos_file_pick.dart` | 图片尺寸探测（超大图不进请求）、鸿蒙文件选择器 |
| `packages/dsh_client/lib/src/session_status_api.dart` | 会话状态查询客户端 |
| `runtime/patches/provider-image-side-limit.diff` | 图片单侧边长限制补丁（避免超大图拖垮请求） |
| `app/lib/ui/plugins/native/composer_banner.dart` | 插件原生横幅组件；桥侧自 1.4.1+13 起已回退，组件保留但无数据不渲染 |
| `runtime/tests/native-*.test.mjs` | 原生插槽测试（banner、cost-card、usage-hud、seams） |

## 3. 修改（按子系统）

| 子系统 | 文件数 | 改动性质与原因 |
|---|---|---|
| `app/lib/` | 47 | 鸿蒙适配与体验修复：文件选择、图片探测、SSH 引导重构（`remote_bootstrap.dart` ±478 行）、已读同步、l10n、酒馆 / 工坊等小改 |
| `app`（其余） | 35 | `app/ohos` 壳 12、`app/assets/skills` 12（插件开发文档与 kit 副本）、`app/pubspec.yaml`（版本 `1.4.1+13`）、`app/test` 测试 |
| `runtime/ohos/` | 23 | 运行时适配：插件安装 / store / preload、发布索引、进程守卫、`compose-runtime`；为鸿蒙补齐 Android 上依赖的特权接口 |
| `sdk/plugin-kit/` | 14 | 插槽 schema 与 manifest 解析扩展；与 `app/assets/skills/dsh-go-plugin/` 是同一套文件的副本，改动需两边同步 |
| `docs/` | 10 | 插件插槽 / 稳定性文档、鸿蒙指南、原生插件协议 |
| `packages/dsh_client/` | 3 | `dsh_go_api.dart`、`session_status_api.dart`、`dsh_client.dart` |
| `runtime/patches/` | 3 | `pins.json`、`series` |
| `runtime/bridge/…/lib/index.js` | 1 | **桥侧唯一改动**：移除内置用量面板注册（+2 −1），费用 / 用量改由 npm 插件 `dsh-go-usage-hud` 提供 |
| `README.md` / `README.en.md` | 2 | 社区 fork 横幅、鸿蒙安装段、Tested on 表、配套插件指引 |

## 4. 删除与同步策略

- **删除 1 个**：`app/test/remote/ssh_start_completion_test.dart`（−515 行，SSH 引导重构后并入其他测试）。
- **同步上游**：按上游 tag / main rebase，本清单即「rebase 时必须保留的补丁集」，逐项对照比重放 54 个 commit 快。
- **冲突高发文件**（rebase 时优先看）：
  - `app/lib/remote/ssh/remote_bootstrap.dart`（本仓 ±478 行）
  - `app/lib/state/chat_state.dart`、`app/lib/plugins/native/native_model.dart`
  - `runtime/bridge/dsh-go-bridge/lib/index.js`（保留「不注册内置」这一处）
  - `sdk/plugin-kit/**` 与 `app/assets/skills/dsh-go-plugin/**`（两处副本要同步改）
  - `runtime/ohos/**`、`app/ohos/**` 上游基本不动，冲突少，但上游新增接口时要回来适配
- **落后提示**：生成本清单时本仓 behind 66（上游 main 已前进），rebase 前先看 `runtime/ohos` 是否有上游新接口需要适配。

# Local AOT on Linux x64 — acceptance checks and pit table

Companion to [local-aot-linux-x64.md](local-aot-linux-x64.md) (the SOP).

## Acceptance on device

- audit-hap OK: runtime `missing/wrong/extra = 0`, `identicalToInput: true`,
  expected bundleName/versionCode/permissions in module.json.
- Scroll-fix three proofs: hold position while streaming scrolls; hold position
  across WLAN off/on replay; badge tap jumps to tail.
- Local-engine three-piece set: host = on-device; node process threads ≥ 60;
  the PC-side session list gains **no** new session (rules out remote
  fake-alive). Cold-boot three times and send one real local message expecting
  a real reply.

## Pit table

| Symptom | Root cause | Fix |
|---|---|---|
| pub get hangs, cache never grows | pub.dev direct black-hole | `PUB_HOSTED_URL=https://pub.flutter-io.cn` |
| pub re-resolves everything, plugin API drift | lock hosted url ≠ mirror | sed lock URLs or restore lock; never commit churn |
| flutter_tools "SDK not found" | missing `<root>/26/toolchains/hdc` | `ln -s 26.0.0 26` in the SDK copy given to flutter_tools |
| build dies silently in nohup | missing HOS_SDK_HOME/OHOS_SDK_HOME | export both in the wrapper |
| hvigor opens AGC login | `flutter build hap` path | assemble + check-arkts direct hvigor |
| prepare-forks argparse error | bare invocation | mode flag required (`--package-config` / `--verify-package-config` / …) |
| prepare-pasteboard SHA refusal | stale embedding/dl cache from old pin | rm `~/.cache/dsh-ohos-arkts-check/{dl,embedding}` |
| install error 9568289 | debug/device distribution ACL | store-style apl=normal profile + debug cert |
| sign-app "Param required" | missing `-signAlg` | `-signAlg SHA256withECDSA` |
| sign-app param error | `-keyPass/-storePass` names | `-keyPwd/-keystorePwd` |
| verify-app "Not support file" | `.pem` outputs | use `.cer` / `.p7b` |
| hdc install "no such file" | absolute path prefixed with cwd | cwd-relative path |
| audit-hap "manifest must be first" | runtime zip entry order | manifest.json first entry |
| local engine segv after ready | stale runtime zip without intl-segmenter fallback | recompose runtime (SOP §6), self-check guard |
| kernel/snapshot format mismatch | mixing 3.47.9 and 3.50 artifacts | one pin per work dir; clear caches |

## What still needs macOS

Nothing. CI keeps macOS runners as a fallback only; the whole chain runs on
Linux x64 since 3.50.0+ohos-1.4.3.

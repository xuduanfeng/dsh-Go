# Local AOT on Linux x64 (oh-flutter 3.50+)

Build the dsh-Go HarmonyOS HAP entirely on Linux x64 (no macOS runner):
toolchain → Dart AOT → unsigned HAP → signing → install. Verified 2026-12-30/31
in the `dsh-ohos-build` container (Arch, glibc 2.44) on
`oh-flutter 3.50.0+ohos-1.4.3` (commit `bb9d925b9ef471de9a13e266bf6567a390a98d1f`):
vc88 and vc92; vc92 passed 3/3 local-engine cold boots plus a real local reply.
Acceptance checks and the pit table live in
[local-aot-linux-x64-checks.md](local-aot-linux-x64-checks.md).

## 1. Scope

- Since **3.50.0+ohos-1.4.3** the release ships a Linux x64 host Dart SDK and
  `gen_snapshot`; 1.4.2 is superseded (defective), skip it. Older lines
  (3.47.9-ohos-1.0.0, Dart 3.13) still need macOS for AOT.
- Never mix kernel generations across pins (3.47.9 artifacts verified at
  kernel 138; 3.50 differs). Re-pin embedding/HARs and clear caches (§7).
- Memory: `gen_snapshot` peaks ~4.7 GB used in a 16 GB WSL2 VM. Stop the five
  RAGFlow containers before AOT (`docker stop ragflow-ragflow-cpu-1
  ragflow-mysql-1 ragflow-minio-1 ragflow-redis-1 ragflow-infinity-1`),
  `docker start` them afterwards.
- CN network: `pub.dev` direct black-holes; use the mirror (§4). atomgit
  release downloads work direct.

## 2. Toolchain

```sh
git clone --branch 3.50.0+ohos-1.4.3 <oh-flutter/flutter_flutter mirror> flutter-ohos
cd flutter-ohos && ./bin/flutter --version   # bootstrap + precache
```

Bootstrap/precache fetch the customized host SDK from the release:
`dart-sdk-linux-x64-ohos.zip` (~252 MB) and `dart-sdk-ohos-linux-x64.zip`
(~8.5 MB). The tag object is not a commit; detached HEAD on `bb9d925b…` is
expected. Keep the toolchain at a stable path (`/build/350/flutter-ohos`) and
put its `bin` first on `PATH` for every Dart/Flutter call.

## 3. SDK layout

- Unpack OHOS SDK parts under `/build/sdk`; re-extract the `toolchains` zip to
  repair its dangling symlinks.
- `check-arkts.sh --hms-stubs` generates a private HMS-stub SDK root via
  `prepare-sdk.py`.
- flutter_tools recognises the SDK only when `<root>/26/toolchains/hdc` exists:
  `ln -s 26.0.0 26` in the SDK copy handed to flutter_tools (the private stub
  root already carries this link).
- Export **both** `HOS_SDK_HOME` and `OHOS_SDK_HOME` in every build shell.

## 4. Pub resolution (from the repo root)

```sh
cd /build/src/dsh-go/app
cp ohos/pubspec_overrides.ohos.yaml pubspec_overrides.yaml
export PUB_HOSTED_URL=https://pub.flutter-io.cn
dart pub get
python3 -I -B ../tooling/ohos/vendor_platform_switches.py
python3 -I -B ../tooling/ohos/prepare-forks.py \
  --package-config .dart_tool/package_config.json \
  --output ohos/.vendor/forks --overrides pubspec_overrides.yaml
dart pub get
python3 -I -B ../tooling/ohos/prepare-forks.py \
  --verify-package-config .dart_tool/package_config.json --output ohos/.vendor/forks
```

Order matters (vendor appends `.vendor` paths to the overrides).
`prepare-forks.py` needs a mode flag; a bare call is an argparse error.
The lockfile's `hosted url` must match the mirror or pub re-resolves everything
and drifts; sed the lock URLs or restore the lock afterwards — never commit
lock churn.

## 5. Dart AOT (still in app/)

```sh
flutter assemble \
  -dTargetPlatform=ohos-arm64 -dBuildMode=release -dTreeShakeIcons=false \
  -dDartDefines=RU5BQkxFX0ZMRVhfT1ZFUkZMT1c9ZmFsc2U= \
  --output=build/ohos-aot ohos_aot_bundle_release_ohos-arm64
```

Mirrors `.github/workflows/ohos-compile.yml:141-148` (`-dTargetFile` defaults to
`lib/main.dart`, omitted). Check `app.so` is ELF aarch64 with the expected Dart
feature string, and `AssetManifest.bin` / `NativeAssetsManifest.json` (ohos_arm64
mapping) exist.
Do not use `flutter build hap`: hvigor triggers an AGC auto-signing login.

## 6. Recompose the runtime (mandatory, repo root)

`check-arkts.sh`/`build-hap.sh` only consume an existing runtime zip. A stale
zip silently ships old code — how vc88/89/91 lacked the `intl-segmenter.mjs`
fallback and crashed on small-icu libnode's native `Intl.Segmenter`. Chain per
`tooling/ohos/ci/package-hap.sh:26-46`. `$NODE` = pinned node
(`nodeVersion` in `runtime/ohos/package/composition.json`), `$NPM` = pinned npm
(`installation.npmVersion` there), `$WORK` a scratch dir, `$PREPARED` the
prepare-inputs `--out` dir, `$ESBUILD` the esbuild prefix built below:

```sh
cd ..   # repo root
mkdir -p "$ESBUILD"
cp runtime/ohos/node/build-tools/package.json runtime/ohos/node/build-tools/package-lock.json "$ESBUILD/"
(cd "$ESBUILD" && "$NPM" ci --ignore-scripts)   # provides esbuild@0.27.3
python3 runtime/ohos/package/prepare-inputs.py --target ohos \
  --node "$NODE" --npm "$NPM" --cache "$WORK/npm-cache" --out "$PREPARED"
NODE_PATH="$PREPARED/process/node_modules" \
  "$NODE" runtime/ohos/process/build-rg-regex.mjs "$ESBUILD"
python3 runtime/ohos/package/compose-runtime.py --target ohos \
  --dsh-prefix "$PREPARED/dsh" --process-prefix "$PREPARED/process" \
  --target-report "$PREPARED/target-report.json" \
  --prepared-inputs "$PREPARED/prepared-inputs.json" \
  --regex-artifact runtime/ohos/process/build/re2js-unicode.mjs \
  --esbuild-prefix "$ESBUILD" \
  --runtime-core app/ohos/entry/src/main/ets/runtime/RuntimeCore.ets \
  --node "$NODE" --imports-report "$WORK/imports.json" --out <composed>
```

`--node/--npm/--cache/--imports-report` are required paths;
`--prepared-inputs/--target-report` are the JSON files prepare-inputs wrote.
compose runs `audit-imports.mjs` internally into the caller-supplied
`--imports-report` path (`compose-runtime.py:533-539`). Self-check: zip contains
`runtime/ohos/intl-segmenter.mjs`, `preload.mjs` imports it, and `manifest.json`
is the **first** entry of the inner runtime zip.

## 7. Unsigned HAP (repo root)

```sh
bash tooling/ohos/check-arkts.sh --full --hms-stubs --with-forks \
  --work <work> --aot <aot-dir> --native <native-libs>/arm64-v8a \
  --runtime <composed>/dsh-runtime-rawfile.zip \
  --node-headers <node-src>/src --sdk /build/sdk
```

When re-pinning, first clear `~/.cache/dsh-ohos-arkts-check/{dl,embedding}`:
a stale embedding HAR makes `prepare-pasteboard.py` refuse ("input HAR SHA256
does not match the pinned release"). Expect `audit-hap: OK`, runtime
missing/wrong/extra = 0.

## 8. Fork install conventions

- `sed` `app/ohos/AppScope/app.json5` bundleName to your fork id — a **build
  step**, not a permanent edit. Bump `version:` in `app/pubspec.yaml`
  (`2.3.3+92`); versionCode comes from it. Keep it above the installed code.
- Profile: **store-style permissions (apl=normal, zero ACL) + debug cert**;
  debug/device distribution fails install with 9568289 here.
- Sign/verify (`SDK=/build/sdk`, `KEYS=/build/keys`, repo-root cwd; password
  only ever enters a variable):

```sh
PASS="$(cat "$KEYS/pass.txt")"
java -jar "$SDK/toolchains/lib/hap-sign-tool.jar" sign-app -mode localSign \
  -keyAlias dshgo -keyPwd "$PASS" -keystoreFile "$KEYS/dshgo.p12" -keystorePwd "$PASS" \
  -appCertFile "$KEYS/dshgo-debug.cer" -profileFile "$KEYS/dshgo-debugDebug.p7b" \
  -signAlg SHA256withECDSA -inFile <unsigned.hap> -outFile <signed.hap> -signCode 1
java -jar "$SDK/toolchains/lib/hap-sign-tool.jar" verify-app -inFile <signed.hap> \
  -outCertChain /tmp/c.cer -outProfile /tmp/p.p7b
```

- `hdc install -r` with a **cwd-relative** path (absolute `D:/…` gets prefixed
  with cwd and fails). In `bm dump`, the first two `versionCode: 0` fields are
  applicationInfo; real values are under moduleInfo.
- Over-install shows the runtime migration page (~1 min); data is preserved.

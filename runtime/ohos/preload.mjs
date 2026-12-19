// The product host's sole --import. Install the small-icu Intl.Segmenter guard
// and OS-child-process boundary before dependencies can capture builtin aliases.
// Keep sequential dynamic imports: network bootstrap must finish before
// publication's dependencies are evaluated.
await import('./intl-segmenter.mjs');
await import('./process/child-process.mjs');
const { installProcessGrantAuthority } = await import('./process/files/process-authority.mjs');
installProcessGrantAuthority();
await import('./process/files/workspace-paths.mjs');
await import('./process/files/workspace-edit.mjs');
await import('./linux/host-paths.mjs');
await import('./net/dsh-preload.mjs');
await import('./publication/preload.mjs');
await import('./image/preload.mjs');
await import('./plugins/preload.mjs');
// Import local-web-preload before the Worker path sandbox installs: a Worker inherits this sole
// --import, and after node-worker-preload installs its fs hooks, ESM resolution of a preload file
// outside the workspace roots (e.g. this runtime tree) would be denied (OHOS_SANDBOX_DENIED).
await import('./local-web-preload.mjs');
await import('./process/node-worker-preload.mjs');

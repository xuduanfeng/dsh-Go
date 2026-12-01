import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, symlinkSync, existsSync, lstatSync, readlinkSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { beginTransaction } from '../../ohos/plugins/store.mjs';

// link: 安装（node_modules 下是指向 plugins/ 的符号链接）必须能被 remove，
// 且失败回滚时原链接要被放回；真实目录仍按原语义拒绝。
function profile() {
  const dir = mkdtempSync(join(tmpdir(), 'store-link-'));
  writeFileSync(join(dir, 'package.json'), JSON.stringify({ name: 't', dependencies: { 'dsh-go-cost-banner': 'file:plugins/cost-banner-plugin' } }));
  mkdirSync(join(dir, 'node_modules'));
  symlinkSync('plugins/cost-banner-plugin', join(dir, 'node_modules', 'dsh-go-cost-banner'));
  return dir;
}

{
  const dir = profile();
  const tx = beginTransaction(dir);
  tx.publish('dsh-go-cost-banner', null);
  tx.writeManifest({ name: 't', dependencies: {} });
  assert.deepEqual(tx.finish(true), { committed: true, cleanupPending: false });
  assert.equal(existsSync(join(dir, 'node_modules', 'dsh-go-cost-banner')), false, 'link removed');
}

{
  const dir = profile();
  const tx = beginTransaction(dir);
  tx.publish('dsh-go-cost-banner', null);
  tx.rollbackAttempt();
  const path = join(dir, 'node_modules', 'dsh-go-cost-banner');
  assert.ok(lstatSync(path).isSymbolicLink(), 'rollback restores the link');
  assert.equal(readlinkSync(path), 'plugins/cost-banner-plugin');
  tx.finish(false);
}

{
  const dir = profile();
  rmSync(join(dir, 'node_modules', 'dsh-go-cost-banner'));
  mkdirSync(join(dir, 'node_modules', 'dsh-go-cost-banner'));
  const tx = beginTransaction(dir);
  assert.throws(() => tx.publish('dsh-go-cost-banner', null), { code: 'ERR_OHOS_PLUGIN_STORE' }, 'real directory still refused');
  tx.finish(false);
}

console.log('link-remove: 3 cases ok');

import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, symlinkSync, existsSync, lstatSync, readlinkSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { beginTransaction } from '../../ohos/plugins/store.mjs';

// 非安装器管理的插件目录：符号链接（link:）与 pnpm 风格实体目录（file:）都必须能卸载，
// 失败回滚要复原；版本依赖（registry 装的那种）仍拒绝，避免误删安装器管理的版本。
function profile(dependency, kind) {
  const dir = mkdtempSync(join(tmpdir(), 'store-link-'));
  writeFileSync(join(dir, 'package.json'), JSON.stringify({ name: 't', dependencies: { 'dsh-go-cost-banner': dependency } }));
  mkdirSync(join(dir, 'node_modules'));
  const target = join(dir, 'node_modules', 'dsh-go-cost-banner');
  if (kind === 'link') symlinkSync('plugins/cost-banner-plugin', target);
  else { mkdirSync(target); writeFileSync(join(target, 'index.js'), '// plugin\n'); }
  return dir;
}

{
  const dir = profile('file:plugins/cost-banner-plugin', 'link');
  const tx = beginTransaction(dir);
  tx.publish('dsh-go-cost-banner', null);
  tx.writeManifest({ name: 't', dependencies: {} });
  assert.deepEqual(tx.finish(true), { committed: true, cleanupPending: false });
  assert.equal(existsSync(join(dir, 'node_modules', 'dsh-go-cost-banner')), false, 'symlink removed');
}

{
  const dir = profile('file:plugins/cost-banner-plugin', 'link');
  const tx = beginTransaction(dir);
  tx.publish('dsh-go-cost-banner', null);
  tx.rollbackAttempt();
  const path = join(dir, 'node_modules', 'dsh-go-cost-banner');
  assert.ok(lstatSync(path).isSymbolicLink(), 'rollback restores the symlink');
  assert.equal(readlinkSync(path), 'plugins/cost-banner-plugin');
  tx.finish(false);
}

{
  const dir = profile('file:plugins/cost-banner-plugin', 'dir');
  const tx = beginTransaction(dir);
  tx.publish('dsh-go-cost-banner', null);
  tx.writeManifest({ name: 't', dependencies: {} });
  assert.deepEqual(tx.finish(true), { committed: true, cleanupPending: false });
  assert.equal(existsSync(join(dir, 'node_modules', 'dsh-go-cost-banner')), false, 'real directory (file: dep) removed');
}

{
  const dir = profile('file:plugins/cost-banner-plugin', 'dir');
  const tx = beginTransaction(dir);
  tx.publish('dsh-go-cost-banner', null);
  tx.rollbackAttempt();
  const path = join(dir, 'node_modules', 'dsh-go-cost-banner');
  assert.ok(existsSync(join(path, 'index.js')), 'rollback restores the real directory');
  tx.finish(false);
}

{
  const dir = profile('1.2.3', 'dir');
  const tx = beginTransaction(dir);
  assert.throws(() => tx.publish('dsh-go-cost-banner', null), { code: 'ERR_OHOS_PLUGIN_STORE' }, 'registry-installed directory still refused');
  tx.finish(false);
}

console.log('link-remove: 5 cases ok');

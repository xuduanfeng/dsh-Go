import fs from "@ohos.file.fs";

interface StorePackages {
  packages?: Record<string, string>;
}

function copyTree(src: string, dest: string): void {
  fs.mkdirSync(dest, true);
  const names: string[] = fs.listFileSync(src);
  for (const name of names) {
    const from = `${src}/${name}`;
    const to = `${dest}/${name}`;
    const info = fs.statSync(from);
    if (info.isDirectory()) {
      copyTree(from, to);
    } else {
      fs.copyFileSync(from, to);
    }
  }
}

/**
 * 自愈：重装 HAP 只重建 runtime，profile 里的 node_modules 实体可能被清掉，
 * 导致插件解析报 ERR_MODULE_NOT_FOUND、原生 banner 卡片静默不显示。
 * 启动前按 store 的 packages.json 把缺失的包实体补回 profile/node_modules。
 * 宿主没有 symlink API，这里用递归拷贝（每次启动都校验，拷贝只发生一次）。
 */
export function ensurePluginLinks(profileDir: string): void {
  try {
    const store: string = `${profileDir}/.plugin-manager/ohos`;
    const packagesFile: string = `${store}/packages.json`;
    if (!fs.accessSync(packagesFile)) {
      return;
    }
    const parsed = JSON.parse(fs.readTextSync(packagesFile)) as StorePackages;
    const packages = parsed.packages;
    if (packages === undefined) {
      return;
    }
    for (const name of Object.keys(packages)) {
      const generation: string = packages[name];
      const target: string = `${store}/generations/${generation}`;
      const link: string = `${profileDir}/node_modules/${name}`;
      if (fs.accessSync(link)) {
        continue;
      }
      if (!fs.accessSync(target)) {
        continue;
      }
      copyTree(target, link);
    }
  } catch (error) {
    // 自愈失败不阻塞引擎启动
  }
}

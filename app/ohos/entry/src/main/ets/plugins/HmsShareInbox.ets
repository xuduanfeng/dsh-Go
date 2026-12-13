// HMS ShareKit inbox (compiled via --hms-stubs; verify on device).
// EntryAbility explicitly forwards first/subsequent Want; normal launches never read share data.
import type { systemShare } from '@kit.ShareKit';
import { ShareKit, loadShareKit } from './HmsKits';
import common from '@ohos.app.ability.common';
import Want from '@ohos.app.ability.Want';
import hilog from '@ohos.hilog';
import AbilityConstant from '@ohos.app.ability.AbilityConstant';
import fs from '@ohos.file.fs';
import util from '@ohos.util';
import { Any, FlutterPluginBinding, MethodChannel } from '@ohos/flutter_ohos';
import { HmsShareStorage, ShareBatch } from './HmsShareStorage';
import {
  ShareError, SHARE_MAX_ITEMS, SHARE_MAX_FILE, SHARE_MAX_TOTAL, SHARE_MAX_TEXT,
  SHARE_MAX_RECORDS, boundedShareText, externalShareUri, incomingShareName, incomingMime
} from './HmsSharePolicy';

class ShareArrival {
  event?: Map<string, Any>;
  batch?: ShareBatch;
  storage: HmsShareStorage;
  shareId?: string;
  owner?: FlutterPluginBinding;
  cleanup?: Promise<void>;
  constructor(storage: HmsShareStorage) { this.storage = storage; }
}

class ShareInput {
  uri: string;
  name: string;
  mime: string | null;
  file?: fs.File;
  constructor(uri: string, name: string, mime: string | null) { this.uri = uri; this.name = name; this.mime = mime; }
}

function skipped(name: string | null, reason: string): Map<string, Any> {
  return new Map<string, Any>([['name', name], ['reason', reason]]);
}

function problem(reason: string): Map<string, Any> {
  return new Map<string, Any>([['text', null], ['subject', null], ['files', []], ['skipped', [skipped(null, reason)]]]);
}

export class HmsShareInbox {
  private static pending: ShareArrival[] = [];
  private static delivered: ShareArrival[] = [];
  private static reading: number = 0;
  private static overflow: boolean = false;
  private static owner?: FlutterPluginBinding;
  private static channel?: MethodChannel;
  private static isReady: boolean = false;

  static attach(owner: FlutterPluginBinding, channel: MethodChannel): void {
    HmsShareInbox.owner = owner; HmsShareInbox.channel = channel; HmsShareInbox.isReady = false;
  }

  static detach(owner: FlutterPluginBinding): void {
    // A replaced engine still owns its delivered batches. Pending/read-in-flight
    // arrivals have not reached Dart and retain the original cross-engine queue.
    for (const arrival of HmsShareInbox.delivered) {
      if (arrival.owner === owner) HmsShareInbox.finish(arrival).catch(() => {});
    }
    if (HmsShareInbox.owner !== owner) return;
    HmsShareInbox.owner = undefined; HmsShareInbox.channel = undefined; HmsShareInbox.isReady = false;
  }

  static async consumed(owner: FlutterPluginBinding, token: Any): Promise<boolean> {
    if (HmsShareInbox.owner !== owner || typeof token !== 'string') return false;
    const arrival = HmsShareInbox.delivered.find((value: ShareArrival): boolean =>
      value.owner === owner && value.shareId === token);
    if (!arrival || arrival.cleanup) return false;
    await HmsShareInbox.finish(arrival);
    // discard uses the existing best-effort safe cleanup. This acknowledges
    // consumption, not guaranteed physical deletion of every cache file.
    return true;
  }

  private static finish(arrival: ShareArrival): Promise<void> {
    if (arrival.cleanup) return arrival.cleanup;
    const cleanup: Promise<void> = arrival.storage.discard(arrival.batch!).then((): void => {
      const index = HmsShareInbox.delivered.indexOf(arrival);
      if (index >= 0) HmsShareInbox.delivered.splice(index, 1);
    }).catch((error: Error): void => { arrival.cleanup = undefined; throw error; });
    arrival.cleanup = cleanup;
    return cleanup;
  }

  static ready(owner: FlutterPluginBinding, reply: (ready: boolean) => void): void {
    if (HmsShareInbox.owner !== owner) { reply(false); return; }
    HmsShareInbox.isReady = true; reply(true); HmsShareInbox.flush();
  }

  static receive(context: common.UIAbilityContext, want: Want, launch: AbilityConstant.LaunchParam): boolean {
    // 真机实证（2026-12-11）：系统分享经 startAbilityAsCaller 送达时 launchReasonMessage
    // 不是 ReasonMessage_SystemShare，只凭它判会全部拒收；改按 sendData action 判，
    // 普通启动 action 是 main，不会进这里。
    const isShare: boolean = launch.launchReasonMessage === 'ReasonMessage_SystemShare' ||
      want.action === 'ohos.want.action.sendData' || want.action === 'ohos.want.action.send' || (want.type !== undefined && want.type !== '');
    hilog.info(0x0000, 'HmsShareInbox', 'receive action=%{public}s reason=%{public}s share=%{public}s',
      want.action ?? 'none', launch.launchReasonMessage ?? 'none', String(isShare));
    if (!isShare) return false;
    const storage = new HmsShareStorage(context);
    if (HmsShareInbox.pending.length + HmsShareInbox.delivered.length >= 8) {
      HmsShareInbox.overflow = true; HmsShareInbox.flush(); return true;
    }
    const arrival = new ShareArrival(storage);
    HmsShareInbox.pending.push(arrival);
    if (HmsShareInbox.reading >= 4) {
      arrival.event = problem('too_many'); HmsShareInbox.flush(); return true;
    }
    if (!canIUse('SystemCapability.Collaboration.SystemShare')) {
      arrival.event = problem('unreadable'); HmsShareInbox.flush(); return true;
    }
    HmsShareInbox.reading++;
    // 先保留到达顺序和在途额度；首次加载只影响真实分享，不等待 Dart ready。
    HmsShareInbox.readShare(arrival, want, context.abilityInfo.bundleName).catch((error: Error): void => {
      hilog.error(0x0000, 'HmsShareInbox', 'share intake failed: %{public}s', String(error));
      arrival.event = problem('unreadable');
    }).finally(() => {
      HmsShareInbox.reading--; HmsShareInbox.flush();
    });
    return true;
  }

  // HMS ShareKit 在自签名侧载包里可能整个不可用（2026-12-12 真机：ReferenceError: Cannot find
  // module '@hms.collaboration.systemShare'）。tshare 的 SharedData::WriteToWantParams 已把分享内容写进
  // want.parameters，这里按旧式 want 分享的键名自己再解一份；两路都失败才报 unreadable。
  private static async readShare(arrival: ShareArrival, want: Want, own: string): Promise<void> {
    try {
      const kit: ShareKit = await loadShareKit();
      const data: systemShare.SharedData = await kit.getSharedData(want);
      hilog.info(0x0000, 'HmsShareInbox', 'getSharedData records=%{public}d', data.getRecords().length);
      await HmsShareInbox.read(arrival, data.getRecords(), own);
      return;
    } catch (error) {
      hilog.error(0x0000, 'HmsShareInbox', 'getSharedData failed: %{public}s', String(error));
    }
    const records: systemShare.SharedRecord[] = HmsShareInbox.wantRecords(want);
    hilog.info(0x0000, 'HmsShareInbox', 'want fallback records=%{public}d', records.length);
    if (records.length === 0) { arrival.event = problem('unreadable'); return; }
    await HmsShareInbox.read(arrival, records, own);
  }

  private static wantText(params: Record<string, Object>, keys: string[]): string | null {
    for (const key of keys) {
      const value: Object | undefined = params[key];
      if (typeof value === 'string' && value.trim().length > 0) return value;
    }
    return null;
  }

  private static wantStrings(params: Record<string, Object>, keys: string[]): string[] {
    const values: string[] = [];
    for (const key of keys) {
      const value: Object | undefined = params[key];
      if (typeof value === 'string' && value.length > 0) { values.push(value); continue; }
      if (Array.isArray(value)) {
        const items: Object[] = value as Object[];
        for (const item of items) {
          if (typeof item === 'string' && item.length > 0) values.push(item);
        }
      }
    }
    return values;
  }

  // 系统分享面板（tshare/SCB）把共享数据序列化进 ability.picker.records：外层键是 UTD，值是记录数组；
  // 每条记录用序号键存字段（2026-12-13 真机实测 general.hyperlink：
  // {"general.hyperlink":[{"0":0,"2":"https://...","4":"标题","5":"摘要","7":{...}}]} ⇒ 2=载荷、4=标题、5=描述）。
  private static pickerRecords(params: Record<string, Object>): systemShare.SharedRecord[] {
    const records: systemShare.SharedRecord[] = [];
    const raw: Object | undefined = params['ability.picker.records'];
    if (raw === undefined || raw === null || typeof raw !== 'object' || Array.isArray(raw)) return records;
    const byUtd: Record<string, Object> = raw as Record<string, Object>;
    for (const utd of Object.keys(byUtd)) {
      const value: Object | undefined = byUtd[utd];
      const items: Object[] = Array.isArray(value) ? value as Object[] : [];
      for (const item of items) {
        if (item === null || typeof item !== 'object') continue;
        const obj: Record<string, Object> = item as Record<string, Object>;
        const payload: string = HmsShareInbox.recordField(obj, '2');
        if (payload.length === 0) continue;
        const title: string = HmsShareInbox.recordField(obj, '4');
        const description: string = HmsShareInbox.recordField(obj, '5');
        const record: systemShare.SharedRecord = { utd: utd };
        if (payload.startsWith('file://')) record.uri = payload;
        else record.content = payload;
        if (title.length > 0) record.title = title;
        if (description.length > 0) record.description = description;
        records.push(record);
      }
    }
    return records;
  }

  private static recordField(obj: Record<string, Object>, key: string): string {
    const value: Object | undefined = obj[key];
    return typeof value === 'string' ? value : '';
  }

  private static wantRecords(want: Want): systemShare.SharedRecord[] {
    const records: systemShare.SharedRecord[] = [];
    const params: Record<string, Object> = want.parameters ?? {};
    const shared: systemShare.SharedRecord[] = HmsShareInbox.pickerRecords(params);
    if (shared.length > 0) {
      hilog.info(0x0000, 'HmsShareInbox', 'picker records=%{public}d', shared.length);
      for (const record of shared) records.push(record);
      return records;
    }
    const subject: string | null = HmsShareInbox.wantText(params,
      ['ohos.extra.param.key.contentTitle', 'title', 'subject']);
    const text: string | null = HmsShareInbox.wantText(params,
      ['shareText', 'ohos.want.params.TEXT', 'ohos.extra.param.key.shareText', 'content']);
    const uris: string[] = HmsShareInbox.wantStrings(params,
      ['ohos.extra.param.key.stream', 'ability.params.stream']);
    const fallbackUri: string = typeof want.uri === 'string' ? want.uri : '';
    if (text !== null) {
      const trimmed: string = text.trim();
      const record: systemShare.SharedRecord = {
        utd: trimmed.startsWith('http://') || trimmed.startsWith('https://') ? 'general.hyperlink' : 'general.text',
        content: text
      };
      if (subject !== null) record.title = subject;
      records.push(record);
    } else if (uris.length === 0 && fallbackUri.length > 0) {
      const record: systemShare.SharedRecord = { utd: 'general.hyperlink', content: fallbackUri };
      if (subject !== null) record.title = subject;
      records.push(record);
    }
    for (const uri of uris) {
      const record: systemShare.SharedRecord = { utd: 'general.file', uri: uri };
      if (subject !== null) record.title = subject;
      records.push(record);
    }
    return records;
  }

  private static async read(arrival: ShareArrival, records: systemShare.SharedRecord[], own: string): Promise<void> {
    if (!Array.isArray(records) || records.length > SHARE_MAX_RECORDS) {
      arrival.event = problem('too_many'); return;
    }
    let text = ''; let subject: string | null = null;
    const inputs: ShareInput[] = [];
    const failures: Map<string, Any>[] = [];
    for (const record of records) {
      if (!record) { failures.push(skipped(null, 'unreadable')); continue; }
      if (!subject && typeof record.title === 'string') subject = boundedShareText(record.title, 4096).trim() || null;
      if (typeof record.content === 'string' && text.length < SHARE_MAX_TEXT) {
        const part = boundedShareText(record.content, SHARE_MAX_TEXT - text.length - (text ? 2 : 0)).trim();
        if (part) text += (text ? '\n\n' : '') + part;
      }
      if (typeof record.uri !== 'string' || !record.uri) continue;
      const name = incomingShareName(record.uri, typeof record.title === 'string' ? record.title : undefined);
      if (inputs.length >= SHARE_MAX_ITEMS) { failures.push(skipped(name, 'too_many')); continue; }
      const input = new ShareInput(record.uri, name, typeof record.utd === 'string' ? incomingMime(record.utd) : null);
      inputs.push(input);
    }
    // 同一批的全部合格 URI 先请求 FD；不让后面的临时授权等到前一个文件复制结束。
    await Promise.all(inputs.map(async (input: ShareInput): Promise<void> => {
      if (!externalShareUri(input.uri, own)) return;
      try { input.file = await fs.open(input.uri, fs.OpenMode.READ_ONLY | fs.OpenMode.NONBLOCK); }
      catch (_error) { /* 每个项目单独报告 unreadable。 */ }
    }));
    const files: Map<string, Any>[] = [];
    let batch: ShareBatch | undefined;
    try {
      if (inputs.some((input: ShareInput) => input.file !== undefined)) batch = await arrival.storage.create(false);
      let total = 0;
      for (const input of inputs) {
        if (!input.file || !batch) { failures.push(skipped(input.name, 'unreadable')); continue; }
        try {
          const size = await arrival.storage.copy(input.file.fd, batch, input.name,
            Math.min(SHARE_MAX_FILE, SHARE_MAX_TOTAL - total), (): void => {});
          total += size;
          files.push(new Map<string, Any>([['path', batch.paths[batch.paths.length - 1]], ['name', input.name],
            ['mime', input.mime], ['size', size]]));
        } catch (error) {
          failures.push(skipped(input.name, error instanceof ShareError && error.code === 'too_large' ? 'too_large' : 'unreadable'));
        }
      }
      if (batch && files.length === 0) { await arrival.storage.discard(batch); batch = undefined; }
      arrival.batch = batch;
      arrival.event = new Map<string, Any>([['text', text || null], ['subject', subject], ['files', files], ['skipped', failures]]);
    } catch (error) {
      if (batch) await arrival.storage.discard(batch);
      throw error as Error;
    } finally {
      for (const input of inputs) {
        if (input.file) { try { await fs.close(input.file); } catch (_error) { /* OS teardown may close it. */ } }
      }
    }
  }

  private static flush(): void {
    const owner = HmsShareInbox.owner;
    if (!HmsShareInbox.isReady || !HmsShareInbox.channel || !owner) return;
    while (HmsShareInbox.pending.length > 0 && HmsShareInbox.pending[0].event) {
      const arrival = HmsShareInbox.pending[0];
      try {
        if (arrival.batch) {
          if (!arrival.shareId) arrival.shareId = util.generateRandomUUID();
          arrival.event!.set('shareId', arrival.shareId);
        }
        HmsShareInbox.channel.invokeMethod('share', arrival.event!);
      }
      catch (_error) { HmsShareInbox.isReady = false; return; }
      HmsShareInbox.pending.shift();
      if (arrival.batch) {
        arrival.owner = owner;
        HmsShareInbox.delivered.push(arrival);
      }
    }
    if (HmsShareInbox.overflow && HmsShareInbox.pending.length === 0) {
      try { HmsShareInbox.channel.invokeMethod('share', problem('too_many')); HmsShareInbox.overflow = false; }
      catch (_error) { HmsShareInbox.isReady = false; }
    }
  }
}

/**
 * 云端请求记录
 *
 * 目的：回答「为什么又花了一次 token」。
 *
 * 每次调用云端（打标 / 关键词 / 画像重算 / 库外归一）都记一条：
 *   什么时候、谁发起的、**为什么要发**、prompt 多大、回了多少字、耗时、成败。
 *
 * 为什么要有它：
 *   用户没点「换新」却看到 token 在少，只能靠翻日志猜。日志会被冲掉、
 *   而且要连电脑才能看；这个记录落在 App 里，设置页点两下就能翻。
 *
 * 容量 200 条（约 30KB），满了丢最旧的一条。
 */
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'CloudLog';
const FILE_NAME: string = 'cloud_log.json';
const MAX_ENTRIES: number = 120;

/** 一条云端请求 */
export class CloudEntry {
  /** 时间戳 */
  at: number = 0;
  /** 谁发起的：打标 / 关键词 / 画像重算 / 库外归一 */
  source: string = '';
  /** 为什么发（人话） */
  reason: string = '';
  /** 使用的模型 */
  model: string = '';
  /** 提示词字数 */
  promptChars: number = 0;
  /** 回答字数 */
  answerChars: number = 0;
  /** 耗时（毫秒） */
  ms: number = 0;
  /** 是否成功 */
  ok: boolean = false;
  /** 失败原因（成功时为空） */
  error: string = '';
  /** 请求正文（截断 3000 字，够看清问的是什么） */
  promptText: string = '';
  /** 返回正文（截断 3000 字） */
  answerText: string = '';
}

export class CloudLog {
  private static instance: CloudLog | null = null;

  static getInstance(): CloudLog {
    if (CloudLog.instance === null) {
      CloudLog.instance = new CloudLog();
    }
    return CloudLog.instance;
  }

  private file: string = '';
  private inited: boolean = false;
  private entries: CloudEntry[] = [];
  private dirty: boolean = false;
  private timer: number = -1;

  init(context: common.Context): void {
    if (this.inited) {
      return;
    }
    this.inited = true;
    this.file = `${context.filesDir}/${FILE_NAME}`;
    this.load();
  }

  /** 记一条（由 CloudKeywords 统一调用，调用方只负责说明来源与原因） */
  record(source: string, reason: string, model: string, promptChars: number,
    answerChars: number, ms: number, ok: boolean, error: string,
    promptText: string = '', answerText: string = ''): void {
    const entry: CloudEntry = new CloudEntry();
    entry.at = Date.now();
    entry.source = source;
    entry.reason = reason;
    entry.model = model;
    entry.promptChars = promptChars;
    entry.answerChars = answerChars;
    entry.ms = ms;
    entry.ok = ok;
    entry.error = error;
    // 只留前 3000 字：足够看清「问什么、答什么」，又不至于把记录文件撑到几 MB
    entry.promptText = promptText.length > 3000 ? promptText.substring(0, 3000) + '…' : promptText;
    entry.answerText = answerText.length > 3000 ? answerText.substring(0, 3000) + '…' : answerText;
    this.entries.push(entry);
    while (this.entries.length > MAX_ENTRIES) {
      this.entries.shift();
    }
    hilog.info(DOMAIN, TAG, '云端请求：%{public}s｜%{public}s｜prompt %{public}d 字 → 回答 %{public}d 字｜%{public}dms｜%{public}s',
      source, reason, promptChars, answerChars, ms, ok ? '成功' : ('失败：' + error));
    this.dirty = true;
    this.scheduleSave();
  }

  /** 最近的记录（新的在前） */
  list(): CloudEntry[] {
    const out: CloudEntry[] = [];
    for (let i = this.entries.length - 1; i >= 0; i--) {
      out.push(this.entries[i]);
    }
    return out;
  }

  size(): number {
    return this.entries.length;
  }

  /** 统计：今天发了几次 */
  countToday(): number {
    const dayStart: number = new Date().setHours(0, 0, 0, 0);
    let n: number = 0;
    for (const e of this.entries) {
      if (e.at >= dayStart) {
        n += 1;
      }
    }
    return n;
  }

  clear(): void {
    this.entries.length = 0;
    this.dirty = true;
    this.saveNow();
  }

  private load(): void {
    try {
      if (this.file.length === 0 || !fs.accessSync(this.file)) {
        return;
      }
      const text: string = fs.readTextSync(this.file) as string;
      const arr: Object[] = JSON.parse(text) as Object[];
      for (const raw of arr) {
        const obj: Record<string, Object> = raw as Record<string, Object>;
        const entry: CloudEntry = new CloudEntry();
        entry.at = Number(obj['at'] ?? 0);
        entry.source = String(obj['source'] ?? '');
        entry.reason = String(obj['reason'] ?? '');
        entry.model = String(obj['model'] ?? '');
        entry.promptChars = Number(obj['promptChars'] ?? 0);
        entry.answerChars = Number(obj['answerChars'] ?? 0);
        entry.ms = Number(obj['ms'] ?? 0);
        entry.ok = obj['ok'] === true;
        entry.error = String(obj['error'] ?? '');
        entry.promptText = String(obj['promptText'] ?? '');
        entry.answerText = String(obj['answerText'] ?? '');
        this.entries.push(entry);
      }
      hilog.info(DOMAIN, TAG, '载入 %{public}d 条云端请求记录', this.entries.length);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '云端记录读取失败');
    }
  }

  private scheduleSave(): void {
    if (this.timer >= 0) {
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.saveNow();
    }, 2000);
  }

  private saveNow(): void {
    if (!this.dirty || this.file.length === 0) {
      return;
    }
    this.dirty = false;
    try {
      const arr: Object[] = [];
      for (const e of this.entries) {
        arr.push({
          'at': e.at, 'source': e.source, 'reason': e.reason, 'model': e.model,
          'promptChars': e.promptChars, 'answerChars': e.answerChars,
          'ms': e.ms, 'ok': e.ok, 'error': e.error,
          'promptText': e.promptText, 'answerText': e.answerText,
        } as Record<string, Object>);
      }
      const handle = fs.openSync(this.file,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(handle.fd, JSON.stringify(arr));
      } finally {
        fs.closeSync(handle);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '云端记录写入失败');
    }
  }
}

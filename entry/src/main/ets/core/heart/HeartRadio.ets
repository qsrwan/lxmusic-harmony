/**
 * 心动模式 · 数据门面（画像来自本地，候选来自全网，带缓存）
 *
 * 分工是硬边界：
 *   画像（本地）  ListenLog 播放历史 + 收藏 + 本地曲库元数据 → 编码成「当前兴趣」
 *   候选（全网）  HeartPool 的目录层入口 → 候选池 → 池内打分
 *
 * 进页面不用等：上次拉到的候选池落盘（HeartCache），`prepareCached()` 同步读出来
 * 立刻出歌，`refresh()` 在后台再拉一批新的替换。第一次没缓存时才需要等。
 *
 * 歌曲身份统一用「歌名 + 歌手」（HeartIdentity）：同一首不同音源视为同一首，
 * 候选池去重、收藏状态、已推荐排除都按它走。
 */

import { LxPlayer } from '../player/LxPlayer';
import { PlaySession, SongItem, songFromSearch } from '../player/PlaySession';
import { searchMusic } from '../music/MusicSearch';
import { searchPlaylistsAll } from '../music/PlaylistSearch';
import { getPlaylistDetailAll, LxListDetail } from '../music/MusicList';
import { LocalMusic } from '../local/LocalMusic';
import { ListenLog, ListenRecord, ListenSong } from '../history/ListenLog';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { RecommendSettings } from '../settings/RecommendSettings';
import {
  FB_COMPLETE,
  FB_PLAY,
  FB_LIKE,
  FB_SKIP,
  HEART_PLAY_MS,
  HeartDoc,
  HeartOptions,
  HeartPick
} from './HeartTypes';
import { completionRatio, feedbackWeight } from './HeartFeedback';
import { HeartEngine } from './HeartEngine';
import { HeartPool, HeartPoolResult, PoolCtx } from './HeartPool';
import { aiKeywordsService, AI_MAX_KEYWORDS, buildKeywordPrompt, parseKeywords } from '../ai/AiKeywords';
import { extractTags, localKeywords } from '../ai/KeywordSource';
import { cloudChat, CloudKeywordConfig } from '../ai/CloudKeywords';
import { HeartCache } from './HeartCache';
import { HeartSeen } from './HeartSeen';
import { HeartShown } from './HeartShown';
import { HeartTrace } from './HeartTrace';
import { HeartImpr } from './HeartImpr';
import { TagService } from '../tag/TagService';
import { TagStore } from '../tag/TagStore';
import { LocalLibrary } from '../sync/LocalLibrary';
import { TagMatcher } from '../tag/TagVocab';
import { normalizeTag } from '../tag/TagLibrary';
import { songKeyOf, songKeyOfItem } from './HeartIdentity';
import { HeartSeqModel, SEQ_GAP_MS } from './HeartSeq';
import { cosine } from './HeartEncoder';

/** 一次从历史里取多少首建画像 */
const INTEREST_HISTORY: number = 200;
/** 最近听过的这几首不放进候选 */
const EXCLUDE_RECENT: number = 6;
/** 种子（锚点）最多几个 */
const SEED_MAX: number = 8;
/**
 * 缓存命中时的近似新鲜度：缓存不落盘 freshBoost（HeartCache 的格式不在这次改动范围内），
 * 但缓存里存的是上次**按新鲜度排好序**的池子，所以用位次还原相对新旧：池子前 25%
 * 从 CACHE_FRESH_TOP 线性衰减到 0，之后的都当不新。
 */
const CACHE_FRESH_TOP: number = 0.9;
const CACHE_FRESH_SPAN: number = 0.25;

/** 缓存池里第 index 首的近似新鲜度（见 CACHE_FRESH_TOP 的注释） */
function cacheFreshOfRank(index: number, total: number): number {
  if (total <= 0) {
    return 0;
  }
  const span: number = Math.max(1, Math.floor(total * CACHE_FRESH_SPAN));
  if (index >= span) {
    return 0;
  }
  return CACHE_FRESH_TOP * (1 - index / span);
}

/** Map 取值带缺省（ArkTS 里 Map.get 是 T | undefined，这里收口一次） */
function boostOf(map: Map<string, number>, key: string): number {
  const value: number | undefined = map.get(key);
  return value === undefined ? 0 : value;
}

/** 探索页一张卡：歌 + 推荐理由（分项来自引擎真实打分） */
export class ExploreCard {
  item: SongItem;
  pick: HeartPick;

  constructor(item: SongItem, pick: HeartPick) {
    this.item = item;
    this.pick = pick;
  }

  /** 推荐依据：给卡片底部那行小字用 */
  reason(): string {
    const parts: string[] = [];
    if (this.pick.item !== null && this.pick.item.doc.fromCollectedPlaylist) {
      parts.push('来自你收藏的歌单');
    }
    if (this.pick.artistLink > 0) {
      parts.push('与你常听的艺人出现在相同歌单');
    }
    if (this.pick.dot > 0.5) {
      parts.push('和你常听的很像');
    }
    if (this.pick.taste > 0.5) {
      parts.push('合你的口味');
    }
    if (this.pick.affinity > 0) {
      parts.push('熟悉的艺人/专辑');
    }
    if (this.pick.plays > 0.35 && this.pick.item !== null) {
      // 熟悉度：直接报真实播放次数，比「你可能喜欢」有说服力得多
      parts.push(`你听过 ${this.pick.item.doc.plays} 次`);
    }
    if (this.pick.explore) {
      parts.push('换个口味试试');
    }
    if (parts.length === 0) {
      parts.push('你可能没听过');
    }
    return parts.join(' · ');
  }
}

/** "mm:ss" → 毫秒；解析不了给 0（不编造） */
export function intervalToMs(interval: string): number {
  if (interval.length === 0) {
    return 0;
  }
  const parts: string[] = interval.split(':');
  if (parts.length !== 2) {
    return 0;
  }
  const min: number = parseInt(parts[0], 10);
  const sec: number = parseInt(parts[1], 10);
  if (Number.isNaN(min) || Number.isNaN(sec)) {
    return 0;
  }
  return (min * 60 + sec) * 1000;
}

/** 从 musicInfoJson 里尽量取专辑名：取不到就是空串（不编造） */
function albumOf(item: SongItem): string {
  if (item.musicInfoJson.length === 0) {
    return '';
  }
  try {
    const parsed: Record<string, Object> = JSON.parse(item.musicInfoJson) as Record<string, Object>;
    const value: Object | undefined = parsed.albumName;
    return typeof value === 'string' ? value as string : '';
  } catch (e) {
    return '';
  }
}

/**
 * SongItem → 算法侧的 HeartDoc
 *
 * freshBoost 必须由调用方给：平台歌没有 addedAt，新鲜度只能来自候选来源与榜内位置
 * （见 HeartPool）。画像侧的本地歌不属于候选，传 0 即可。
 */
/** SongItem.musicInfoJson 里我们关心的那几个内容特征（其它平台没有，字段可缺） */
interface SongContentMeta {
  genre?: string;
  lang?: string;
  year?: string;
}

/** 从 musicInfoJson 里抠出流派 / 语种 / 年份；抠不到就保持空串 */
function fillContentMeta(doc: HeartDoc, musicInfoJson: string): void {
  if (musicInfoJson.length === 0) {
    return;
  }
  try {
    const meta: SongContentMeta = JSON.parse(musicInfoJson) as SongContentMeta;
    if (meta.genre !== undefined) {
      doc.genre = meta.genre;
    }
    if (meta.lang !== undefined) {
      doc.lang = meta.lang;
    }
    if (meta.year !== undefined) {
      doc.year = meta.year;
    }
  } catch (e) {
    // 解析不出来就当没有：内容特征是可选项，不能因为它让整条链路失败
  }
}

function docOfItem(item: SongItem, liked: boolean, freshBoost: number): HeartDoc {
  const doc: HeartDoc = new HeartDoc();
  doc.id = item.id;
  doc.name = item.name;
  doc.singer = item.singer;
  doc.album = albumOf(item);
  doc.durationMs = intervalToMs(item.interval);
  doc.addedAt = 0;
  doc.freshBoost = freshBoost;
  doc.liked = liked;
  fillContentMeta(doc, item.musicInfoJson);
  return doc;
}

function docOfListen(song: ListenSong, liked: boolean): HeartDoc {
  const doc: HeartDoc = new HeartDoc();
  doc.id = song.id;
  doc.name = song.name;
  doc.singer = song.singer;
  doc.album = song.albumName;
  doc.durationMs = song.durationMs;
  doc.liked = liked;
  return doc;
}

/**
 * 引擎库的软上限
 *
 * 增量入库只增不删，刷一晚上会越积越多（每条 128 维向量）。超过这个数就退回全量
 * 重建：一次性付 1 秒的代价，把「已经不在候选池里的老歌」清掉。
 */
const LIBRARY_SOFT_LIMIT: number = 3000;
/** 分片粒度：每多少首让出一次事件循环（与 HeartEngine 的编码分片同量级） */
const DOC_SLICE: number = 8;
/** 画像缓存有效期：本地曲库扫描一次要几秒，10 分钟内不重复扫（切页签时会命中） */
const INTEREST_TTL_MS: number = 600000;

/**
 * 探索页的数据门面
 *
 * 使用顺序：`prepareCached()`（同步，能有多快有多快）→ `batch(n)`；
 * 同时 `refresh()` 在后台更新候选池与缓存。用户动作走 like/unlike/dislike/played。
 */
export class HeartRadio {
  /** 让出一次事件循环（分片时用） */
  private static yieldToUi(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, 0);
    });
  }

  private engine: HeartEngine = new HeartEngine(new HeartOptions());
  private docsById: Map<string, HeartDoc> = new Map<string, HeartDoc>();
  private docsByKey: Map<string, HeartDoc> = new Map<string, HeartDoc>();
  private songs: Map<string, SongItem> = new Map<string, SongItem>();
  private interestDocs: HeartDoc[] = [];
  private sessionSeed: HeartDoc | null = null;
  private consecutiveSkips: number = 0;
  /** P2：会话序列嵌入（item2vec），随播放历史增长重训 */
  private seq: HeartSeqModel = new HeartSeqModel();
  /** 刷新流水线单飞标记（两阶段都跑完才释放） */
  private refreshing: boolean = false;
  /** 当前池子是不是「以歌找歌」建的（用于反馈打折与占比判断） */
  private seedSession: boolean = false;
  private seedSessionAt: number = 0;
  /** 上次重建画像的时刻（配合 INTEREST_TTL_MS 做缓存） */
  private interestAt: number = 0;
  /** 上次写缓存时刻（节流用） */
  private lastCacheSaveAt: number = 0;

  setSessionSeed(item: SongItem): void {
    this.sessionSeed = docOfItem(item, this.isLiked(item), 0);
    this.consecutiveSkips = 0;
    if (this.ready) { this.engine.setSeeds([this.sessionSeed]); }
  }

  finishListen(item: SongItem, playedMs: number, durationMs: number, swiped: boolean): void {
    if (playedMs <= 0 || this.isLiked(item)) { return; }
    const doc = this.docsById.get(item.id) ?? docOfItem(item, false, 0);
    const duration = durationMs > 0 ? durationMs : doc.durationMs;
    const ratio = completionRatio(playedMs, duration);
    /*
     * 强度按完播率连续给：听 30% 和听 80% 都是「一次播放」，但后者更能说明喜欢。
     * 以前两者对画像的贡献完全一样（FB_PLAY 甚至不动口味向量），这条信号白白丢了。
     */
    const weight: number = feedbackWeight(playedMs, duration);
    // P0 归因：把这次结果记到「这首歌来自哪个渠道」头上
    HeartImpr.getInstance().noteListen(item.name, item.singer, doc.recallOrigin,
      playedMs, duration > 0 && ratio >= 0.85);
    // C 策略计数：建立画像之后又听了几首，到阈值就重算（见 maybeAutoRefreshKeywords）
    RecommendSettings.getInstance().bumpImportedPlays();
    this.maybeAutoRefreshKeywords();
    if (duration > 0 && ratio >= 0.85) {
      this.engine.observe(doc, FB_COMPLETE, this.fbScale());
    } else if (playedMs >= 30000 || (duration > 0 && ratio >= 0.2)) {
      this.engine.observe(doc, FB_PLAY, weight * this.fbScale());
    } else if (swiped) {
      this.engine.observe(doc, FB_SKIP, this.fbScale());
      this.consecutiveSkips++;
      if (this.consecutiveSkips >= 2 && this.sessionSeed !== null) {
        this.sessionSeed = null;
        this.engine.setSeeds(this.seeds);
      }
      return;
    } else {
      return;
    }
    this.consecutiveSkips = 0;
  }

  /**
   * 外部灌入口味（导入的 QQ 歌单 / 收藏歌单）
   *
   * 每首按「收藏」级别折算，但单首权重默认 0.35：一张歌单几十上百首，
   * 单首给满权重会一次把历史口味冲掉，反而变差。调用方可以按歌单规模自己调。
   *
   * 返回实际灌入的条数（调用方可据此提示「已导入 N 首」）。
   */
  ingestTaste(items: SongItem[], weight: number = 0.35): number {
    let count: number = 0;
    for (const item of items) {
      const doc: HeartDoc = docOfItem(item, true, 0);
      this.engine.absorbDoc(doc, weight);
      count += 1;
    }
    return count;
  }

  private seeds: HeartDoc[] = [];
  /** 本会话已给过的卡（id 给引擎做排除，key 做跨音源去重） */
  private shownIds: Set<string> = new Set<string>();
  private shownKeys: Set<string> = new Set<string>();
  /** 本会话里标过喜欢的身份键（与真实收藏对账） */
  private likedKeys: Set<string> = new Set<string>();
  private ready: boolean = false;
  private poolSize: number = 0;
  /** 建池的顺序化结果（allPool 用） */
  private poolOrder: SongItem[] = [];
  // ---------------------------------------------------------------- AI 推荐词
  /** 端侧模型生成的搜索词（画像 → 风格/场景/情绪），建池时优先用 */
  /** 本轮为什么重新算关键词（写进云端请求记录） */
  private aiReason: string = '';
  private aiWords: string[] = [];
  /** 上次生成时间：同一天内复用，避免每次补池都跑一遍模型 */
  private aiWordsAt: number = 0;
  /** C 策略：正在后台重算画像词 */
  private aiRefreshing: boolean = false;
  /** 上一轮召回见过的歌单名 / 榜单名：local 模式拿它们当关键词 */
  private poolTags: string[] = [];
  /** 历史补录只做一次 */
  private seenSeeded: boolean = false;

  get interestSize(): number {
    return this.interestDocs.length;
  }

  get librarySize(): number {
    return this.poolSize;
  }

  get isReady(): boolean {
    return this.ready;
  }

  get exhausted(): boolean {
    for (const key of this.docsByKey.keys()) {
      if (!this.shownKeys.has(key)) { return false; }
    }
    return true;
  }

  get shownCount(): number {
    return this.shownKeys.size;
  }

  /**
   * 同步出缓存：有缓存就立刻能出歌（返回候选数，0 = 没缓存）
   *
   * 这里只做「读本地画像 + 读缓存 + 建索引」，不联网，毫秒级。
   */
  async prepareCached(): Promise<number> {
    this.collectInterest();
    const fresh = new Map<string, number>();
    const collected = new Set<string>();
    const origins = new Map<string, string>();
    const cached: SongItem[] = USE_POOL_CACHE
      ? await HeartCache.getInstance().load(RecommendSettings.getInstance().getSource(), fresh, collected, origins)
      : [];
    if (cached.length === 0) {
      return 0;
    }
    /*
     * 缓存池也要过「排除表」。
     *
     * 以前排除只在【新建池】时做（HeartPool.build 收 exclude），走缓存恢复直接
     * applyLibrary 整个池子 —— 于是刚推过/刚听过的歌会从缓存里回来，
     * 用户看到的就是「挑了没听、听过冷却没起作用」。
     * 已喜欢的仍然放行（喜欢是明确的强正反馈）。
     */
    const cachedExclude: Set<string> = new Set<string>();
    for (const key of HeartSeen.getInstance().exportRecent(EXCLUDE_LIMIT)) {
      cachedExclude.add(key);
    }
    for (const key of HeartShown.getInstance().exportValid(EXCLUDE_LIMIT)) {
      cachedExclude.add(key);
    }
    const favKeys: Set<string> = this.favoriteKeys();
    favKeys.forEach((key: string) => {
      cachedExclude.delete(key);
    });
    let dropped: number = 0;
    const kept: SongItem[] = [];
    for (const item of cached) {
      if (cachedExclude.has(songKeyOfItem(item))) {
        dropped += 1;
        continue;
      }
      kept.push(item);
    }
    if (dropped > 0) {
      hilog.info(0x0001, 'HeartRadio', '缓存排除表：%{public}d → %{public}d（挑了没听/听过冷却中挡掉 %{public}d）',
        cached.length, kept.length, dropped);
    }
    if (kept.length === 0) {
      return 0;
    }
    await this.applyLibrary(kept, fresh.size > 0 ? fresh : undefined, collected, origins);
    return kept.length;
  }

  /**
   * 后台刷新：重新拉全网候选，成功就替换池子并落盘
   *
   * 失败（没网/接口挂）返回 0，调用方保持现有缓存继续用。
   */
  async refresh(): Promise<number> {
    /*
     * 单飞：同一时间只允许一条刷新流水线。
     *
     * 之前进探索页会连着触发好几次（warmUp / 预加载 / 候选池耗尽 / 滑到底补货），
     * 每次都是「召回 1400 首 + 建库 + 写缓存」，四条叠在一起：内存暴涨、GC 长停顿、
     * 主线程被反复打断 —— 真机上就是 THREAD_BLOCK_3S。
     */
    if (this.refreshing) {
      return 0;
    }
    this.refreshing = true;
    if (this.interestDocs.length === 0) {
      this.collectInterest();
    }
    const source: string = RecommendSettings.getInstance().getSource();
    const heartEnabled: boolean = RecommendSettings.getInstance().getHeartEnabled();
    const preferOriginal: boolean = RecommendSettings.getInstance().getPreferOriginal() && heartEnabled;
    /*
     * 心动模式总开关：关着时把实验项权重清零（原唱降权 / 会话序列 / 播放熟悉度都不参与），
     * 并走「原版建池」——不再拆 300 首批 + 后台五步，也不写首屏快照。
     */
    const weights = this.engine.weightsRef();
    weights.cover = preferOriginal ? 0.45 : 0;
    weights.seq = heartEnabled ? 0.25 : 0;
    weights.plays = heartEnabled ? 0.3 : 0;
    weights.pop = heartEnabled ? 0.25 : 0;
    if (!heartEnabled) {
      return await this.refreshClassic(source);
    }
    /*
     * 分步加载：先跑「快入口」（账号推荐 + 榜单首页 + 一个关键词的歌单 + 收藏歌单），
     * 拿到几百首就入库出歌；剩下的入口后台继续往同一个 ctx 里加，加完再增量入库。
     *
     * 进探索页的等待从「七个入口全跑完（10 秒左右）」变成「最快那批（2~3 秒）」。
     */
    const startedAt: number = Date.now();
    // AI 词：只在开关打开时跑，失败返回空数组（HeartPool 会自动用本地切词补齐）
    const trace: HeartTrace = HeartTrace.begin('建池');
    const ownsTrace: boolean = trace.created;
    const aiWords: string[] = await this.ensureAiKeywords();
    trace.mark('关键词');
    this.seedSeenFromHistory();
    /*
     * 排除表 = 排除池（挑了没听 + 听过冷却中）− 已喜欢的
     *
     * 这里**刻意不再叠加 recentKeys（最近听过）**：那套是硬排除、没有时效，
     * 会和「听过只是冷却 N 小时」自相矛盾 —— 冷却到了、最近听过却还不放行，
     * 于是同一首歌永远回不来。现在「听过的歌」只有一套机制：HeartSeen 的冷却期。
     *
     * 「喜欢」是显式的强正反馈：用户明确说了这首好，就该把它从排除池里拿出来。
     */
    this.seedSession = false;
    const exclude: Set<string> = new Set<string>();
    for (const key of HeartSeen.getInstance().exportRecent(EXCLUDE_LIMIT)) {
      exclude.add(key);
    }
    // 「出过但没看到」的短冷却也算排除（时长远小于挑了没听）
    for (const key of HeartShown.getInstance().exportValid(EXCLUDE_LIMIT)) {
      exclude.add(key);
    }
    const favKeys: Set<string> = this.favoriteKeys();
    let released: number = 0;
    favKeys.forEach((key: string) => {
      if (exclude.delete(key)) {
        released += 1;
      }
    });
    HeartSeen.getInstance().remove(Array.from(favKeys));
    const counts: number[] = HeartSeen.getInstance().counts();
    hilog.info(0x0001, 'HeartRadio',
      '排除表：冷却中 %{public}d / 长期 %{public}d / 已过期 %{public}d − 已喜欢 %{public}d = 生效 %{public}d',
      counts[0], counts[1], counts[2], released, exclude.size);
    trace.mark('排除表');
    const full: HeartPoolResult = await HeartPool.build(source, this.interestDocs,
      exclude, this.recentIds(), preferOriginal, true, aiWords);
    trace.mark('召回');
    trace.note('候选 ' + String(full.songs.length) + ' 首');
    if (full.songs.length === 0) {
      this.refreshing = false;
      trace.end('召回为空');
      return 0;
    }
    /*
     * 冷却期结束、回到池子的「听过」的歌：小幅加权（权重刻意压得很低）
     * 必须放在 applyLibrary 之前 —— 那时候 fresh 还是这一轮召回的结果。
     */
    const returning: string[] = HeartSeen.getInstance().takeReturningListened(30 * 24 * 60 * 60 * 1000);
    let boosted: number = 0;
    for (const key of returning) {
      const old: number | undefined = full.fresh.get(key);
      if (old === undefined) {
        continue;
      }
      full.fresh.set(key, Math.min(1, old + RETURNING_BOOST));
      boosted += 1;
    }
    if (boosted > 0) {
      hilog.info(0x0001, 'HeartRadio', '听过的歌冷却结束 %{public}d 首，回到池子并加权 +%{public}s',
        boosted, String(RETURNING_BOOST));
    }
    if (USE_POOL_CACHE) {
      void HeartCache.getInstance().save(source, full.songs, full.fresh, full.collectedKeys, full.origins);
    }
    await this.applyLibrary(full.songs, full.fresh, full.collectedKeys, full.origins, full.pop, full.tags);
    hilog.info(0x0001, 'HeartRadio',
      '推荐阶段：召回 %{public}d → 排除表 %{public}d → 进池 %{public}d → 建库 %{public}d 首',
      full.songs.length + exclude.size, exclude.size, full.songs.length, this.engine.librarySize);
    trace.mark('建库');
    if (ownsTrace) {
      trace.end();
    }
    this.refreshing = false;
    return full.songs.length;
  }

  /**
   * 画像 → 端侧模型 → 搜索关键词
   *
   * 只在「心动模式开 + AI 词开」时跑；模型不可用、超时、或输出解析不出词都返回空数组，
   * 调用方会自动回退到本地 `profileKeywords()`（见 HeartPool.mergedKeywords）。
   *
   * 结果缓存 6 小时：模型冷启动要拉起模型管理应用，每次建池都跑一遍不值当。
   */
  /**
   * 第一次建池时，把「最近听过的歌」补进跨会话出现记录
   *
   * 为什么需要：HeartSeen 是这次才加的，历史播放记录却早就在 ListenLog 里。
   * 不补的话，装上新版之后第一批推出来的歌里仍然夹着刚听过的那些，
   * 用户看到的就是「清洗没生效」。补一次之后，记录会继续由 batch/markShown 累积。
   */
  private seedSeenFromHistory(): void {
    if (this.seenSeeded) {
      return;
    }
    this.seenSeeded = true;
    const songs: ListenSong[] = ListenLog.getInstance().recentSongs(200);
    const keys: string[] = [];
    for (const song of songs) {
      keys.push(songKeyOf(song.name, song.singer));
    }
    if (keys.length === 0) {
      return;
    }
    // 历史里的歌按「听过」处理：进冷却期，冷却结束照样能回到池子
    HeartSeen.getInstance().markListened(keys, RecommendSettings.getInstance().getPlayedCooldownMs());
    hilog.info(0x0001, 'HeartRadio', '把最近 %{public}d 首历史按「听过」写进冷却期（现有 %{public}d 首）',
      keys.length, HeartSeen.getInstance().size());
  }

  /**
   * C 策略：听够 N 首后，后台用云端重新分析一次画像
   *
   * 命中就请求一次云端，成功后写入新词并把计数归零；失败保留旧词，
   * 等下一次播放再试（不会每首都重试，因为阈值判断在计数之上）。
   */
  private async maybeAutoRefreshKeywords(): Promise<void> {
    const settings = RecommendSettings.getInstance();
    if (!settings.isKwAutoRefreshEnabled() || settings.getImportedKeywords().length === 0) {
      return;
    }
    /*
     * 触发条件二选一：
     *   - 按天（kwPeriodicDays > 0）：距上次重算超过 N 天就重算，不看听了多少首；
     *   - 按播放量（默认）：听够 N 首、且离上次重算 ≥ 24 小时。
     * 「按天」模式更适合「每天听多少不固定」的人，也不用担心一天被算两次。
     */
    const days: number = settings.getKwPeriodicDays();
    const lastAt: number = settings.getKwLastAutoRefreshAt();
    if (days > 0) {
      const dueMs: number = days * 24 * 60 * 60 * 1000;
      if (lastAt > 0 && Date.now() - lastAt < dueMs) {
        return;
      }
      if (lastAt === 0 && settings.getImportedPlays() === 0) {
        // 刚建立画像还没听过：先不重算，等有播放数据再说
        return;
      }
    } else {
      if (settings.getImportedPlays() < settings.getKwAutoRefreshPlays()) {
        return;
      }
      // 按播放量模式下仍保留「一天最多一次」的硬上限
      if (!settings.canAutoRefreshNow()) {
        return;
      }
    }
    if (this.aiRefreshing) {
      return;
    }
    const config: CloudKeywordConfig = new CloudKeywordConfig();
    config.baseUrl = settings.getAiCloudBase();
    config.apiKey = settings.getAiCloudKey();
    config.model = settings.getAiCloudModel();
    if (config.apiKey.trim().length === 0) {
      return;
    }
    this.aiRefreshing = true;
    try {
      const prompt: string = buildKeywordPrompt(this.topArtists(6), this.topGenres(5), this.topTitles(10),
        RecommendSettings.getInstance().getProfileDesc(),
        this.recentTagSummary(RecommendSettings.getInstance().getKwRecentWindow()),
        RecommendSettings.getInstance().isKwDualWindow() ? this.longTermTagSummary(10) : [],
        RecommendSettings.getInstance().getKwRecentWindow());
      hilog.info(0x0001, 'HeartRadio', '画像自动重算：已听 %{public}d 首，请求云端…',
        settings.getImportedPlays());
      const text: string = await cloudChat(config, prompt, '画像重算',
        `已听 ${settings.getImportedPlays()} 首 / 每 ${settings.getKwPeriodicDays() > 0 ? settings.getKwPeriodicDays() + ' 天' : settings.getKwAutoRefreshPlays() + ' 首'}`);
      const words: string[] = parseKeywords(text);
      if (words.length > 0) {
        settings.setImportedKeywordsWithStamp(words);
        hilog.info(0x0001, 'HeartRadio',
          '画像自动重算完成：%{public}d 个词（计数归零）', words.length);
      } else {
        hilog.warn(0x0001, 'HeartRadio', '画像自动重算：返回内容没解析出词，保留原词');
      }
    } catch (e) {
      hilog.warn(0x0001, 'HeartRadio', '画像自动重算失败，保留原词');
    } finally {
      /*
       * 无论成功失败都盖一次「刚算过」的戳。
       *
       * 之前只在成功且解析出词时才 markAutoRefreshDone —— 只要模型返回格式不对
       * （或接口 200 但内容是空的），下次播放又满足阈值，于是一首一首地重试，
       * 每次都烧一次云端调用。失败也该等一个周期再试。
       */
      settings.markAutoRefreshDone();
      this.aiRefreshing = false;
    }
  }

  private async ensureAiKeywords(): Promise<string[]> {
    const settings = RecommendSettings.getInstance();
    const mode: string = settings.getAiKeywordMode();
    if (mode === 'off') {
      return [];
    }
    /*
     * 缓存两级：内存（进程内）→ 持久化（recommend_settings.json）。
     *
     * 之前只有内存缓存，重启一次就要重新请求云端生成关键词；
     * 现在把结果和生成时间一起落盘，6 小时内重启直接复用。
     */
    if (this.aiWords.length > 0 && Date.now() - this.aiWordsAt < AI_WORDS_TTL_MS) {
      hilog.info(0x0001, 'HeartRadio', '关键词：复用内存缓存 %{public}d 个（%{public}s）',
        this.aiWords.length, mode);
      return this.aiWords;
    }
    const persisted: string[] = settings.getAiWords();
    if (persisted.length > 0 && Date.now() - settings.getAiWordsAt() < AI_WORDS_TTL_MS) {
      this.aiWords = persisted;
      this.aiWordsAt = settings.getAiWordsAt();
      hilog.info(0x0001, 'HeartRadio', '关键词：复用落盘缓存 %{public}d 个（%{public}s，%{public}d 分钟前）',
        persisted.length, mode, Math.round((Date.now() - this.aiWordsAt) / 60000));
      return this.aiWords;
    }
    /*
     * 歌单分析词优先：用户刚「建立用户画像」时如果用云端模型分析过那张歌单，
     * 那些词比现算的画像词更贴近他想听的东西（见 HeartImportView.analyzeWithCloud）。
     */
    const imported: string[] = settings.getImportedKeywords();
    if (imported.length > 0 && mode !== 'off') {
      /*
       * 三组策略按用户勾选自由组合：
       *   A 有效期 —— 超期就当没有导入词，回落到现算画像词
       *   B 渐进淡出 —— 按「已用次数」把导入词逐个让位给现算词
       *   C 自动重算 —— 听够 N 首后后台请云端重新分析一次（在别处触发）
       */
      let expired: boolean = false;
      if (settings.isKwExpireEnabled()) {
        const ageDays: number = (Date.now() - settings.getImportedAt()) / 86400000;
        expired = settings.getImportedAt() > 0 && ageDays > settings.getKwExpireDays();
      }
      if (expired) {
        hilog.info(0x0001, 'HeartRadio', '关键词：导入词已过有效期（%{public}d 天），改用现算画像词',
          settings.getKwExpireDays());
      } else {
        let weight: number = 1;
        if (settings.isKwDecayEnabled()) {
          const builds: number = settings.getKwDecayBuilds();
          weight = Math.max(0, 1 - settings.getImportedUsed() / builds);
        }
        const keep: number = Math.round(AI_MAX_KEYWORDS * weight);
        if (keep > 0) {
          const computed: string[] = localKeywords(this.topArtists(5), this.topGenres(4),
            extractTags(this.poolTags, 40), AI_MAX_KEYWORDS);
          const merged: string[] = imported.slice(0, keep);
          for (const word of computed) {
            if (merged.length >= AI_MAX_KEYWORDS) {
              break;
            }
            if (merged.indexOf(word) < 0) {
              merged.push(word);
            }
          }
          settings.bumpImportedUsed();
          this.aiWords = merged;
          this.aiWordsAt = Date.now();
          settings.setAiWords(merged);
          hilog.info(0x0001, 'HeartRadio',
            '关键词（画像 %{public}d + 现算 %{public}d，导入权重 %{public}d%%）%{public}s',
            keep, merged.length - keep, Math.round(weight * 100), merged.join('、'));
          return merged;
        }
        hilog.info(0x0001, 'HeartRadio', '关键词：导入词已淡出（用了 %{public}d 次），改用现算画像词',
          settings.getImportedUsed());
      }
    }
    const artists: string[] = this.topArtists(5);
    const genres: string[] = this.topGenres(4);
    if (mode === 'local') {
      /*
       * 本地词表：歌单标签优先，艺人名补齐。
       * poolTags 是**上一轮**召回时记下来的（见 HeartPool.noteTag），所以第一次
       * 建池时它是空的 —— 那时只用艺人名 + 流派，效果跟原来差不多；第二轮起
       * 就有「影视剧里的中国风对唱」这种真正的风格词可用了。
       */
      const tags: string[] = extractTags(this.poolTags, 40);
      const words: string[] = localKeywords(artists, genres, tags, AI_MAX_KEYWORDS);
      if (words.length === 0) {
        hilog.info(0x0001, 'HeartRadio', '关键词：本地词表为空（画像与标签都空）');
        return [];
      }
      this.aiWords = words;
      this.aiWordsAt = Date.now();
      settings.setAiWords(words);
      hilog.info(0x0001, 'HeartRadio', '关键词（local）%{public}d 个：%{public}s',
        words.length, words.join('、'));
      return this.aiWords;
    }
    if (artists.length === 0 && this.poolTags.length === 0) {
      hilog.info(0x0001, 'HeartRadio', '关键词：画像为空，跳过');
      return [];
    }
    const titles: string[] = this.topTitles(8);
    const prompt: string = buildKeywordPrompt(artists, genres, titles, '',
      this.recentTagSummary(RecommendSettings.getInstance().getKwRecentWindow()),
      RecommendSettings.getInstance().isKwDualWindow() ? this.longTermTagSummary(10) : [],
      RecommendSettings.getInstance().getKwRecentWindow());
    const startedAt: number = Date.now();
    let words: string[] = [];
    if (mode === 'cloud') {
      const config: CloudKeywordConfig = new CloudKeywordConfig();
      config.baseUrl = settings.getAiCloudBase();
      config.apiKey = settings.getAiCloudKey();
      config.model = settings.getAiCloudModel();
      hilog.info(0x0001, 'HeartRadio', '关键词（cloud）：请求 %{public}s（model=%{public}s）',
        config.baseUrl, config.model);
      const text: string = await cloudChat(config, prompt, '关键词',
        this.aiReason.length > 0 ? this.aiReason : '关键词缓存过期');
      words = parseKeywords(text);
    } else {
      hilog.info(0x0001, 'HeartRadio', '关键词（device）：开始生成（艺人 %{public}d / 流派 %{public}d / 歌名 %{public}d）',
        artists.length, genres.length, titles.length);
      words = await aiKeywordsService().generate(prompt);
    }
    hilog.info(0x0001, 'HeartRadio', '关键词来源=%{public}s，prompt %{public}d 字，产出 %{public}d 个词',
      mode, prompt.length, words.length);
    if (words.length === 0) {
      hilog.warn(0x0001, 'HeartRadio', '关键词为空（%{public}s 失败），回退本地切词', mode);
      return [];
    }
    this.aiWords = words;
    this.aiWordsAt = Date.now();
    /*
     * 关键：cloud / device 这条路也要落盘。
     *
     * 之前只在 local 分支写了 setAiWords，云端生成完没存 —— 于是每次冷启动都
     * 重新请求一次云端（prompt 200 字 + 回答 40 字，约 500 tokens），
     * 用户「没点换新也看到云端请求」主要就是这里加每次启动的打标。
     */
    settings.setAiWords(words);
    hilog.info(0x0001, 'HeartRadio', '关键词（%{public}s）%{public}d 个（%{public}dms）：%{public}s',
      mode, words.length, Date.now() - startedAt, words.join('、'));
    return this.aiWords;
  }

  /** 画像里最常出现的艺人（按出现次数，去重） */
  /**
   * 用自然语言描述当前画像（设置页展示用）
   *
   * 只读、不调用模型：把「常听艺人 / 风格 / 最近在听 / 收藏数 / 标签分布」拼成两句话，
   * 让用户能一眼看出「系统现在认为我喜欢什么」——比看一堆权重数字直观。
   */
  describeProfile(): string {
    const artists: string[] = this.topArtists(4);
    const genres: string[] = this.topGenres(4);
    const favs: string[] = this.topTitles(3);
    const parts: string[] = [];
    if (artists.length > 0) {
      parts.push('常听 ' + artists.join('、'));
    }
    if (genres.length > 0) {
      parts.push('偏好风格 ' + genres.join('、'));
    }
    if (favs.length > 0) {
      parts.push('最近在听 ' + favs.join('、'));
    }
    const keywords: string[] = RecommendSettings.getInstance().getImportedKeywords();
    if (keywords.length > 0) {
      parts.push('召回关键词 ' + keywords.slice(0, 6).join('、'));
    }
    const desc: string = RecommendSettings.getInstance().getProfileDesc();
    if (desc.length > 0) {
      parts.push('你的自述「' + desc + '」');
    }
    if (parts.length === 0) {
      return '还没有足够的收听数据：听几首歌，或在下面写一段你喜欢的风格，画像会更快成形。';
    }
    return parts.join('；') + '。';
  }

  private topArtists(count: number): string[] {
    return this.countField(count, true);
  }

  /** 画像里最常见的流派标签 */
  private topGenres(count: number): string[] {
    const counter: Map<string, number> = new Map<string, number>();
    for (const doc of this.interestDocs) {
      const key: string = doc.genre.trim();
      if (key.length === 0) {
        continue;
      }
      counter.set(key, (counter.get(key) ?? 0) + 1);
    }
    if (counter.size === 0) {
      /*
       * 画像里的 doc 常常没有 genre（本地/历史里的歌没有流派字段），
       * 于是提示词里一直是「风格标签：（暂无）」。这里用打好的标签补上风格词 ——
       * 数据现成，成本为零。
       */
      const store: TagStore = TagStore.getInstance();
      for (const doc of this.interestDocs) {
        const tags: string[] = store.getLoose(doc.name, doc.singer);
        for (const tag of tags) {
          if (tag.startsWith('风格:')) {
            const word: string = tag.substring(3);
            counter.set(word, (counter.get(word) ?? 0) + 1);
          }
        }
      }
    }
    return HeartRadio.topKeys(counter, count);
  }

  /**
   * 以歌找歌：用一首**种子歌**重建候选池
   *
   * 三路召回（实测：一首种子约 200~400 首候选、其中 90% 是没听过的）：
   *   ① 同歌手作品（关键词搜单曲）
   *   ② 种子的风格/情绪关键词搜单曲（补长尾）
   *   ③ 当前池子里标签相近的歌（如果池子还在）
   *
   * 与 refresh() 的区别：召回依据不是画像，而是这一首歌 —— 方向由用户指定。
   */
  async buildSeedPool(seed: SongItem): Promise<number> {
    return this.buildSeedPoolFrom(seed.name, seed.singer);
  }

  /**
   * 以歌找歌（按「歌名 + 歌手」）：近期播放条里的种子走这条
   */
  async buildSeedPoolFrom(seedName: string, seedSinger: string): Promise<number> {
    if (this.refreshing) {
      return 0;
    }
    this.refreshing = true;
    try {
      const quality: string = PlaySession.getInstance().quality;
      // 旧池快照：用来把「种子之外的普通候选」按比例掺回去，避免整池都是同一个方向
      const prevPool: SongItem[] = this.poolOrder.slice();
      const gathered: SongItem[] = [];
      const seen: Set<string> = new Set<string>();
      const push = (item: SongItem): void => {
        const key: string = songKeyOfItem(item);
        if (seen.has(key) || item.name.trim().length === 0) {
          return;
        }
        seen.add(key);
        gathered.push(item);
      };

      // 标签 → 关键词（风格 + 情绪，最多 2 个）
      const tags: string[] = TagStore.getInstance().getLoose(seedName, seedSinger);
      const keywords: string[] = [];
      for (const tag of tags) {
        if (tag.startsWith('风格:') || tag.startsWith('情绪:')) {
          keywords.push(tag.substring(3));
        }
      }
      hilog.info(0x0001, 'HeartRadio', '以歌找歌：种子「%{public}s」，关键词 %{public}s',
        seedName, keywords.slice(0, 2).join('/'));

      // 平台跟随「设置 → 推荐 → 平台」那一项（qq / 网易 / 酷我…）
      const seedSource: string = RecommendSettings.getInstance().getSource();
      const useChannels: boolean = RecommendSettings.getInstance().isSeedUseChannels();
      const usePlaylists: boolean = RecommendSettings.getInstance().isSeedUsePlaylists();
      hilog.info(0x0001, 'HeartRadio', '以歌找歌通道：单曲/歌手 %{public}s｜歌单 %{public}s',
        String(useChannels), String(usePlaylists));

      // ① 同歌手
      const artist: string = seedSinger.split(/[、,\/&]/)[0].trim();
      if (useChannels && artist.length > 0) {
        try {
          const list = await searchMusic(artist, seedSource, 1, 30);
          for (const info of list) {
            push(songFromSearch(info, quality));
          }
        } catch (e) {
          hilog.warn(0x0001, 'HeartRadio', '以歌找歌：同歌手失败 %{public}s', String(e));
        }
      }
      // ② 关键词单曲（最多 2 个词，各 20 首）
      for (const kw of keywords.slice(0, 2)) {
        if (!useChannels) {
          break;
        }
        try {
          const list = await searchMusic(kw, seedSource, 1, 20);
          for (const info of list) {
            push(songFromSearch(info, quality));
          }
        } catch (e) {
          hilog.warn(0x0001, 'HeartRadio', '以歌找歌：关键词「%{public}s」失败', kw);
        }
      }
      // ④ 关键词歌单（原「歌单搜索」模式）：搜歌单 → 展开曲目
      if (usePlaylists) {
        const platforms: string[] = [seedSource];
        for (const kw of keywords.slice(0, 2)) {
          try {
            const outcome = await searchPlaylistsAll(kw, platforms, 1, 3);
            for (const pl of outcome.items) {
              try {
                const detail: LxListDetail = await getPlaylistDetailAll(pl.source, pl.id);
                for (const info of detail.list) {
                  push(songFromSearch(info, quality));
                }
              } catch (e) {
                // 单张歌单失败不影响其它
              }
              if (gathered.length > 400) {
                break;
              }
            }
          } catch (e) {
            hilog.warn(0x0001, 'HeartRadio', '以歌找歌：歌单搜索「%{public}s」失败', String(e));
          }
        }
      }

      // ③ 当前池子里标签相近的
      const store: TagStore = TagStore.getInstance();
      for (const item of this.poolOrder) {
        const itemTags: string[] = store.getLoose(item.name, item.singer);
        let hit: boolean = false;
        for (const t of itemTags) {
          for (const kw of keywords.slice(0, 2)) {
            if (t.endsWith(':' + kw)) {
              hit = true;
              break;
            }
          }
          if (hit) {
            break;
          }
        }
        if (hit) {
          push(item);
        }
        if (gathered.length > 500) {
          break;
        }
      }

      if (gathered.length === 0) {
        hilog.warn(0x0001, 'HeartRadio', '以歌找歌：一首都没召回');
        return 0;
      }
      const seedCount: number = gathered.length;
      /*
       * 种子占比上限：整池都来自「这一首歌的气质」会越听越窄。
       * 取 seedShare（默认 40%），剩下从**上一版池子**里随机补，
       * 保证每次以歌找歌之后仍有一半以上是按画像来的。
       */
      if (RecommendSettings.getInstance().isSeedShareEnabled()) {
        const pct: number = Math.max(20, Math.min(90,
          RecommendSettings.getInstance().getSeedSharePercent()));
        const targetTotal: number = Math.ceil(seedCount * 100 / pct);
        const need: number = Math.max(0, targetTotal - seedCount);
        const pool: SongItem[] = prevPool.slice();
        for (let i = pool.length - 1; i > 0; i--) {
          const j: number = Math.floor(Math.random() * (i + 1));
          const tmp: SongItem = pool[i];
          pool[i] = pool[j];
          pool[j] = tmp;
        }
        let added: number = 0;
        for (const item of pool) {
          if (added >= need) {
            break;
          }
          const before: number = gathered.length;
          push(item);
          if (gathered.length > before) {
            added += 1;
          }
        }
        hilog.info(0x0001, 'HeartRadio',
          '以歌找歌：种子 %{public}d 首 + 画像回落 %{public}d 首（种子占比 %{public}d%%）',
          seedCount, added, pct);
      }
      this.seedSession = true;
      this.seedSessionAt = Date.now();
      hilog.info(0x0001, 'HeartRadio', '以歌找歌：召回 %{public}d 首', gathered.length);

      /*
       * 用这批替换当前池 —— 但先把「正在放的那首」处理掉。
       *
       * 之前只换池、没停播也没清队列：旧队列还在响，探索页卡片却已经换成新的，
       * 用户看到「歌没变、卡片变了」。现在跟 reloadPool 一样：记下原来在不在播 →
       * 停播 → 清队列 → 换池 → 广播，由探索页重铺卡片并按原来的播放状态决定起播。
       */
      const wasPlaying: boolean =
        (AppStorage.get<string>('ps_player_status') ?? 'idle') === 'playing';
      AppStorage.setOrCreate('heart_reload_play', wasPlaying ? 1 : 0);
      void LxPlayer.getInstance().stop();
      PlaySession.getInstance().clearAllQueue();
      this.unloadPool();
      await this.applyLibrary(gathered, undefined, new Set<string>(), new Map<string, string>());
      // 通知界面：卡片重铺 + 队列重挂（探索页订阅 heart_reload_at）
      AppStorage.setOrCreate('heart_reload_at', Date.now());
      return gathered.length;
    } finally {
      this.refreshing = false;
    }
  }

  /**
   * 用**现有画像**重算一次关键词（不导入歌单）
   *
   * 场景：外部歌单没拉到歌、或者用户就是想按当前口味重新生成一批召回词。
   * 与 ensureAiKeywords 的区别：那条会复用缓存 / 尊重导入词；这条是「强制现在算」。
   */
  async refreshProfileKeywords(): Promise<string[]> {
    const settings: RecommendSettings = RecommendSettings.getInstance();
    const config: CloudKeywordConfig = new CloudKeywordConfig();
    config.baseUrl = settings.getAiCloudBase();
    config.apiKey = settings.getAiCloudKey();
    config.model = settings.getAiCloudModel();
    if (config.apiKey.trim().length === 0) {
      hilog.warn(0x0001, 'HeartRadio', '重算画像：没配云端 key');
      return [];
    }
    if (this.interestDocs.length === 0) {
      this.collectInterest();
    }
    const prompt: string = buildKeywordPrompt(this.topArtists(6), this.topGenres(5), this.topTitles(10),
      settings.getProfileDesc(), this.recentTagSummary(100));
    hilog.info(0x0001, 'HeartRadio', '重算画像：prompt %{public}d 字（艺人 %{public}d / 风格 %{public}d）',
      prompt.length, this.topArtists(6).length, this.topGenres(5).length);
    try {
      const text: string = await cloudChat(config, prompt, '画像重算', '手动：用现有数据重算');
      const words: string[] = parseKeywords(text);
      if (words.length > 0) {
        settings.setImportedKeywordsWithStamp(words);
        settings.markAutoRefreshDone();
        // 缓存也刷新，下一次建池直接用这批
        this.aiWords = words;
        this.aiWordsAt = Date.now();
        settings.setAiWords(words);
        hilog.info(0x0001, 'HeartRadio', '重算画像完成：%{public}d 个词', words.length);
      }
      return words;
    } catch (e) {
      hilog.warn(0x0001, 'HeartRadio', '重算画像失败：%{public}s', String(e));
      return [];
    }
  }

  /**
   * **长期**标签分布（全部画像 doc，不限最近）
   *
   * 与 recentTagSummary 配对使用：近期看趋势，长期看基线。
   */
  private longTermTagSummary(count: number): string[] {
    const counter: Map<string, number> = new Map<string, number>();
    const store: TagStore = TagStore.getInstance();
    for (const doc of this.interestDocs) {
      const tags: string[] = store.getLoose(doc.name, doc.singer);
      for (const tag of tags) {
        const cut: number = tag.indexOf(':');
        const dim: string = cut > 0 ? tag.substring(0, cut) : '';
        const word: string = cut > 0 ? tag.substring(cut + 1) : tag;
        if (dim !== '风格' && dim !== '情绪' && dim !== '场景' && dim !== '主题') {
          continue;
        }
        counter.set(word, (counter.get(word) ?? 0) + 1);
      }
    }
    if (counter.size === 0) {
      return [];
    }
    const words: string[] = HeartRadio.topKeys(counter, count);
    const out: string[] = [];
    for (const word of words) {
      out.push(`${word}×${counter.get(word) ?? 0}`);
    }
    return out;
  }

  /**
   * 最近 N 首听歌的**标签统计**（给关键词提示词用）
   *
   * 为什么不用歌名：模型看到「三千相思」「探世书」只能瞎猜，而标签是我们已经打好的
   * 风格/情绪/场景，直接给「古风×12、伤感×9」准得多。
   *
   * 数据来源：ListenLog 的最近 N 首 → TagStore 宽松查表 → 按裸词计数。
   * 一个标签都没有时返回空数组，调用方回退到歌名（老行为）。
   */
  private recentTagSummary(limit: number): string[] {
    const songs: ListenSong[] = ListenLog.getInstance().recentSongs(limit);
    const counter: Map<string, number> = new Map<string, number>();
    const store: TagStore = TagStore.getInstance();
    for (const song of songs) {
      const tags: string[] = store.getLoose(song.name, song.singer);
      for (const tag of tags) {
        const cut: number = tag.indexOf(':');
        const dim: string = cut > 0 ? tag.substring(0, cut) : '';
        const word: string = cut > 0 ? tag.substring(cut + 1) : tag;
        // 只要「品味相关」的维度，语种/版本/时长对生成关键词没帮助
        if (dim !== '风格' && dim !== '情绪' && dim !== '场景' && dim !== '主题') {
          continue;
        }
        counter.set(word, (counter.get(word) ?? 0) + 1);
      }
    }
    if (counter.size === 0) {
      return [];
    }
    const words: string[] = HeartRadio.topKeys(counter, 10);
    const out: string[] = [];
    for (const word of words) {
      out.push(`${word}×${counter.get(word) ?? 0}`);
    }
    hilog.info(0x0001, 'HeartRadio', '近期听歌标签：样本 %{public}d 首，产出 %{public}d 个词',
      songs.length, out.length);
    return out;
  }

  /** 画像里的歌名样本（给模型看「他最近在听什么」，不要求它照抄） */
  private topTitles(count: number): string[] {
    const out: string[] = [];
    for (const doc of this.interestDocs) {
      if (doc.name.length === 0) {
        continue;
      }
      out.push(doc.name);
      if (out.length >= count) {
        break;
      }
    }
    return out;
  }

  /** 按艺人字段计数取前 N（artists=true） */
  private countField(count: number, artists: boolean): string[] {
    const counter: Map<string, number> = new Map<string, number>();
    for (const doc of this.interestDocs) {
      const key: string = doc.singer.trim();
      if (key.length === 0) {
        continue;
      }
      counter.set(key, (counter.get(key) ?? 0) + 1);
    }
    return HeartRadio.topKeys(counter, count);
  }

  /** Map 按值降序取前 N 个 key */
  private static topKeys(counter: Map<string, number>, count: number): string[] {
    const keys: string[] = [];
    counter.forEach((_value: number, key: string) => {
      keys.push(key);
    });
    keys.sort((a: string, b: string): number => {
      const va: number = counter.get(a) ?? 0;
      const vb: number = counter.get(b) ?? 0;
      return vb - va;
    });
    return keys.slice(0, count);
  }

  /**
   * 启动预热（设置里「启动时预拉候选池并填队列」打开时才走）
   *
   * 流程就是用户要的那条：**请求池子 → 清洗 → 取一批 → 直接填进播放队列**，不缓存、不自动播。
   * 每一步都打埋点，最后汇总成一行 `HeartTrace`，方便看时间和消耗花在哪：
   *
   *   HeartTrace: 启动预热 总 5820ms｜画像 12ms｜召回 5120ms｜取批 8ms｜填队列 20 首
   */
  async startupWarmup(): Promise<number> {
    if (!RecommendSettings.getInstance().isStartupPoolEnabled()) {
      return 0;
    }
    const trace: HeartTrace = HeartTrace.begin('启动预热');
    try {
      // 1) 画像（没缓存，每次现扫：历史 + 收藏 + 本地曲库）
      this.collectInterest();
      trace.mark('画像');
      trace.note('画像 ' + String(this.interestDocs.length) + ' 首');

      // 2) 召回（分步加载的第一批就够填队列，不等后台补齐）
      const fresh: number = await this.refresh();
      trace.mark('召回');
      trace.note('池子 ' + String(this.poolSize) + ' 首');
      if (fresh === 0) {
        trace.end('召回为空，跳过填队列');
        return 0;
      }

      // 3) 取一批（走 batch：会同时写「已推过」记录，避免下次又推同样的一批）
      const cards: ExploreCard[] = this.batchFast(STARTUP_QUEUE_SIZE);
      trace.mark('取批');
      if (cards.length === 0) {
        trace.end('取批为空');
        return 0;
      }

      // 4) 填队列（只填不播）
      const songs: SongItem[] = [];
      for (const card of cards) {
        songs.push(card.item);
      }
      const filled: number = PlaySession.getInstance().prefillQueue(songs);
      // 首屏样本：以后换大模型做召回时，直接对比这几首就能看出推荐风格变了没有
      const sample: string[] = [];
      for (let i = 0; i < songs.length && i < 10; i++) {
        sample.push(songs[i].name + ' - ' + songs[i].singer);
      }
      hilog.info(0x0001, 'HeartRadio', '首屏样本（前 10 首）：%{public}s', sample.join('；'));
      trace.mark('填队列');
      trace.note('填队列 ' + String(filled) + ' 首');
      trace.end();
      return filled;
    } catch (e) {
      const text: string = e instanceof Error ? e.message : JSON.stringify(e);
      trace.end('失败：' + text);
      return 0;
    }
  }

  /**
   * 原版建池（心动模式总开关关着时走这条路）
   *
   * 与分步加载的区别：不拆阶段、不做后台补齐、不写首屏快照 —— 建完直接入库，
   * 就是这些实验功能加进来之前的行为。
   */
  private async refreshClassic(source: string): Promise<number> {
    try {
      const full: HeartPoolResult = await HeartPool.build(source, this.interestDocs,
        this.recentKeys(), this.recentIds(), false, false);
      if (full.songs.length === 0) {
        return 0;
      }
      await this.applyLibrary(full.songs, full.fresh, full.collectedKeys, full.origins, full.pop, full.tags);
      if (USE_POOL_CACHE) {
      this.saveCacheThrottled(source);
    }
      return full.songs.length;
    } finally {
      this.refreshing = false;
    }
  }

  /**
   * 卸载候选池（设置页手动操作用）
   *
   * 清掉引擎里的候选库、歌单映射与已展示记录，并删掉落盘缓存。
   * **画像不动**（口味向量、亲和、黑名单都在 HeartStore 里），所以重建之后
   * 排序依据还是你原来的口味。
   */
  /**
   * 丢掉关键词缓存（内存 + 落盘）
   *
   * 重新加载候选池时用：让下一轮 ensureAiKeywords 真的去问云端，
   * 而不是继续用 6 小时内那份旧词。
   */
  dropKeywordCache(): void {
    this.aiWords = [];
    this.aiWordsAt = 0;
    RecommendSettings.getInstance().clearAiWords();
    hilog.info(0x0001, 'HeartRadio', '关键词缓存已丢弃（下次建池会重新请求）');
  }

  unloadPool(): void {
    this.engine.clearLibrary();
    this.songs = new Map<string, SongItem>();
    this.docsById = new Map<string, HeartDoc>();
    this.docsByKey = new Map<string, HeartDoc>();
    this.shownKeys = new Set<string>();
    this.shownIds = new Set<string>();
    this.ready = false;
    this.poolSize = 0;
    /*
     * AI 词跟着画像走，但候选池换了就该重新问一次模型。
     *
     * 注意：以前只清了内存缓存，**落盘那份没清** —— 于是下一次 ensureAiKeywords
     * 又从 recommend_settings.json 里读回旧词（6 小时内有效），等于白清。
     * 现在按设置一起丢：用户在候选池页点「重新加载」这种深层操作，就是要换一批词。
     */
    if (RecommendSettings.getInstance().isKwRefreshOnReload()) {
      this.dropKeywordCache();
    } else {
      this.aiWords = [];
      this.aiWordsAt = 0;
    }
    this.poolTags = [];
    HeartCache.getInstance().clear();
    hilog.info(0x0001, 'HeartRadio', '候选池已卸载');
  }

  /** 重新加载候选池：跳过单飞与写盘节流，强制重建一次 */
  async reloadPool(): Promise<number> {
    /*
     * 等当前刷新跑完再重来，**不能**直接把 refreshing 置 false。
     *
     * 之前那样做会和新一轮 warmUp/后台补池叠成两条流水线：日志里能看到两组
     * 「候选 310 / 414 / 308…」交错出现，同一次换新还把模型调了两遍。
     * 现在最多等 10 秒，等不到就放弃这次重载（总比双倍网络好）。
     */
    let waited: number = 0;
    while (this.refreshing && waited < 10000) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => resolve(), 200);
      });
      waited += 200;
    }
    this.lastCacheSaveAt = 0;
    /*
     * 手动重载是「重新开始」：把当前播放队列、引擎候选库、落盘缓存全清掉，
     * 然后按画像 + 出现记录重新召回一遍。
     *
     * 注意**不清** HeartSeen —— 那份记录正是用来避免「推过的歌又回来」的。
     */
    /*
     * 先记下「原来在不在播」：重新加载后要不要自动起播，取决于这个。
     * 原来没在播（比如只是打开了 App 在看列表），重载后自动出声会很突兀。
     */
    const wasPlaying: boolean =
      (AppStorage.get<string>('ps_player_status') ?? 'idle') === 'playing';
    AppStorage.setOrCreate('heart_reload_play', wasPlaying ? 1 : 0);
    // 先停播放：用户点「重新加载」的意图是「重新开始」，不是让旧队列继续响
    void LxPlayer.getInstance().stop();
    PlaySession.getInstance().clearAllQueue();
    this.unloadPool();
    hilog.info(0x0001, 'HeartRadio', '手动重新加载候选池（队列与候选库已清空，已排除 %{public}d 首推过的歌）',
      HeartSeen.getInstance().size());
    const fresh: number = await this.refresh();
    // 通知界面：卡片要重铺、队列要重挂（探索页订阅这个 key）
    AppStorage.setOrCreate('heart_reload_at', Date.now());
    return fresh;
  }

  /** 分步加载的第二步：补齐剩余入口，再增量入库并刷新缓存 */
  private async finishRest(ctx: PoolCtx, source: string): Promise<void> {
    /*
     * 后台按「五小批」补池：每批跑完就 assemble → 增量入库 → 让出 80ms。
     *
     * 不一次补完的理由：一口气补齐要同时 hold 住所有入口的返回结果并重建索引，
     * 真机上就是那一两秒的顿挫。分批之后每批只加几十~几百首，界面始终在响应，
     * 用户在刷的时候候选池已经在悄悄长大。
     */
    const steps: (() => Promise<void>)[] = [
      (): Promise<void> => HeartPool.stepBoards(ctx),
      (): Promise<void> => HeartPool.stepPlaylists(ctx),
      (): Promise<void> => HeartPool.stepArtists(ctx),
      (): Promise<void> => HeartPool.stepSearchedPlaylists(ctx),
      (): Promise<void> => HeartPool.stepSearchedSongs(ctx),
    ];
    try {
      let stepIndex: number = 0;
      for (const step of steps) {
        stepIndex += 1;
        const stepAt: number = Date.now();
        await step();
        hilog.info(0x0001, 'HeartRadio', '补池第 %{public}d 步完成：%{public}dms',
          stepIndex, Date.now() - stepAt);
        const part: HeartPoolResult = HeartPool.assemble(ctx);
        if (part.songs.length === 0) {
          continue;
        }
        /*
         * 每一步都写盘是之前忽略的大坑：s.writeSync 是**同步**文件 IO，
         * 一次写几百首（含 musicInfoJson，约 1~2MB）会把 JS 线程整个卡住几秒，
         * 探针日志里那几条 Probe: main thread stalled 4200ms 就是它。
         * 现在只在整轮补完之后写一次，且 30 秒内不重复写。
         */
        await this.applyLibrary(part.songs, part.fresh, part.collectedKeys, part.origins, part.pop, part.tags);
        // 每批之间歇一下，把主线程让给渲染
        await new Promise<void>((resolve: () => void) => {
          setTimeout(() => {
            resolve();
          }, 2000);
        });
      }
      // 整轮补完写一次盘
      if (USE_POOL_CACHE) {
      this.saveCacheThrottled(source);
    }
    } catch (e) {
      hilog.warn(0x0001, 'HeartRadio', '补齐候选池失败：%{public}s', JSON.stringify(e));
    } finally {
      this.refreshing = false;
    }
  }

  /** 节流写盘：30 秒内只写一次，且不在调用栈里同步写（延后到空闲） */
  private saveCacheThrottled(source: string): void {
    const now: number = Date.now();
    if (now - this.lastCacheSaveAt < 30000) {
      return;
    }
    this.lastCacheSaveAt = now;
    if (!this.ready) {
      return;
    }
    const songs: SongItem[] = [];
    this.songs.forEach((song: SongItem) => {
      songs.push(song);
    });
    const fresh: Map<string, number> = new Map<string, number>();
    const collected: Set<string> = new Set<string>();
    const origins: Map<string, string> = new Map<string, string>();
    this.docsByKey.forEach((doc: HeartDoc, key: string) => {
      fresh.set(key, doc.freshBoost);
      if (doc.fromCollectedPlaylist) {
        collected.add(key);
      }
      origins.set(key, doc.recallOrigin);
    });
    setTimeout(() => {
      if (USE_POOL_CACHE) {
        void HeartCache.getInstance().save(source, songs, fresh, collected, origins);
      }
    }, 0);
  }

  /**
   * 读本地画像：播放历史 + 收藏 + 本地曲库（去重）
   *
   * 真机上这一步能吃掉 3.6 秒 —— 日志 explore: prepareCached 670 songs in 3690ms
   * 里，applyLibrary 只占 47ms，剩下的时间全在这里，主要是 LocalMusic.songsForUi()
   * 扫本地曲库。所以加两条：结果按 TTL 缓存（默认 60 秒），并且每一步都打耗时。
   */
  private collectInterest(): void {
    const now: number = Date.now();
    if (this.interestDocs.length > 0 && now - this.interestAt < INTEREST_TTL_MS) {
      return;
    }
    this.interestAt = now;
    const t0: number = now;
    const docs: HeartDoc[] = [];
    const seen: Set<string> = new Set<string>();
    const favKeys: Set<string> = this.favoriteKeys();
    const push = (doc: HeartDoc): void => {
      if (doc.id.length === 0 || seen.has(doc.id)) {
        return;
      }
      seen.add(doc.id);
      docs.push(doc);
    };
    const tListen: number = Date.now();
    const recent: ListenSong[] = ListenLog.getInstance().recentSongs(INTEREST_HISTORY);
    const listenCost: number = Date.now() - tListen;
    for (let i = 0; i < recent.length; i++) {
      const song: ListenSong = recent[i];
      push(docOfListen(song, favKeys.has(songKeyOf(song.name, song.singer))));
    }
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    for (let i = 0; i < favs.length; i++) {
      // 画像不是候选池，新鲜度无意义，传 0
      push(docOfItem(favs[i], true, 0));
    }
    const tLocal: number = Date.now();
    const locals: SongItem[] = LocalMusic.getInstance().songsForUi();
    const localCost: number = Date.now() - tLocal;
    for (let i = 0; i < locals.length; i++) {
      push(docOfItem(locals[i], favKeys.has(songKeyOfItem(locals[i])), 0));
    }
    hilog.info(0x0001, 'HeartRadio',
      'collectInterest: %{public}d 首（历史 %{public}dms / 本地 %{public}dms / 共 %{public}dms，本地 %{public}d 首）',
      docs.length, listenCost, localCost, Date.now() - t0, locals.length);
    this.interestDocs = docs;
    this.seeds = this.pickSeeds(favKeys);
    // 收藏本身也进喜欢的账（跨音源按 key）
    this.likedKeys = new Set<string>();
    favKeys.forEach((key: string) => {
      this.likedKeys.add(key);
    });
  }

  /** 种子（口味锚点）：优先收藏；不足 3 个用最近的补 */
  private pickSeeds(favKeys: Set<string>): HeartDoc[] {
    const seeds: HeartDoc[] = [];
    for (let i = 0; i < this.interestDocs.length && seeds.length < SEED_MAX; i++) {
      if (favKeys.has(songKeyOf(this.interestDocs[i].name, this.interestDocs[i].singer))) {
        seeds.push(this.interestDocs[i]);
      }
    }
    if (seeds.length < 3) {
      for (let i = 0; i < this.interestDocs.length && seeds.length < SEED_MAX; i++) {
        if (!seeds.includes(this.interestDocs[i])) {
          seeds.push(this.interestDocs[i]);
        }
      }
    }
    return seeds;
  }

  /** 收藏的身份键集合（唯一事实源：PlaySession 的收藏） */
  private favoriteKeys(): Set<string> {
    const out: Set<string> = new Set<string>();
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    for (let i = 0; i < favs.length; i++) {
      out.add(songKeyOfItem(favs[i]));
    }
    return out;
  }

  /** 最近听过的 id（不放进候选池） */
  private recentIds(): Set<string> {
    const out: Set<string> = new Set<string>();
    const recent: ListenSong[] = ListenLog.getInstance().recentSongs(EXCLUDE_RECENT);
    for (let i = 0; i < recent.length; i++) {
      if (recent[i].id.length > 0) {
        out.add(recent[i].id);
      }
    }
    return out;
  }

  /** 最近听过的身份键（跨音源也不推荐刚听过的） */
  private recentKeys(): Set<string> {
    const out: Set<string> = new Set<string>();
    const recent: ListenSong[] = ListenLog.getInstance().recentSongs(EXCLUDE_RECENT);
    for (let i = 0; i < recent.length; i++) {
      out.add(songKeyOf(recent[i].name, recent[i].singer));
    }
    return out;
  }

  /**
   * 候选池 → 引擎全库（候选只用来打分，不参与画像）
   *
   * @param fresh 身份键 → 新鲜度（来自 HeartPool）；不传表示这是缓存池，
   *              按池内位次近似还原（缓存存的是上次按新鲜度排好的顺序）
   */
  private async applyLibrary(items: SongItem[], fresh?: Map<string, number>, collectedKeys?: Set<string>,
    origins?: Map<string, string>, pop?: Map<string, number>, tags?: string[]): Promise<void> {
    if (tags !== undefined && tags.length > 0) {
      // 记下这轮见过的歌单名/榜单名，下一轮 local 模式拿来当关键词
      this.poolTags = tags;
    }
    const applyAt: number = Date.now();
    /*
     * 不整体清空三张表：增量入库之后，引擎里可能还留着上一轮池子里的歌
     * （syncLibrary 只增不删），这里要是清掉，那些歌就再也找不到 SongItem 了。
     */
    const previousSongs: Map<string, SongItem> = this.songs;
    const previousDocsById: Map<string, HeartDoc> = this.docsById;
    const previousDocsByKey: Map<string, HeartDoc> = this.docsByKey;
    this.docsById = new Map<string, HeartDoc>(previousDocsById);
    this.docsByKey = new Map<string, HeartDoc>(previousDocsByKey);
    this.songs = new Map<string, SongItem>(previousSongs);
    if (items.length === 0) {
      return;
    }
    const favKeys: Set<string> = this.favoriteKeys();
    const docs: HeartDoc[] = [];
    /*
     * 分片构建：docOfItem 每首都得 JSON.parse 一次 musicInfoJson，一千多首连着做
     * 会连续占住主线程一两秒（真机上就是 THREAD_BLOCK_3S 的一部分）。每 120 首
     * 让出一次事件循环，界面就能喘口气。
     */
    for (let i = 0; i < items.length; i++) {
      const item: SongItem = items[i];
      const key: string = songKeyOfItem(item);
      const boost: number = fresh === undefined
        ? cacheFreshOfRank(i, items.length)
        : boostOf(fresh, key);
      const doc: HeartDoc = docOfItem(item, favKeys.has(key), boost);
      doc.recallOrigin = origins?.get(key) ?? '';
      doc.fromCollectedPlaylist = collectedKeys !== undefined && collectedKeys.has(key);
      docs.push(doc);
      this.docsById.set(doc.id, doc);
      this.docsByKey.set(key, doc);
      this.songs.set(item.id, item);
      if ((i + 1) % DOC_SLICE === 0) {
        await HeartRadio.yieldToUi();
      }
    }
    // 播放次数：从 ListenLog 的真实流水统计（听满 30 秒才算一次，和「回响」同口径），
    // 挂到 doc 上作为「熟悉度」信号 —— 引擎打分里有一项专门吃它
    const plays: Map<string, number> = this.playCounts();
    for (let i = 0; i < docs.length; i++) {
      const count: number | undefined = plays.get(songKeyOf(docs[i].name, docs[i].singer));
      if (count !== undefined) {
        docs[i].plays = count;
      }
      if (pop !== undefined) {
        const heat: number | undefined = pop.get(songKeyOf(docs[i].name, docs[i].singer));
        if (heat !== undefined) {
          docs[i].popularity = heat;
        }
      }
    }
    /*
     * 首次建库 / 库长得太大时才全量重编码（全量会重拟合 IDF、并顺手裁掉老旧候选）；
     * 平时刷新走增量 —— 这是「刷完一轮池子不再卡一秒」的关键。
     */
    if (this.engine.librarySize === 0 || this.engine.librarySize > LIBRARY_SOFT_LIMIT) {
      await this.engine.setLibraryAsync(docs);
    } else {
      await this.engine.syncLibraryAsync(docs);
    }
    const recent = ListenLog.getInstance().recentSongs(INTEREST_HISTORY).reverse();
    this.engine.setHistory(recent.map((song: ListenSong): HeartDoc =>
      docOfListen(song, favKeys.has(songKeyOf(song.name, song.singer)))));
    if (this.sessionSeed !== null) {
      this.engine.setSeeds([this.sessionSeed]);
    } else if (this.seeds.length > 0) {
      this.engine.setSeeds(this.seeds);
    }
    this.poolSize = items.length;
    this.poolOrder = items.slice();
    this.ready = true;
    hilog.info(0x0001, 'HeartRadio', 'applyLibrary %{public}d 首，用时 %{public}dms',
      items.length, Date.now() - applyAt);
    // P2：库装好之后再训会话嵌入（它要的是播放历史，与候选池无关，但放在这里能保证
    // 只有一次训练，而且赶在第一批出歌之前）
    // 总开关关着时不训序列模型（权重本来就 0，训了也是白花 80ms）
    if (RecommendSettings.getInstance().getHeartEnabled()) {
      this.trainSeq();
    }
    // P0 埋点：把「各召回渠道的曝光/完播」打一行，用来判断该砍哪个渠道
    /*
     * 池子是从缓存文件恢复时，origins 可能是空的（老缓存没存来源），
     * 这时归因全是 unknown —— 不是埋点没工作，是数据源没有来源字段。
     * 打一行提示，避免把「unknown 100%」误读成埋点失效。
     */
    if (origins === undefined || origins.size === 0) {
      hilog.info(0x0001, 'HeartImpr', '来源归因：本次池子没有来源信息（缓存恢复），点一次「换新」重建池即可');
    } else {
      // 先按「本次池子的来源分布」打一行，证明召回渠道真的有记下来
      const dist: Map<string, number> = new Map<string, number>();
      origins.forEach((channel: string) => {
        const name: string = channel.length > 0 ? channel : 'unknown';
        dist.set(name, (dist.get(name) ?? 0) + 1);
      });
      const parts: string[] = [];
      dist.forEach((count: number, name: string) => {
        parts.push(`${name}=${count}`);
      });
      hilog.info(0x0001, 'HeartImpr', '本次池子来源：%{public}s', parts.join('｜'));
      hilog.info(0x0001, 'HeartImpr', '来源归因（历史累计）：%{public}s', HeartImpr.getInstance().summary());
    }
    // 智能打标：开关关着时这里什么都不做
    this.maybeRunTagging();
  }

  /**
   * 智能打标（受设置里的总开关控制）
   *
   * 建池结束就异步跑，不阻塞出歌：先按规则标注 + 初筛，剩下的批量问模型，
   * 回来后把标签加权回填到 doc.tagBoost，并让打分板失效 —— 下一批按新权重排。
   */
  /** 歌名 → 宽松名（去括号/空格/标点/全角），与 TagService 的 looseNameOf 同一口径 */
  private looseNameOf(name: string): string {
    return name.toLowerCase()
      .replace(/[\uff08(\u3010\[].*?[)\uff09\u3011\]]/g, '')
      .replace(/[\s\u3000\-_\u2014\u00b7.,\uff0c\u3002:\uff1a'\"]/g, '');
  }

  /** boosts 的键（songKey 用 \u0001 分隔）→ 更宽松的键（去空格/标点/全角括号） */
  private looseKeyOfBoost(key: string): string {
    return key.toLowerCase()
      .replace(/[（(【\[].*?[)）】\]]/g, '')
      .replace(/[\s\u3000\-—_·.,，。:：'\"'`]/g, '');
  }

  private maybeRunTagging(): void {
    // 每个早退分支都留一行：否则「打标为什么没跑」只能靠猜
    if (!RecommendSettings.getInstance().isTagMode()) {
      hilog.info(0x0001, 'HeartRadio', '打标跳过：总开关未开启');
      return;
    }
    if (TagService.getInstance().isRunning()) {
      hilog.info(0x0001, 'HeartRadio', '打标跳过：上一轮还在跑');
      return;
    }
    const throttle: string = TagService.getInstance().throttleReason();
    if (throttle.length > 0) {
      hilog.info(0x0001, 'HeartRadio', '打标跳过：%{public}s', throttle);
      return;
    }
    const items: SongItem[] = this.poolOrder.slice();
    if (items.length === 0) {
      hilog.info(0x0001, 'HeartRadio', '打标跳过：候选池为空');
      return;
    }
    hilog.info(0x0001, 'HeartRadio', '打标开始：池子 %{public}d 首', items.length);
    const trace: HeartTrace = HeartTrace.begin('打标');
    /*
     * 画像标签表：先数「你收藏的歌」都有哪些标签，再交给 TagService 做查表匹配。
     *
     * 为什么不用那 8 个召回关键词：词表太窄（华语流行/怀旧金曲…），3000 首里只有
     * 五百多首能对上；而收藏歌的标签分布是你真实偏好的直接反映。
     */
    const counts: Map<string, number> = new Map<string, number>();
    const favs: Set<string> = this.favoriteKeys();
    favs.forEach((key: string) => {
      const doc: HeartDoc | undefined = this.docsByKey.get(key);
      if (doc === undefined) {
        return;
      }
      const tags: string[] = TagStore.getInstance().getLoose(doc.name, doc.singer);
      for (const tag of tags) {
        // 归一后再统计：否则「古风流行」「国风女声」这种长尾词会各占一个坑
        const canonical: string = normalizeTag(tag);
        counts.set(canonical, (counts.get(canonical) ?? 0) + 1);
      }
    });
    const profile: TagMatcher = TagMatcher.fromCounts(counts);
    hilog.info(0x0001, 'HeartRadio', '画像标签：收藏 %{public}d 首，贡献 %{public}d 个标签',
      favs.size, profile.count());
    void TagService.getInstance().run(items, profile, (boosts: Map<string, number>) => {
      let applied: number = 0;
      /*
       * boosts 的键是 songKey（歌名+歌手归一），不是 SongItem.id ——
       * 池子从缓存恢复时 id 可能和引擎库对不上，用 id 查会得到「回填 0 首」。
       */
      /*
       * 反向遍历：以「库内 doc」为主，用 doc 自己的名字/歌手算键去查 boosts。
       *
       * 之前是遍历 boosts 查 doc，两边键对不上就整条丢掉（诊断里 755 只命中 544）。
       * 反过来查，命中率只取决于「是不是同一首歌」，不再受两次快照差异影响；
       * 再加一层宽松 key 兜底（去空格/全角/标点）。
       */
      let found: number = 0;
      /*
       * 直接在「当前库内 doc」上重算 boost，不再依赖 TagService 回传的键。
       *
       * 原因：打标要跑 50 多秒，期间池子可能被重建（日志里就有「上一轮还在跑」），
       * TagService 手里的 items 是**旧快照**，和此刻的 docsByKey 只有不到一半重合
       * —— 诊断里 833 条 boosts 只命中 377 个 doc，就是快照错位，不是键写错了。
       *
       * 改成：用 doc 自己的名字/歌手去标签库查，命中就按画像表算加权。
       */
      this.docsByKey.forEach((doc: HeartDoc, _key: string) => {
        const tags: string[] = TagStore.getInstance().getLoose(doc.name, doc.singer);
        if (tags.length === 0) {
          return;
        }
        found += 1;
        const boost: number = profile.boostOf(tags);
        doc.tagBoost = boost;
        if (boost > 0) {
          applied += 1;
        }
      });
      this.engine.invalidateBoard();
      /*
       * 回填诊断：这三个数字能一次定位「为什么只回填了一半」——
       *   boosts    = TagService 判出有标签的歌数
       *   库内 key  = 引擎里能找到的 doc 数
       *   命中      = 真正写进 doc.tagBoost 的数
       * 三者关系：
       *   boosts 少 → 标签没查到（TagStore 的 key 问题）
       *   库内 key 少 → 引擎库没装全（applyLibrary 问题）
       *   命中 < min(两者) → 键的归一化还不一致
       */
      /*
       * 两个数字分开看，别再混：
       *   found   = 键对上的（标签确实写进去了）
       *   boosted = 其中与「画像关键词」有重叠、加权 > 0 的
       * 509 那个旧数字其实是 boosted —— 一半歌的标签跟当前画像词没交集，
       * 标签都在，只是没加分。
       */
      hilog.info(0x0001, 'HeartRadio',
        '回填诊断：boosts %{public}d｜库内 key %{public}d｜键命中 %{public}d｜加权>0 %{public}d',
        boosts.size, this.docsByKey.size, found, applied);
      trace.mark('回填');
      trace.note(`回填 ${applied} 首`);
      trace.end('打标完成');
      hilog.info(0x0001, 'HeartRadio', '标签重排：回填 %{public}d 首，下一批按新权重排', applied);
    });
  }
  /**
   * P2：用播放历史训 item2vec，并把「最近在听的中心向量」挂成打分器
   *
   * 数据来自 ListenLog 的原始记录（带 startedAt）：按 30 分钟切会话，再喂给 skip-gram。
   * 记录太少（< 5 条）或者训不出来时，把打分器置空 —— 排序退回内容相似，不会崩。
   */
  private trainSeq(): void {
    try {
      const log = ListenLog.getInstance();
      const records = log.allRecords();
      if (records.length < 5) {
        this.engine.setSeqScorer(null);
        return;
      }
      const sorted: ListenRecord[] = records.slice()
        .sort((a: ListenRecord, b: ListenRecord) => a.startedAt - b.startedAt);
      const sequences: string[][] = [];
      let current: string[] = [];
      let lastTs: number = 0;
      for (const record of sorted) {
        if (record.startedAt <= 0) {
          continue;
        }
        const song: ListenSong | undefined = log.songByKey(record.songKey);
        if (song === undefined) {
          continue;
        }
        if (lastTs > 0 && record.startedAt - lastTs > SEQ_GAP_MS && current.length > 0) {
          sequences.push(current);
          current = [];
        }
        current.push(songKeyOf(song.name, song.singer));
        lastTs = record.startedAt;
      }
      if (current.length > 0) {
        sequences.push(current);
      }
      this.seq.train(sequences);
      if (!this.seq.isTrained) {
        this.engine.setSeqScorer(null);
        return;
      }
      // 中心向量取「最近 50 首」：越近越能代表这个阶段在听什么
      const recentKeys: string[] = [];
      for (let i = sequences.length - 1; i >= 0 && recentKeys.length < 50; i--) {
        const seq: string[] = sequences[i];
        for (let j = seq.length - 1; j >= 0 && recentKeys.length < 50; j--) {
          recentKeys.push(seq[j]);
        }
      }
      const centroid: Float32Array | null = this.seq.centroidOf(recentKeys);
      if (centroid === null) {
        this.engine.setSeqScorer(null);
        return;
      }
      this.engine.setSeqScorer((doc: HeartDoc): number => {
        const vec: Float32Array | null = this.seq.vectorOf(songKeyOf(doc.name, doc.singer));
        if (vec === null) {
          return 0;
        }
        return cosine(vec, centroid);
      });
      console.info(`heart seq: ${this.seq.size} 首嵌入 / ${sequences.length} 个会话`);
    } catch (e) {
      // 序列特征是加分项：训失败就退回内容相似，不能让整页推荐挂掉
      this.engine.setSeqScorer(null);
    }
  }

  /** 每首歌的真实播放次数（按「歌名+歌手」认歌，跨音源合并） */
  private playCounts(): Map<string, number> {
    const counts: Map<string, number> = new Map<string, number>();
    try {
      const log = ListenLog.getInstance();
      const records: ListenRecord[] = log.allRecords();
      for (const record of records) {
        // 30 秒以下不算一次播放：与 ListenLog 的计数口径保持一致
        if (record.playedMs < HEART_PLAY_MS) {
          continue;
        }
        const song: ListenSong | undefined = log.songByKey(record.songKey);
        if (song === undefined) {
          continue;
        }
        const key: string = songKeyOf(song.name, song.singer);
        counts.set(key, (counts.get(key) ?? 0) + 1);
      }
    } catch (e) {
      // 统计失败不影响出歌：所有 doc 的 plays 保持 0，热度项自然为 0
    }
    return counts;
  }

  /** 成批出歌（同一池子里换一批；按身份跨音源去重） */
  /**
   * 把一批歌标记成「已经出过」
   *
   * 场景：冷启动时首屏用的是**上次队列**（resumeCards），那些歌并没有经过
   * `batch()`，所以 `shownIds/shownKeys` 里没有它们。之后补歌时引擎认为它们
   * 「没出过」，又把它们排进来 —— 表现就是每批 10 首里有 2~3 首是队列里已有的，
   * 被 appendToQueue 判重丢掉，用户看到的就是「补了但只多了几首」。
   */
  markShown(items: SongItem[]): void {
    const keys: string[] = [];
    for (const item of items) {
      const key: string = songKeyOfItem(item);
      this.shownIds.add(item.id);
      this.shownKeys.add(key);
      keys.push(key);
    }
    if (keys.length > 0) {
      // 也写进跨会话记录：这批是「上次队列」，先按临时排除记
      HeartSeen.getInstance().add(keys, RecommendSettings.getInstance().getTempExcludeMs());
    }
    // P0 曝光：这批歌已经推到用户面前（含来源，便于后续归因）
    for (const item of items) {
      const doc: HeartDoc | undefined = this.docsById.get(item.id);
      HeartImpr.getInstance().see(item.name, item.singer,
        doc === undefined ? '' : doc.recallOrigin);
    }
  }

  /**
   * 标记「这些歌真的被用户看到了」→ 进「挑了没听」冷却池
   *
   * 与出歌解耦：出歌只保证本会话不重复，**看到**才算数。
   *   · 探索页翻到某张卡 → markSeen([song])
   *   · 播放列表滑动，露出哪几行 → markSeen(那几行)
   */
  markSeen(items: SongItem[]): void {
    if (items.length === 0) {
      return;
    }
    const keys: string[] = [];
    for (const item of items) {
      keys.push(songKeyOfItem(item));
    }
    HeartSeen.getInstance().add(keys, RecommendSettings.getInstance().getTempExcludeMs());
    hilog.info(0x0001, 'HeartRadio', '看到 %{public}d 首 → 进冷却池（共 %{public}d）',
      keys.length, HeartSeen.getInstance().size());
  }

  /** 快速取批（无 MMR）：启动预热专用，见 HeartEngine.nextBatchFast */
  batchFast(count: number): ExploreCard[] {
    if (!this.ready) {
      return [];
    }
    const seenKeys: string[] = [];
    const picks: HeartPick[] = this.engine.nextBatchFast(count, this.shownIds);
    const out: ExploreCard[] = [];
    for (const pick of picks) {
      if (pick.item === null) {
        continue;
      }
      const song: SongItem | undefined = this.songs.get(pick.item.doc.id);
      if (song === undefined) {
        continue;
      }
      const key: string = songKeyOfItem(song);
      this.shownIds.add(song.id);
      this.shownKeys.add(key);
      seenKeys.push(key);
      out.push(new ExploreCard(song, pick));
    }
    // 预热快取也不进冷却池：这些歌还没被用户看到（见 markSeen）
    return out;
  }

  /**
   * 收藏池：按概率随机抽一首收藏过的歌，插到这一批里
   *
   * 为什么不「每批都加」：收藏过的歌在打分里本来就占优（亲和 + 收藏标记），
   * 每批固定塞进去会让探索页看起来「总是那几首」，探索感消失。
   * 改成一个独立池子 + 概率抽取（默认 20%），想要就能刷到，不想要也不会天天见。
   *
   * 开关：设置 → 心动模式与画像 → 实验功能 →「收藏池随机插入」。
   */
  /**
   * 这首歌是否在「不喜欢的歌曲」名单里
   *
   * 名单来自「设置 → 同步 → 不喜欢的歌曲」（LocalLibrary，洛雪 name@singer 格式）。
   * 匹配全部交给 LocalLibrary.isDisliked()：它已经处理大小写、trim、
   * 「只填歌名」「只填歌手」两种残缺规则。
   */
  private isDislikedSong(song: SongItem): boolean {
    try {
      return LocalLibrary.getInstance().isDisliked(song.name, song.singer);
    } catch (e) {
      return false;
    }
  }

  /** 这首歌是不是收藏过的（按 songKey 比对，和 favoriteKeys 同一口径） */
  private isLikedSong(song: SongItem): boolean {
    return this.favoriteKeys().has(songKeyOfItem(song));
  }

  private maybeMixLiked(cards: ExploreCard[]): ExploreCard[] {
    const settings: RecommendSettings = RecommendSettings.getInstance();
    // 只有 random 模式才抽；off/normal 都不抽
    if (settings.getLikedMode() !== 'random' || cards.length < 3) {
      return cards;
    }
    // 20% 概率：随机数落在前 1/5 才抽
    if (Math.random() > 0.2) {
      return cards;
    }
    const favKeys: Set<string> = this.favoriteKeys();
    if (favKeys.size === 0) {
      return cards;
    }
    // 从收藏里挑一首「这一批还没有的」
    const candidates: SongItem[] = [];
    favKeys.forEach((key: string) => {
      const doc: HeartDoc | undefined = this.docsByKey.get(key);
      if (doc === undefined) {
        return;
      }
      const song: SongItem | undefined = this.songs.get(doc.id);
      if (song === undefined) {
        return;
      }
      for (const card of cards) {
        if (card.item.id === song.id) {
          return;
        }
      }
      candidates.push(song);
    });
    if (candidates.length === 0) {
      return cards;
    }
    const picked: SongItem = candidates[Math.floor(Math.random() * candidates.length)];
    const out: ExploreCard[] = cards.slice();
    // 插在中间偏后：不抢开头，也别总在最后
    const pos: number = Math.min(out.length - 1, Math.floor(out.length * 0.6));
    out.splice(pos, 0, new ExploreCard(picked, new HeartPick()));
    if (out.length > cards.length) {
      out.splice(out.length - 1, 1);
    }
    hilog.info(0x0001, 'HeartRadio', '收藏池抽中 1 首：%{public}s（概率 20%）', picked.name);
    return out;
  }

  /**
   * 把「点过喜欢」的歌均匀打散到这一批里
   *
   * 为什么需要：喜欢过的歌在打分里占优（亲和 + 收藏），很容易连着出现
   * 三四首 —— 用户看到的就是「这一屏全是我收藏过的」，探索感消失。
   *
   * 做法：把喜欢的和其它的分开，然后按 `(i+1)*n/(k+1)` 的位置插进去，
   * 保证任意两首喜欢的歌之间至少隔一首没听过的。喜欢的比其它的还多时
   * 没法完全隔开，改成交替排。
   */
  private spreadLiked(cards: ExploreCard[]): ExploreCard[] {
    if (cards.length < 3) {
      return cards;
    }
    const favKeys: Set<string> = this.favoriteKeys();
    const liked: ExploreCard[] = [];
    const rest: ExploreCard[] = [];
    for (const card of cards) {
      if (favKeys.has(songKeyOfItem(card.item))) {
        liked.push(card);
      } else {
        rest.push(card);
      }
    }
    if (liked.length === 0 || rest.length === 0) {
      return cards;
    }
    const out: ExploreCard[] = [];
    if (liked.length >= rest.length) {
      // 喜欢太多：交替排，先放没听过的（探索优先）
      let i: number = 0;
      let j: number = 0;
      while (i < rest.length || j < liked.length) {
        if (i < rest.length) {
          out.push(rest[i]);
          i += 1;
        }
        if (j < liked.length) {
          out.push(liked[j]);
          j += 1;
        }
      }
      hilog.info(0x0001, 'HeartRadio', '打散喜欢：%{public}d 首收藏 / %{public}d 首新歌（交替排）',
        liked.length, rest.length);
      return out;
    }
    for (const card of rest) {
      out.push(card);
    }
    // 逆序插入，避免前面插入后后面的目标位置偏移
    const gap: number = rest.length + 1;
    for (let k = liked.length - 1; k >= 0; k--) {
      const pos: number = Math.min(out.length - 1,
        Math.round((k + 1) * gap / (liked.length + 1)) + k);
      out.splice(Math.max(0, pos), 0, liked[k]);
    }
    hilog.info(0x0001, 'HeartRadio', '打散喜欢：%{public}d 首收藏均匀插入 %{public}d 首候选中',
      liked.length, rest.length);
    return out;
  }

  batch(count: number): ExploreCard[] {
    const seenKeys: string[] = [];
    if (!this.ready) {
      return [];
    }
    const out: ExploreCard[] = [];
    let dislikedDropped: number = 0;
    let likedDropped: number = 0;
    let rounds: number = 0;
    let artistDropped: number = 0;
    const singerUsed: Map<string, number> = new Map<string, number>();
    const albumUsedMap: Map<string, number> = new Map<string, number>();
    const likedDropPercent: number = RecommendSettings.getInstance().getLikedDropPercent();
    /*
     * 一轮可能出不够：收藏歌按概率筛、不感兴趣名单、已推过（shownIds）都会吃掉配额。
     * 以前只问引擎一次，过滤完只剩 0~7 首，界面上就是「这次没取到候选」。
     * 现在最多补问 3 轮，凑满 count 或引擎说没有了为止。
     */
    while (out.length < count && rounds < 3) {
      rounds += 1;
      const picks: HeartPick[] = this.engine.nextBatch(count - out.length, this.shownIds);
      if (picks.length === 0) {
        break;
      }
      for (let i = 0; i < picks.length; i++) {
        const pick: HeartPick = picks[i];
      if (pick.item === null) {
        continue;
      }
      const song: SongItem | undefined = this.songs.get(pick.item.doc.id);
      if (song === undefined) {
        continue;
      }
      const key: string = songKeyOfItem(song);
      if (this.shownKeys.has(key)) {
        continue;
      }
      /*
       * 收藏歌按模式处理：
       *   off / random —— 先全部滤掉（random 之后由 maybeMixLiked 按 20% 抽一首回来）
       *   normal       —— 不做特殊处理，按打分正常参与
       */
      /*
       * 收藏歌：按设置的概率**随机丢掉**。
       *
       * 收藏歌会通过「收藏歌单」「账号推荐」等渠道混进候选池 —— 用户的意思是：
       * 池子里出现收藏过的歌时，按一个可控概率直接筛掉，而不是由我们主动插一首进来。
       * 概率 100% = 收藏歌完全不参与；0% = 全部保留（相当于正常参与）。
       */
      if (this.isLikedSong(song) && Math.random() * 100 < likedDropPercent) {
        likedDropped += 1;
        // 同上：记进 shown，否则引擎会一直挑同一批被筛掉的收藏歌
        /*
         * 同艺人上限：以歌找歌很容易把同一个人的歌全捞进来，
         * 一屏 20 首里 8 首是同一个歌手 —— 观感像「只推一个人」。这里按批限量。
         */
        if (RecommendSettings.getInstance().isArtistCapEnabled()) {
          const cap: number = RecommendSettings.getInstance().getArtistCapPerBatch();
          const singerKey: string = song.singer.length > 0 ? song.singer : song.name;
          const used: number = singerUsed.get(singerKey) ?? 0;
          if (used >= cap) {
            artistDropped += 1;
            this.shownIds.add(song.id);
            this.shownKeys.add(key);
            continue;
          }
          singerUsed.set(singerKey, used + 1);
        }
        this.shownIds.add(song.id);
        this.shownKeys.add(key);
        continue;
      }
      // 播放列表最后一道关：不喜欢名单里的歌不进队列
      // （池子清洗只在新建池时跑，缓存恢复/增量补池会绕过去，所以这里必须再挡一次）
      if (this.isDislikedSong(song)) {
        dislikedDropped += 1;
        this.shownIds.add(song.id);
        this.shownKeys.add(key);
        continue;
      }
      this.shownIds.add(song.id);
      this.shownKeys.add(key);
      seenKeys.push(key);
        out.push(new ExploreCard(song, pick));
      }
    }
    // 出过的歌进「短冷却」：不是「挑了没听」，只是别再马上重复（时长可配）
    if (RecommendSettings.getInstance().isShownCooldownEnabled() && seenKeys.length > 0) {
      HeartShown.getInstance().add(seenKeys, RecommendSettings.getInstance().getShownCooldownMs());
    }
    /*
     * 这里**不再**把整批歌写进冷却池。
     *
     * 以前的语义是「出过一屏 = 都算挑了没听」——但用户只看到第一张，
     * 剩下 19 首是加载进播放列表、根本没出现在屏幕上，却也被排除 24 小时。
     * 现在改成：真正被看到（探索页翻到 / 播放列表滑到）才算，
     * 见 markSeen()。这里只保留本会话内的去重（shownIds / shownKeys）。
     */
    if (likedDropped > 0) {
      hilog.info(0x0001, 'HeartRadio', '出歌时过滤收藏歌：%{public}d 首（概率 %{public}d%）',
        likedDropped, likedDropPercent);
    }
    if (artistDropped > 0) {
      hilog.info(0x0001, 'HeartRadio', '同艺人/同专辑上限：挡掉 %{public}d 首（每批每人最多 %{public}d 首）',
        artistDropped, RecommendSettings.getInstance().getArtistCapPerBatch());
    }
    if (dislikedDropped > 0) {
      hilog.info(0x0001, 'HeartRadio', '出歌时过滤不喜欢：挡掉 %{public}d 首（本批 %{public}d 首）',
        dislikedDropped, out.length);
    }
    // 不再主动从收藏里插歌：收藏歌只可能来自召回，进来时按上面的概率过滤
    const mixed: ExploreCard[] = out;
    // 收藏过的歌不要挤在一起：均匀打散（开关控制，默认开）
    if (!RecommendSettings.getInstance().isLikedSpread()) {
      return mixed;
    }
    return this.spreadLiked(mixed);
  }

  /**
   * 换一批：再取一屏新歌（**已经出过的不会再出现**）
   *
   * 为什么用户会觉得「总是那几首」：首页那 20 张会一直摆着，只有滑到底才补；
   * 而补的新歌虽然是未展示过的，但如果一直不换屏，看到的永远是同一屏。
   * 这里把「当前这批」直接丢掉、按未展示集合重新取一屏，才叫真的换一批。
   *
   * 池子取空了（不足 count）会自动补一轮候选再取，所以连点也不会空屏。
   */
  /** 池子全量（按建池时的排序）。换新后直接拿它填播放队列。 */
  get allPool(): SongItem[] {
    return this.poolOrder;
  }

  /** 当前池子里有多少首（0 = 还没建过池） */
  get pooled(): number {
    return this.poolSize;
  }

  async reshuffle(count: number): Promise<ExploreCard[]> {
    let cards: ExploreCard[] = this.batch(count);
    if (cards.length >= count) {
      return cards;
    }
    // 池子见底：补一轮再取剩下的一半；补池也失败就返回手上这些
    const fresh: number = await this.refresh();
    if (fresh > 0) {
      cards = cards.concat(this.batch(count - cards.length));
    }
    return cards;
  }

  rerankUpcoming(cards: ExploreCard[]): ExploreCard[] {
    for (const card of cards) {
      this.shownIds.delete(card.item.id);
      this.shownKeys.delete(songKeyOfItem(card.item));
    }
    const ranked = this.batch(cards.length);
    for (const card of cards) {
      const key = songKeyOfItem(card.item);
      if (ranked.length < cards.length && !this.shownKeys.has(key)) {
        ranked.push(card);
        this.shownIds.add(card.item.id);
        this.shownKeys.add(key);
      }
    }
    return ranked;
  }

  /** 这首是否已收藏（按歌名+歌手，不分音源） */
  isLiked(item: SongItem): boolean {
    const key: string = songKeyOfItem(item);
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    for (let i = 0; i < favs.length; i++) {
      if (songKeyOfItem(favs[i]) === key) {
        return true;
      }
    }
    return false;
  }

  /** 喜欢：收藏（已在别的音源收藏过就不重复加）+ 回写正反馈 */
  like(item: SongItem): void {
    const key: string = songKeyOfItem(item);
    if (!this.isLiked(item)) {
      PlaySession.getInstance().addFavorite(item);
    }
    this.likedKeys.add(key);
    this.setSessionSeed(item);
    const doc: HeartDoc | undefined = this.docsByKey.get(key);
    if (doc !== undefined) {
      doc.liked = true;
      this.engine.observe(doc, FB_LIKE, this.fbScale());
    }
  }

  /** 取消喜欢：把同一身份的所有收藏都摘掉 + 扣回画像那一笔 */
  unlike(item: SongItem): void {
    const key: string = songKeyOfItem(item);
    const favs: SongItem[] = PlaySession.getInstance().favorites;
    const ids: string[] = [];
    for (let i = 0; i < favs.length; i++) {
      if (songKeyOfItem(favs[i]) === key) {
        ids.push(favs[i].id);
      }
    }
    for (let i = 0; i < ids.length; i++) {
      PlaySession.getInstance().removeFavorite(ids[i]);
    }
    this.likedKeys.delete(key);
    const doc: HeartDoc | undefined = this.docsByKey.get(key);
    if (doc !== undefined) {
      doc.liked = false;
      this.engine.unlike(doc);
    }
  }

  /**
   * 和真实收藏对账（播放器里收藏/取消收藏都会走到这里）
   *
   * 事实源是 PlaySession 的收藏；这里只同步画像，不改收藏本身。
   */
  syncLikes(): void {
    const favKeys: Set<string> = this.favoriteKeys();
    const removed: string[] = [];
    this.likedKeys.forEach((key: string) => {
      if (!favKeys.has(key)) {
        removed.push(key);
      }
    });
    for (let i = 0; i < removed.length; i++) {
      const key: string = removed[i];
      this.likedKeys.delete(key);
      const doc: HeartDoc | undefined = this.docsByKey.get(key);
      if (doc !== undefined) {
        doc.liked = false;
        this.engine.unlike(doc);
      }
    }
    favKeys.forEach((key: string) => {
      if (this.likedKeys.has(key)) {
        return;
      }
      const doc: HeartDoc | undefined = this.docsByKey.get(key);
      if (doc !== undefined && !doc.liked) {
        doc.liked = true;
        this.likedKeys.add(key);
        this.engine.observe(doc, FB_LIKE, this.fbScale());
      }
    });
  }

  /** 用户点了「不想听」/ 下滑跳过 */
  dislike(id: string): void {
    const doc: HeartDoc | undefined = this.docsById.get(id);
    if (doc !== undefined) {
      this.engine.observe(doc, FB_SKIP, this.fbScale());
    }
  }

  /** 用户真的把这首播了 */
  /**
   * 种子模式下的反馈缩放
   *
   * 以歌找歌是「尝鲜」，不是长期口味：这里的喜欢/完播只该算半个信号，
   * 否则一次「来点电音」就能把画像拽过去。6 小时后自动失效。
   */
  private fbScale(): number {
    if (!this.seedSession || !RecommendSettings.getInstance().isSeedFeedbackDiscount()) {
      return 1;
    }
    if (Date.now() - this.seedSessionAt > 6 * 60 * 60 * 1000) {
      return 1;
    }
    return 0.5;
  }

  played(id: string): void {
    const doc: HeartDoc | undefined = this.docsById.get(id);
    if (doc !== undefined) {
      this.engine.recordStart(doc.id);
      /*
       * 真的开始播了：进入**冷却期**（不是永久排除）。
       * 冷却结束后这首歌会回到候选池，并带一点加权（见 refresh 里的 RETURNING_BOOST）。
       */
      HeartSeen.getInstance().markListened([songKeyOf(doc.name, doc.singer)],
        RecommendSettings.getInstance().getPlayedCooldownMs());
    }
  }

  /** 这首自然播完了（不算跳过，中等正反馈） */
  completed(id: string): void {
    // 完整播完同样算「听过」：进冷却期，回来时小幅加权
    const done: HeartDoc | undefined = this.docsById.get(id);
    if (done !== undefined) {
      HeartSeen.getInstance().markListened([songKeyOf(done.name, done.singer)],
        RecommendSettings.getInstance().getPlayedCooldownMs());
    }
    const doc: HeartDoc | undefined = this.docsById.get(id);
    if (doc !== undefined) {
      this.engine.observe(doc, FB_COMPLETE, this.fbScale());
    }
  }

  /** 清空运行时状态 */
  reset(): void {
    this.engine.reset();
    this.shownIds = new Set<string>();
    this.shownKeys = new Set<string>();
  }
}

/**
 * 全局共享的心动实例
 *
 * 探索页与「设置 - 导入口味」共用同一个实例：画像只有一份，导入完往回走，
 * 探索页下一批立刻按新口味排，不需要重启也不需要跨组件传引用。
 */
let sharedRadio: HeartRadio | null = null;

export function sharedHeartRadio(): HeartRadio {
  if (sharedRadio === null) {
    sharedRadio = new HeartRadio();
  }
  return sharedRadio;
}/**
 * 候选池缓存开关（实验）
 *
 * 关掉之后每次建池都现拉一遍，不读也不写 `heart_cache.ndjson`：
 *   - 好处：池子永远是「这一次召回的结果」，不会把上一次的残留（已拉黑的、
 *     已经听腻的、来源已经下线）带进来；
 *   - 代价：冷启动进探索页要等一轮召回（日志里约 5 秒首批），而且离线时没歌可放。
 *
 * 现在先关掉，验证「池子干净」这件事对推荐质量的影响。
 */
/** 启动预热时填进播放队列的条数（够放半小时，多了启动慢） */
/** 听过的歌冷却结束、回到池子时的加权（刻意很小：只让它稍微靠前，不能盖过相似度） */
const RETURNING_BOOST: number = 0.12;

/** 建池时最多用多少条排除记录（792 条时曾把 1102 首召回砍到只剩 310 首） */
const EXCLUDE_LIMIT: number = 400;

const STARTUP_QUEUE_SIZE: number = 30;

/**
 * 候选池缓存开关
 *
 * 打开（当前）：建池结果写 `heart_cache.ndjson`，下次启动/进探索页直接从文件恢复，
 * 不联网。用户手动「换新」时才重新召回并覆盖文件。
 * 关掉：每次进探索页都要重新拉一轮网络（5 秒左右）。
 */
const USE_POOL_CACHE: boolean = true;

/** AI 词复用时长：半天。画像变化没那么快，模型也别频繁跑 */
const AI_WORDS_TTL_MS: number = 6 * 60 * 60 * 1000;



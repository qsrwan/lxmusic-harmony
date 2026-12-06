/**
 * 口味体检
 *
 * 回答一个问题：「我的推荐是不是越推越窄了？」
 *
 * 做法：把「最近听歌」和「全部历史」的标签分布、艺人集中度都算出来，
 * 给出健康度判断（Top1 占比 / 种类数 / 艺人集中度）。
 *
 * 为什么需要它：口味固化是渐进的，用户自己感觉不到 —— 只有把数字摆出来才看得出
 * 「最近 100 首里 60% 都是古风」这种漂移。
 */
import { ListenLog, ListenSong } from '../core/history/ListenLog';
import { TagStore } from '../core/tag/TagStore';
import { RecommendSettings } from '../core/settings/RecommendSettings';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HintText } from '../ui/SettingWidgets';

class WordCount {
  word: string = '';
  count: number = 0;
  pct: number = 0;

  constructor(word: string, count: number, pct: number) {
    this.word = word;
    this.count = count;
    this.pct = pct;
  }
}

@Component
export struct TasteCheckupView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink('recommend_kw_window') kwWindow: number = 300;

  /** 最近 N 首 */
  @State recentStyles: WordCount[] = [];
  @State recentMoods: WordCount[] = [];
  @State recentTotal: number = 0;
  /** 全部历史 */
  @State longStyles: WordCount[] = [];
  @State longMoods: WordCount[] = [];
  @State longTotal: number = 0;
  /** 艺人 */
  @State topArtists: WordCount[] = [];
  @State artistTotal: number = 0;
  @State artistKinds: number = 0;
  /** 结论 */
  @State verdict: string = '';
  @State verdictLevel: number = 0;   // 0 健康 / 1 警戒 / 2 危险

  aboutToAppear(): void {
    this.compute();
  }

  /** 统计一组歌的标签 */
  private countTags(songs: ListenSong[]): Map<string, Map<string, number>> {
    const out: Map<string, Map<string, number>> = new Map<string, Map<string, number>>();
    const store: TagStore = TagStore.getInstance();
    for (const song of songs) {
      const tags: string[] = store.getLoose(song.name, song.singer);
      for (const tag of tags) {
        const cut: number = tag.indexOf(':');
        const dim: string = cut > 0 ? tag.substring(0, cut) : '';
        const word: string = cut > 0 ? tag.substring(cut + 1) : tag;
        if (dim !== '风格' && dim !== '情绪') {
          continue;
        }
        let words: Map<string, number> | undefined = out.get(dim);
        if (words === undefined) {
          words = new Map<string, number>();
          out.set(dim, words);
        }
        words.set(word, (words.get(word) ?? 0) + 1);
      }
    }
    return out;
  }

  private toList(words: Map<string, number> | undefined, limit: number): WordCount[] {
    if (words === undefined) {
      return [];
    }
    const list: string[] = [];
    let total: number = 0;
    words.forEach((n: number, w: string) => {
      total += n;
      list.push(w);
    });
    list.sort((a: string, b: string) => (words.get(b) ?? 0) - (words.get(a) ?? 0));
    const out: WordCount[] = [];
    for (const w of list.slice(0, limit)) {
      const n: number = words.get(w) ?? 0;
      out.push(new WordCount(w, n, total > 0 ? n * 100 / total : 0));
    }
    return out;
  }

  private compute(): void {
    const window: number = this.kwWindow > 0 ? this.kwWindow : 300;
    const recent: ListenSong[] = ListenLog.getInstance().recentSongs(window);
    const all: ListenSong[] = ListenLog.getInstance().recentSongs(2000);
    this.recentTotal = recent.length;
    this.longTotal = all.length;

    const rTags: Map<string, Map<string, number>> = this.countTags(recent);
    this.recentStyles = this.toList(rTags.get('风格'), 5);
    this.recentMoods = this.toList(rTags.get('情绪'), 5);

    const lTags: Map<string, Map<string, number>> = this.countTags(all);
    this.longStyles = this.toList(lTags.get('风格'), 5);
    this.longMoods = this.toList(lTags.get('情绪'), 5);

    // 艺人集中度（最近这批）
    const artistCounter: Map<string, number> = new Map<string, number>();
    for (const song of recent) {
      const key: string = song.singer.trim();
      if (key.length === 0) {
        continue;
      }
      artistCounter.set(key, (artistCounter.get(key) ?? 0) + 1);
    }
    this.artistKinds = artistCounter.size;
    this.topArtists = this.toList(artistCounter, 5);
    this.artistTotal = recent.length;

    // 结论
    const top: number = this.recentStyles.length > 0 ? this.recentStyles[0].pct : 0;
    const kinds: number = this.recentStyles.length;
    const artistTop: number = this.topArtists.length > 0 ? this.topArtists[0].pct : 0;
    if (top > 50 || artistTop > 15) {
      this.verdictLevel = 2;
      this.verdict = `口味偏得比较厉害：最近 ${window} 首里「${this.recentStyles.length > 0 ? this.recentStyles[0].word : '—'}」占 ${top.toFixed(0)}%`
        + `，单个艺人占 ${artistTop.toFixed(0)}%。建议换几首别的风格的种子，或把「收藏筛掉概率」调低一点。`;
    } else if (top > 35 || artistTop > 5) {
      this.verdictLevel = 1;
      this.verdict = `开始集中：Top1 风格占 ${top.toFixed(0)}%、Top1 艺人占 ${artistTop.toFixed(0)}%。`
        + `还能接受，但注意别再连续只用同一类种子。`;
    } else {
      this.verdictLevel = 0;
      this.verdict = `口味挺分散：Top1 风格 ${top.toFixed(0)}%、Top1 艺人 ${artistTop.toFixed(0)}%，`
        + `风格 ${kinds} 种。保持这个节奏就好。`;
    }
  }

  @Builder
  bar(item: WordCount, color: ResourceColor) {
    Row({ space: 8 }) {
      Text(item.word)
        .fontSize(12.5)
        .fontColor(C_TEXT)
        .width(72)
        .textAlign(TextAlign.Start)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Stack({ alignContent: Alignment.Start }) {
        Row()
          .width('100%')
          .height(8)
          .borderRadius(4)
          .backgroundColor(C_BG)
        Row()
          .width(`${Math.max(2, Math.min(100, item.pct))}%`)
          .height(8)
          .borderRadius(4)
          .backgroundColor(color)
      }
      .layoutWeight(1)
      .height(8)
      Text(`${item.pct.toFixed(0)}%`)
        .fontSize(11.5)
        .fontColor(C_TEXT_WEAK)
        .width(38)
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .padding({ top: 3, bottom: 3 })
  }

  @Builder
  section(title: string, list: WordCount[], color: ResourceColor, empty: string) {
    Column({ space: 4 }) {
      Text(title)
        .fontSize(13)
        .fontColor(C_TEXT_WEAK)
        .width('100%')
        .textAlign(TextAlign.Start)
      if (list.length === 0) {
        Text(empty)
          .fontSize(12.5)
          .fontColor(C_TEXT_WEAK)
          .width('100%')
          .textAlign(TextAlign.Start)
      } else {
        ForEach(list, (item: WordCount) => {
          this.bar(item, color)
        }, (item: WordCount) => title + '_' + item.word + '_' + item.pct.toFixed(0))
      }
    }
    .width('100%')
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column().height(this.topInset + 6).width('100%')

        // 结论
        Column({ space: 8 }) {
          Text('口味体检')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text(this.verdict)
            .fontSize(13)
            .fontColor(this.verdictLevel === 2 ? C_RED : C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
            .lineHeight(19)
          Text(`最近 ${this.recentTotal} 首 / 全部 ${this.longTotal} 首（按标签库统计）`)
            .fontSize(11.5)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // 最近
        Column({ space: 8 }) {
          this.section(`最近 ${this.kwWindow} 首 · 风格`, this.recentStyles, C_RED, '这批歌还没有风格标签')
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          this.section(`最近 ${this.kwWindow} 首 · 情绪`, this.recentMoods, '#4C8DFF', '这批歌还没有情绪标签')
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // 长期
        Column({ space: 8 }) {
          this.section('全部历史 · 风格', this.longStyles, '#8A8A8E', '还没有可统计的历史')
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          this.section('全部历史 · 情绪', this.longMoods, '#8A8A8E', '还没有可统计的历史')
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // 艺人
        Column({ space: 8 }) {
          this.section(`最近 ${this.kwWindow} 首 · 艺人`, this.topArtists, '#FF9F0A', '这批歌还没有艺人信息')
          Text(`共 ${this.artistKinds} 位艺人`)
            .fontSize(11.5)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
          HintText({
            text: '判断标准：风格 Top1 < 35% 健康、35~50% 警戒、> 50% 偏窄；'
              + '单个艺人 > 15% 说明最近在反复听同一个人。\\n'
              + '数据来自本机听歌记录 + 标签库，不联网。',
          })
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        Column().height(this.bottomInset + 20).width('100%')
      }
      .width('100%')
      .padding({ left: 12, right: 12, top: 8 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
    .backgroundColor(C_BG)
  }
}

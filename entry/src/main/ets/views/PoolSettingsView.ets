/**
 * 候选池设置（下级页）
 *
 * 从「心动模式与画像」页点「候选池 ›」进来。
 * 这里放的是「池子怎么来的、多大的、推过的歌多久回来」这类参数：
 *   - 候选池大小
 *   - 挑了没听 / 听过 的冷却时长
 *   - 原唱优先
 *   - 收藏的歌均匀打散 / 收藏池随机插入
 *   - 手动卸载 / 重新加载
 *
 * 单独一页的理由：这些都属于「调参」，平时不需要看；和总开关、画像入口挤在一屏会让人找不到重点。
 */
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { HintText, ToggleSetting } from '../ui/SettingWidgets';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HEART_POOL_MAX, HEART_POOL_MIN, HEART_POOL_STEP, K_HEART_POOL_LIMIT,
  K_LIKED_POOL, K_LIKED_SPREAD, K_PLAYED_COOLDOWN_HOURS, K_PREFER_ORIGINAL,
  K_TEMP_EXCLUDE_HOURS, TEMP_EXCLUDE_CHOICES, RecommendSettings } from '../core/settings/RecommendSettings';
import { sharedHeartRadio } from '../core/heart/HeartRadio';

@Component
export struct PoolSettingsView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  @StorageLink(K_HEART_POOL_LIMIT) poolLimit: number = 3000;
  @StorageLink(K_TEMP_EXCLUDE_HOURS) tempExcludeHours: number = 24;
  @StorageLink(K_PLAYED_COOLDOWN_HOURS) playedCooldownHours: number = 24;
  @StorageLink(K_PREFER_ORIGINAL) preferOriginal: boolean = true;
  @StorageLink(K_LIKED_SPREAD) likedSpread: boolean = true;
  @StorageLink(K_LIKED_POOL) likedPool: boolean = false;
  /** 收藏歌模式：off / random / normal */
  @StorageLink('recommend_liked_drop') likedDropPercent: number = 100;
  /** 手动输入框的文字（与滑块双向同步） */
  @State likedDropText: string = '100';
  @StorageLink('recommend_collected_channel') collectedChannel: boolean = false;
  /** 重新加载时是否重算关键词 */
  @StorageLink('recommend_kw_refresh_reload') kwRefreshOnReload: boolean = true;
  /** 出过但没看到的短冷却 */
  @StorageLink('recommend_shown_cooldown') shownCooldown: boolean = true;
  @StorageLink('recommend_shown_minutes') shownMinutes: number = 120;
  @StorageLink('recommend_taste_checkup') tasteCheckup: boolean = true;
  @StorageLink('recommend_seed_radio') seedRadio: boolean = true;
  /** 种子模式：单曲/歌手通道 */
  @StorageLink('recommend_seed_channels') seedChannels: boolean = true;
  /** 种子模式：歌单搜索通道 */
  @StorageLink('recommend_seed_playlists') seedPlaylists: boolean = true;
  @StorageLink('recommend_artist_cap') artistCap: boolean = true;
  @StorageLink('recommend_artist_cap_n') artistCapN: number = 2;
  @StorageLink('recommend_seed_share') seedShare: boolean = true;
  @StorageLink('recommend_seed_share_pct') seedSharePct: number = 40;
  @StorageLink('recommend_seed_fb') seedFb: boolean = true;

  @State busy: boolean = false;
  @State message: string = '';

  private minutesLabel(min: number): string {
    if (min < 60) {
      return `${min} 分钟`;
    }
    const h: number = Math.floor(min / 60);
    return `${h} 小时`;
  }

  private hoursLabel(hours: number): string {
    if (hours < 24) {
      return `${hours} 小时`;
    }
    const days: number = Math.floor(hours / 24);
    return `${days} 天`;
  }





  aboutToAppear(): void {
    this.likedDropText = String(this.likedDropPercent);
  }

  private async reloadPool(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.message = '正在重建候选池…';
    try {
      await sharedHeartRadio().reloadPool();
      this.message = '候选池已重建';
    } catch (e) {
      this.message = '重建失败：' + String(e);
    } finally {
      this.busy = false;
    }
  }

  @Builder
  chip(text: string, active: boolean, onTap: () => void) {
    Text(text)
      .fontSize(13)
      .fontColor(active ? Color.White : C_TEXT)
      .backgroundColor(active ? C_RED : C_BG)
      .borderRadius(14)
      .padding({ left: 12, right: 12, top: 6, bottom: 6 })
      .onClick(() => {
        onTap();
      })
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column().height(this.topInset + 6).width('100%')

        // ---- 候选池大小 ----
        Column({ space: 8 }) {
          Row({ space: 10 }) {
            Text('候选池大小')
              .fontSize(15)
              .fontColor(C_TEXT)
              .layoutWeight(1)
              .textAlign(TextAlign.Start)
            Button('−')
              .width(36)
              .height(32)
              .fontSize(18)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(8)
              .enabled(this.poolLimit > HEART_POOL_MIN)
              .onClick(() => {
                this.poolLimit = RecommendSettings.clampPool(this.poolLimit - HEART_POOL_STEP);
                RecommendSettings.getInstance().setPoolLimit(this.poolLimit);
              })
            Text(this.poolLimit + ' 首')
              .fontSize(14)
              .fontColor(C_TEXT)
              .width(78)
              .textAlign(TextAlign.Center)
            Button('+')
              .width(36)
              .height(32)
              .fontSize(18)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(8)
              .enabled(this.poolLimit < HEART_POOL_MAX)
              .onClick(() => {
                this.poolLimit = RecommendSettings.clampPool(this.poolLimit + HEART_POOL_STEP);
                RecommendSettings.getInstance().setPoolLimit(this.poolLimit);
              })
          }
          .width('100%')
          .height(44)
          HintText({
            text: '候选池越大召回越宽（长尾越多），但首次建池更慢、内存占用更高。'
              + '默认 3000 首，范围 ' + HEART_POOL_MIN + '~' + HEART_POOL_MAX
              + '，按 ' + HEART_POOL_STEP + ' 一档。下一次建池生效。',
          })
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 冷却时长 ----
        Column({ space: 8 }) {
          Text('「挑了没听」多久不再出现')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Row({ space: 8 }) {
            ForEach(TEMP_EXCLUDE_CHOICES, (hours: number) => {
              this.chip(this.hoursLabel(hours), this.tempExcludeHours === hours, () => {
                this.tempExcludeHours = hours;
                RecommendSettings.getInstance().setTempExcludeHours(hours);
              })
            }, (hours: number) => 'temph_' + hours + '_' + this.tempExcludeHours)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          HintText({
            text: '一次挑出一屏歌：**没听**的进临时排除池，这段时间内不再出现；'
              + '**听了**的升级成长期排除；点了**喜欢**的会从排除池里拿出来，之后还能再被推荐。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          Text('听过的歌多久再出现')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Row({ space: 8 }) {
            ForEach(TEMP_EXCLUDE_CHOICES, (hours: number) => {
              this.chip(this.hoursLabel(hours), this.playedCooldownHours === hours, () => {
                this.playedCooldownHours = hours;
                RecommendSettings.getInstance().setPlayedCooldownHours(hours);
              })
            }, (hours: number) => 'playedh_' + hours + '_' + this.playedCooldownHours)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          HintText({
            text: '听过的歌**不是永久排除**：冷却期内不再出现，冷却结束会回到候选池，'
              + '并带一点点加权（+0.12）——只让它稍微靠前，不会反复推同一批。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          ToggleSetting({
            label: '出过但没看到的歌：短冷却',
            value: this.shownCooldown,
            onPick: (next: boolean) => {
              this.shownCooldown = next;
              RecommendSettings.getInstance().setShownCooldownEnabled(next);
            },
          })
          Row({ space: 8 }) {
            ForEach([30, 60, 120, 360, 1440], (min: number) => {
              this.chip(this.minutesLabel(min), this.shownMinutes === min, () => {
                this.shownMinutes = min;
                RecommendSettings.getInstance().setShownCooldownMinutes(min);
              })
            }, (min: number) => 'sm_' + min + '_' + this.shownMinutes)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          HintText({
            text: '只有**真的看到**（探索页翻到 / 播放列表滑到）才算「挑了没听」，按上面那个小时数冷却。\n'
              + '这条管的是另一类：歌已经出进播放列表、但你根本没看到 —— 不该按 24 小时算，'
              + '可也不该立刻又冒出来。\n'
              + '默认 2 小时；关掉就是「出过也算，完全不去重」。',
          })
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 原唱 / 收藏 ----
        Column({ space: 8 }) {
          ToggleSetting({
            label: '原唱优先（实验）',
            value: this.preferOriginal,
            onPick: (next: boolean) => {
              this.preferOriginal = next;
              RecommendSettings.getInstance().setPreferOriginal(next);
            },
          })
          HintText({
            text: '开启后：同名歌曲优先保留原唱，翻唱 / Live / 伴奏 / 片段在推荐里降权；'
              + '关掉则所有版本平等竞争。改动在下一次刷新候选池时生效。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          ToggleSetting({
            label: '收藏的歌均匀打散',
            value: this.likedSpread,
            onPick: (next: boolean) => {
              this.likedSpread = next;
              RecommendSettings.getInstance().setLikedSpread(next);
            },
          })
          HintText({
            text: '开：收藏过的歌在这一批里均匀隔开，不会连着出现三四首。\n'
              + '关：按打分正常排（亲和 + 收藏标记会让收藏的歌占优，可能挤在一起）。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          Text('收藏过的歌怎么处理')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text(`候选池里出现收藏过的歌时，按 ${this.likedDropPercent}% 的概率直接筛掉`)
            .fontSize(12.5)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
          Row({ space: 10 }) {
            Slider({
              value: this.likedDropPercent,
              min: 0,
              max: 100,
              step: 5,
              style: SliderStyle.OutSet,
            })
              .layoutWeight(1)
              .selectedColor(C_RED)
              .blockColor(C_RED)
              .onChange((value: number) => {
                const v: number = Math.round(value);
                if (v === this.likedDropPercent) {
                  return;
                }
                this.likedDropPercent = v;
                this.likedDropText = String(v);
                RecommendSettings.getInstance().setLikedDropPercent(v);
              })
            Text(`${this.likedDropPercent}%`)
              .fontSize(14)
              .fontColor(C_TEXT)
              .width(48)
              .textAlign(TextAlign.End)
          }
          .width('100%')

          // 手动输入：拖不准的时候直接填数字
          Row({ space: 8 }) {
            Text('直接填')
              .fontSize(12.5)
              .fontColor(C_TEXT_WEAK)
            TextInput({ text: this.likedDropText, placeholder: '0 ~ 100' })
              .type(InputType.Number)
              .width(90)
              .height(34)
              .fontSize(13)
              .backgroundColor(C_BG)
              .borderRadius(8)
              .onChange((value: string) => {
                this.likedDropText = value;
                const n: number = Number(value);
                if (value.length > 0 && !isNaN(n) && n >= 0 && n <= 100) {
                  this.likedDropPercent = Math.round(n);
                  RecommendSettings.getInstance().setLikedDropPercent(Math.round(n));
                }
              })
            Text('%')
              .fontSize(12.5)
              .fontColor(C_TEXT_WEAK)
            Blank()
          }
          .width('100%')

          HintText({
            text: '收藏歌可能通过「账号推荐」等渠道混进候选池 —— 这里控制的是**筛掉多少**。\n'
              + '100%：收藏过的歌完全不参与（推荐全是没收藏过的）；\n'
              + '50%：一半筛掉、一半按正常打分参与；\n'
              + '0%：全都保留（收藏标记会让它们更容易出现，可能挤在一起）。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          ToggleSetting({
            label: '收藏的在线歌单参与召回',
            value: this.collectedChannel,
            onPick: (next: boolean) => {
              this.collectedChannel = next;
              RecommendSettings.getInstance().setCollectedChannel(next);
            },
          })
          HintText({
            text: '关（默认）：不把「你收藏过的歌单」直接灌进候选池 —— 收藏过的歌不该因为来自收藏歌单就占位置。\n'
              + '开：收藏歌单里的歌也会被召回（老版本行为）。',
          })
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 维护 ----
        Column({ space: 10 }) {
          Text('维护')
            .fontSize(13)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
          Row({ space: 10 }) {
            Button(this.busy ? '处理中…' : '卸载候选池')
              .layoutWeight(1)
              .height(40)
              .fontSize(14)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(10)
              .enabled(!this.busy)
              .onClick(() => {
                sharedHeartRadio().unloadPool();
                this.message = '候选池已卸载（画像保留）。点「重新加载」可立即重建。';
              })
            Button('重新加载')
              .layoutWeight(1)
              .height(40)
              .fontSize(14)
              .fontColor(Color.White)
              .backgroundColor(C_RED)
              .borderRadius(10)
              .enabled(!this.busy)
              .onClick(() => {
                void this.reloadPool();
              })
          }
          .width('100%')
          if (this.message.length > 0) {
            Text(this.message)
              .fontSize(12)
              .fontColor(C_TEXT)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          HintText({
            text: '「卸载」只清候选歌单，不动口味画像；「重新加载」重新从榜单 / 歌单 / 账号推荐召回一批。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          ToggleSetting({
            label: '重新加载时重算召回关键词',
            value: this.kwRefreshOnReload,
            onPick: (next: boolean) => {
              this.kwRefreshOnReload = next;
              RecommendSettings.getInstance().setKwRefreshOnReload(next);
            },
          })
          HintText({
            text: '开（默认）：点「重新加载」会丢掉关键词缓存，下一轮按当前画像重新问一次云端 ——'
              + '毕竟这是藏在候选池里的深层操作，点了就是想换一批。约 500 tokens / 次。\n'
              + '关：沿用 6 小时内的关键词缓存（和「换新」一样的行为，更省）。\n\n'
              + '注意：「换新」不会清关键词缓存（只有缓存过期才重算）；想立刻换词用这里或'
              + '「画像 » 建立 / 调整画像 » 不导入，用现有画像重算」。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          ToggleSetting({
            label: '探索页显示「相似」（以歌找歌）',
            value: this.seedRadio,
            onPick: (next: boolean) => {
              this.seedRadio = next;
              RecommendSettings.getInstance().setSeedRadioEnabled(next);
            },
          })
          HintText({
            text: '开（默认）：探索页右上多一颗「相似」—— 以当前这一首为种子重建候选池：'
              + '同歌手 + 同风格/情绪关键词 + 池子里标签相近的歌。\n'
              + '关：只保留「换新」「换一批」。',
          })
          ToggleSetting({
            label: '找歌方式：单曲 / 歌手',
            value: this.seedChannels,
            onPick: (next: boolean) => {
              this.seedChannels = next;
              RecommendSettings.getInstance().setSeedUseChannels(next);
            },
          })
          HintText({
            text: '开（默认）：按「同歌手作品 + 种子的风格/情绪关键词」直接搜单曲。\n'
              + '· 同歌手：把这个人的歌全捞一遍（网易最多 50 首、酷我 30 首）；\n'
              + '· 关键词：用种子标签里的风格/情绪词搜单曲，补同气质但不同人的歌。\n'
              + '优点：不受歌单收录范围限制，小众歌手的歌也能挖到；缺点是可能带进翻唱/DJ 版。',
          })
          ToggleSetting({
            label: '找歌方式：关键词歌单（原歌单模式）',
            value: this.seedPlaylists,
            onPick: (next: boolean) => {
              this.seedPlaylists = next;
              RecommendSettings.getInstance().setSeedUsePlaylists(next);
            },
          })
          HintText({
            text: '开（默认）：用同样的关键词去搜「歌单」，再展开歌单里的曲目。\n'
              + '优点：跨歌手多、同气质集中（别人已经按风格挑过一遍）；\n'
              + '缺点：只覆盖被歌单收录的歌，长尾和小众歌手容易漏。\n\n'
              + '两个都开（默认）：两条路一起召回，候选最宽（实测一首种子约 200~400 首）。\n'
              + '只开单曲/歌手：更贴「这个人 / 这类气质」。\n'
              + '只开歌单：回到原来的歌单聚合思路。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          ToggleSetting({
            label: '同艺人限量（防一屏同一个人）',
            value: this.artistCap,
            onPick: (next: boolean) => {
              this.artistCap = next;
              RecommendSettings.getInstance().setArtistCapEnabled(next);
            },
          })
          Row({ space: 8 }) {
            ForEach([1, 2, 3], (n: number) => {
              Text(`每批 ${n} 首`)
                .fontSize(12.5)
                .fontColor(this.artistCapN === n ? Color.White : C_TEXT)
                .backgroundColor(this.artistCapN === n ? C_RED : C_BG)
                .borderRadius(14)
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .onClick(() => {
                  this.artistCapN = n;
                  RecommendSettings.getInstance().setArtistCapPerBatch(n);
                })
            }, (n: number) => 'ac_' + n + '_' + this.artistCapN)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          HintText({
            text: '开（默认）：一批 20 首里，同一位歌手最多 2 首。\n'
              + '以歌找歌很容易把一个人的歌全捞进来（实测同歌手能占 25%），不限量一屏会像「只推一个人」。',
          })
          ToggleSetting({
            label: '种子召回占比上限',
            value: this.seedShare,
            onPick: (next: boolean) => {
              this.seedShare = next;
              RecommendSettings.getInstance().setSeedShareEnabled(next);
            },
          })
          Row({ space: 8 }) {
            ForEach([30, 40, 50], (p: number) => {
              Text(`${p}%`)
                .fontSize(12.5)
                .fontColor(this.seedSharePct === p ? Color.White : C_TEXT)
                .backgroundColor(this.seedSharePct === p ? C_RED : C_BG)
                .borderRadius(14)
                .padding({ left: 12, right: 12, top: 6, bottom: 6 })
                .onClick(() => {
                  this.seedSharePct = p;
                  RecommendSettings.getInstance().setSeedSharePercent(p);
                })
            }, (p: number) => 'ss_' + p + '_' + this.seedSharePct)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          HintText({
            text: '开（默认 40%）：以歌找歌时，种子方向最多占池子 40%，剩下从**上一版池子**随机补。\n'
              + '不设上限的话，整池都来自「这一首歌的气质」，连着用几周口味会越来越窄。',
          })
          ToggleSetting({
            label: '种子模式的反馈打折',
            value: this.seedFb,
            onPick: (next: boolean) => {
              this.seedFb = next;
              RecommendSettings.getInstance().setSeedFeedbackDiscount(next);
            },
          })
          HintText({
            text: '开（默认）：在「以歌找歌」建的池子里产生的喜欢/完播，画像权重 ×0.5（6 小时内有效）。\n'
              + '理由：这是尝鲜，不是长期口味 —— 不折扣的话，一次「来点电音」就能把画像拽过去。',
          })
          Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25)
          ToggleSetting({
            label: '显示「口味体检」入口',
            value: this.tasteCheckup,
            onPick: (next: boolean) => {
              this.tasteCheckup = next;
              RecommendSettings.getInstance().setTasteCheckupEnabled(next);
            },
          })
          HintText({
            text: '开（默认）：在「心动模式与画像 → 帮助」里多一个「口味体检」——'
              + '看最近听歌的风格/情绪分布、艺人集中度，判断口味是不是越推越窄。',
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

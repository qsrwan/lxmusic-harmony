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

  @State busy: boolean = false;
  @State message: string = '';

  private hoursLabel(hours: number): string {
    if (hours < 24) {
      return `${hours} 小时`;
    }
    const days: number = Math.floor(hours / 24);
    return `${days} 天`;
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
            }, (hours: number) => 'temph_' + hours)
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
            }, (hours: number) => 'playedh_' + hours)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          HintText({
            text: '听过的歌**不是永久排除**：冷却期内不再出现，冷却结束会回到候选池，'
              + '并带一点点加权（+0.12）——只让它稍微靠前，不会反复推同一批。',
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
          ToggleSetting({
            label: '收藏池随机插入（约 20% 概率）',
            value: this.likedPool,
            onPick: (next: boolean) => {
              this.likedPool = next;
              RecommendSettings.getInstance().setLikedPool(next);
            },
          })
          HintText({
            text: '开：每批有 20% 概率从收藏里随机抽一首插进来 —— 不是每批都加。\n'
              + '关：收藏的歌只按正常召回进候选池。',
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

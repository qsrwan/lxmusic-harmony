/**
 * 云端请求记录页
 *
 * 打开就能看到「什么时候、谁、为什么」调了云端 —— 不用连电脑翻日志。
 * 每行一条：时间 / 来源 / 原因 / prompt → 回答 / 耗时 / 成败。
 */
import { CloudEntry, CloudLog } from '../core/ai/CloudLog';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';
import { HintText } from '../ui/SettingWidgets';

@Component
export struct CloudLogView {
  /** 壳层给的跳转回调 */
  onNavigate: (action: string) => void = () => {};

  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;

  @State entries: CloudEntry[] = [];
  @State todayCount: number = 0;

  aboutToAppear(): void {
    this.refresh();
  }

  private refresh(): void {
    this.entries = CloudLog.getInstance().list();
    this.todayCount = CloudLog.getInstance().countToday();
  }

  private timeOf(at: number): string {
    const d: Date = new Date(at);
    const pad = (n: number): string => n < 10 ? '0' + n : '' + n;
    return `${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column().height(this.topInset + 6).width('100%')

        // ---- 概览 ----
        Column({ space: 6 }) {
          Row() {
            Text('云端请求记录')
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .fontColor(C_TEXT)
            Blank()
            Text(`今天 ${this.todayCount} 次`)
              .fontSize(12.5)
              .fontColor(this.todayCount > 0 ? C_RED : C_TEXT_WEAK)
          }
          .width('100%')
          Text(`共记录 ${this.entries.length} 条（最多留 200 条，超出丢最旧）`)
            .fontSize(12)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
          HintText({
            text: '每条都写清楚「为什么发」：打标会写池子多少首、缺标签多少首；'
              + '关键词会写是首次生成还是缓存过期；画像重算会写听够多少首或到期。\n'
              + '如果出现你没预期的请求，看这行的原因就能定位。\n'
              + '点任意一条可以进去看完整的请求内容与返回内容。',
          })
          if (this.entries.length > 0) {
            Button('清空记录')
              .height(34)
              .fontSize(12.5)
              .fontColor(C_TEXT)
              .backgroundColor(C_BG)
              .borderRadius(9)
              .onClick(() => {
                CloudLog.getInstance().clear();
                this.refresh();
              })
          }
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 列表 ----
        if (this.entries.length === 0) {
          Text('还没有云端请求记录')
            .fontSize(13)
            .fontColor(C_TEXT_WEAK)
            .width(cardWidthOf(this.windowWidth))
            .textAlign(TextAlign.Center)
            .padding({ top: 24, bottom: 24 })
        } else {
          Column({ space: 0 }) {
            ForEach(this.entries, (entry: CloudEntry, index: number) => {
              Column({ space: 4 }) {
                Row({ space: 6 }) {
                  Text(entry.source)
                    .fontSize(12)
                    .fontColor(entry.ok ? C_TEXT : C_RED)
                    .backgroundColor(C_BG)
                    .borderRadius(6)
                    .padding({ left: 6, right: 6, top: 1, bottom: 1 })
                  Text(this.timeOf(entry.at))
                    .fontSize(11.5)
                    .fontColor(C_TEXT_WEAK)
                  Blank()
                  Text(`${entry.ms}ms`)
                    .fontSize(11.5)
                    .fontColor(C_TEXT_WEAK)
                }
                .width('100%')
                Text(entry.reason.length > 0 ? entry.reason : '（未写原因）')
                  .fontSize(13)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                Text(`prompt ${entry.promptChars} 字 → 回答 ${entry.answerChars} 字`
                  + (entry.error.length > 0 ? `｜失败：${entry.error}` : ''))
                  .fontSize(11.5)
                  .fontColor(entry.error.length > 0 ? C_RED : C_TEXT_WEAK)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }
              .width('100%')
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
              .onClick(() => {
                AppStorage.setOrCreate('cloud_log_index', index);
                this.onNavigate('cloud_log_detail');
              })
              if (index < this.entries.length - 1) {
                Divider().strokeWidth(0.6).color(C_TEXT_WEAK).opacity(0.25).margin({ left: 16, right: 16 })
              }
            }, (entry: CloudEntry) => `${entry.at}_${entry.source}`)
          }
          .width(cardWidthOf(this.windowWidth))
          .borderRadius(R_CARD)
          .backgroundColor(C_CARD)
        }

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

/**
 * 云端请求详情
 *
 * 从列表点进来，看这一次请求到底「问了什么、答了什么」。
 * 正文只在记录里留前 3000 字（够看清结构，又不至于把记录文件撑爆）。
 */
import { CloudEntry, CloudLog } from '../core/ai/CloudLog';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';

@Component
export struct CloudLogDetailView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;
  /** 记录索引（列表里点的第几条，0 = 最新） */
  @StorageLink('cloud_log_index') index: number = 0;

  @State entry: CloudEntry = new CloudEntry();

  aboutToAppear(): void {
    const list: CloudEntry[] = CloudLog.getInstance().list();
    if (this.index >= 0 && this.index < list.length) {
      this.entry = list[this.index];
    }
  }

  private timeOf(at: number): string {
    const d: Date = new Date(at);
    const pad = (n: number): string => n < 10 ? '0' + n : '' + n;
    return `${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
  }

  @Builder
  bodyBlock(title: string, text: string) {
    Column({ space: 6 }) {
      Text(title)
        .fontSize(13)
        .fontColor(C_TEXT_WEAK)
        .width('100%')
        .textAlign(TextAlign.Start)
      Text(text.length > 0 ? text : '（空）')
        .fontSize(12.5)
        .fontColor(C_TEXT)
        .width('100%')
        .textAlign(TextAlign.Start)
        .copyOption(CopyOptions.LocalDevice)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 12, bottom: 12 })
    .borderRadius(R_CARD)
    .backgroundColor(C_CARD)
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        Column().height(this.topInset + 6).width('100%')

        // ---- 概要 ----
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Text(this.entry.source.length > 0 ? this.entry.source : '（未标注）')
              .fontSize(12)
              .fontColor(Color.White)
              .backgroundColor(this.entry.ok ? C_RED : '#8A8A8E')
              .borderRadius(6)
              .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            Text(this.timeOf(this.entry.at))
              .fontSize(12)
              .fontColor(C_TEXT_WEAK)
            Blank()
            Text(`${this.entry.ms}ms`)
              .fontSize(12)
              .fontColor(C_TEXT_WEAK)
          }
          .width('100%')
          Text(this.entry.reason.length > 0 ? this.entry.reason : '（未写原因）')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text(`模型 ${this.entry.model}　｜　prompt ${this.entry.promptChars} 字 → 回答 ${this.entry.answerChars} 字`)
            .fontSize(12)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
          if (this.entry.error.length > 0) {
            Text(`失败：${this.entry.error}`)
              .fontSize(12)
              .fontColor(C_RED)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- 请求 + 回答：一次看完，不分页 ----
        this.bodyBlock('请求（prompt）', this.entry.promptText)
        Column({ space: 4 }) {
          Text('↓')
            .fontSize(14)
            .fontColor(C_TEXT_WEAK)
          Text('模型回答（answer）')
            .fontSize(11.5)
            .fontColor(C_TEXT_WEAK)
        }
        .width('100%')
        .padding({ top: 2, bottom: 2 })
        this.bodyBlock('回答（answer）', this.entry.answerText)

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

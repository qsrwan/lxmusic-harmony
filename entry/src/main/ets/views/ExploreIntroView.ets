/**
 * 心动模式（探索）说明
 *
 * 两个用途共用同一份内容：
 *   1. `ExploreIntroContent` —— 首次进入探索页时弹出的说明（带「知道了，开始吧」）
 *   2. `ExploreIntroView`    —— 设置 → 帮助 → 使用说明里的独立页（靠标题栏返回）
 *
 * 写的是「用户视角」：这东西是干嘛的、凭什么推这些歌、要开哪些设置、花不花钱、常见疑问。
 * 算法不写公式，只写它会带来什么体感。
 */

import { RecommendSettings } from '../core/settings/RecommendSettings';
import { C_RED } from '../ui/Theme';

/** 说明内容版本：大改后 +1，老用户会再看一次 */
export const INTRO_VERSION: number = 2;

/** 说明卡片的内容（自带滚动），`showButton` 决定底部是否放「知道了」 */
@Component
export struct ExploreIntroContent {
  /** 点「知道了」的回调；独立页传空实现即可 */
  onConfirm: () => void = () => {};
  /** 是否显示底部按钮（独立页不需要） */
  showButton: boolean = true;
  /** 独立页要更高一点，卡片模式由外层限制高度 */
  dense: boolean = false;

  @Builder
  heading(title: string) {
    Text(title)
      .fontSize(15)
      .fontWeight(FontWeight.Medium)
      .fontColor('#1A1A1A')
      .width('100%')
      .textAlign(TextAlign.Start)
      .margin({ top: 4 })
  }

  @Builder
  bullets(lines: string[]) {
    Column({ space: 5 }) {
      ForEach(lines, (line: string) => {
        Row({ space: 6 }) {
          Text('·')
            .fontSize(13)
            .fontColor('#8A8A8E')
          Text(line)
            .fontSize(12.5)
            .fontColor('#444444')
            .lineHeight(19)
            .layoutWeight(1)
            .textAlign(TextAlign.Start)
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)
      }, (line: string, index: number) => `b_${index}_${line}`)
    }
    .width('100%')
  }

  build() {
    Column({ space: 10 }) {
      Text('心动模式 · 说明')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor('#1A1A1A')
        .width('100%')
        .textAlign(TextAlign.Start)
      Text('按你现在的口味，从全网现召一批「你没怎么听过」的歌')
        .fontSize(12.5)
        .fontColor('#8A8A8E')
        .width('100%')
        .textAlign(TextAlign.Start)

      // ---- 是什么 ----
      this.heading('它是做什么的')
      this.bullets([
        '一屏一首，按你的口味从全网挑歌，划过去就不回头 —— 不是循环播放，也不是「猜你喜欢」那种固定歌单。',
        '歌不在本地曲库里：每次建池时从各平台现召回来，所以会出现很多你没收藏、甚至没听过的歌。',
        '越用越准：听了、跳了、喜欢了，都会重新算口味；每次打开都会避开你刚推过的歌。',
      ])

      // ---- 怎么运作 ----
      this.heading('它是怎么运作的')
      this.bullets([
        '① 画像：播放历史 + 收藏 + 本地曲库 + 标签，算出「你喜欢什么」。',
        '② 召回：榜单、歌单广场、艺人作品、收藏歌单、歌单/单曲搜索、账号推荐，各取一批进候选池。',
        '③ 清洗：同曲去重、去掉不感兴趣与「不喜欢名单」、去掉空字段。',
        '④ 打分：内容相似度 × 口味 + 艺人亲和 + 播放次数 + 新鲜度 + 热度，非原唱降权，标签匹配加分。',
        '⑤ 重排：做多样性，避免一屏全是同一类；跳过的进冷却池，冷却结束才可能回来。',
      ])

      // ---- 你会看到什么 ----
      this.heading('你会看到什么')
      this.bullets([
        '右上「换新」：重新联网召一批候选（几秒），会先停播并清空当前队列。',
        '右上「换一批」：只从已有候选池里换这一屏，不联网、毫秒级。',
        '下滑：换下一首，当前这首记为「跳过」。点封面：播放/暂停。双击封面：喜欢。长按：更多操作。',
        '滑到队列剩 3 首时自动再接 20 首；播放列表拉到底一次补 10 首（直接用候选池，不联网）。',
      ])

      // ---- 它会记住什么 ----
      this.heading('它会记住什么（都在本机）')
      this.bullets([
        '口味向量、艺人亲和、喜欢/跳过记录、不感兴趣名单、标签偏好。',
        '全部只存在手机上，不会上传到任何服务器；换手机时可以走「设置 → 同步 → WebDAV」自己备份。',
        '想重来：设置 → 心动模式与画像 → 候选池 → 卸载候选池（只清候选，画像保留）；'
          + '画像在「画像与关键词」里可以重建。',
      ])

      // ---- 需要什么设置 ----
      this.heading('需要开哪些设置')
      this.bullets([
        '必须：心动模式总开关（设置 → 心动模式与画像）+ 至少一个可用音源。',
        '推荐：智能打标（设置 → 智能打标）。开了才有「标签」参与排序，推荐会更贴口味；不开发仍可用，只是少了这一层。',
        '推荐：先建立画像 —— 导入一张熟悉的歌单（画像与关键词 → 歌单导入），或用几天自然累积。',
        '可选：候选池大小（默认 3000）。池子越大长尾越多，但建池更慢。',
        '可选：冷却时长（挑了没听 / 听过多久再出现）。听得多就调短，想少重复就调长。',
        '可选：云端 key（关键词 / 打标 / 画像重算会用到）。不填也能用，只是走本地词表与规则。',
      ])

      // ---- 花不花钱 ----
      this.heading('会花钱吗')
      this.bullets([
        '默认零成本：召回、清洗、打分、冷却全在本地，不调用任何付费接口。',
        '开了云端打标：约 ¥0.2 / 3000 首（一次性，之后增量补）。',
        '开了云端关键词：每次约 500 tokens，结果缓存 6 小时，重启不重算。',
        '画像自动重算：按「听够 N 首」或「每 N 天」，一天最多一次。',
        '想知道每次花在哪：设置 → 心动模式与画像 → 帮助 → 云端请求记录（能看请求与回答原文）。',
      ])

      // ---- 常见疑问 ----
      this.heading('常见疑问')
      this.bullets([
        '为什么推的歌我都没听过？—— 它推的就是「你没听过但可能喜欢」的，本地已有的歌反而少出现。',
        '为什么某首歌不再出现？—— 被记成跳过/听过后进了冷却池；喜欢的会放出来。也可以在「候选池」里把冷却调短。',
        '为什么一屏里风格跳来跳去？—— 多样性是故意的，避免连着十几首同类型听腻。',
        '换新很久？—— 要联网召回多个入口，正常几秒到十几秒；「换一批」才是瞬间的。',
        '耗流量吗？—— 换新会拉歌单与榜单（几百 KB 到几 MB）；换一批不联网。',
        '标签是干嘛的？—— 给歌打「风格/情绪/场景」等标记，让画像能匹配到相似气质的歌，而不是只靠歌名与歌手。',
      ])

      if (this.showButton) {
        Button('知道了，开始吧')
          .width('100%')
          .height(44)
          .fontSize(15)
          .fontColor(Color.White)
          .backgroundColor(C_RED)
          .borderRadius(12)
          .margin({ top: 8 })
          .onClick(() => {
            // 只在真正关闭时落盘：说明页可以反复打开，但「首次自动弹」只弹一次
            RecommendSettings.getInstance().markExploreIntroSeen();
            RecommendSettings.getInstance().setExploreIntroVersion(INTRO_VERSION);
            this.onConfirm();
          })
      }
    }
    .width('100%')
    .padding({ left: 18, right: 18, top: 18, bottom: 18 })
  }
}

/** 设置里的独立说明页：内容同上，不带按钮（返回用标题栏） */
@Component
export struct ExploreIntroView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;

  build() {
    Scroll() {
      Column() {
        Column().height(this.topInset + 6).width('100%')
        ExploreIntroContent({ showButton: false, dense: true })
        Column().height(this.bottomInset + 24).width('100%')
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .align(Alignment.Top)
    .backgroundColor('#F4F4F6')
  }
}

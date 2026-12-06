/**
 * 建立 / 调整画像（设置 → 心动模式与画像 → 画像与关键词 → 建立画像）
 *
 * 这一页只做一件事：**把外部歌单和本机歌单一起选好，然后一次性生成画像**。
 *
 * 为什么单独一页：
 *   原来「外部歌单导入」和「本机歌单导入」分散在两个不同的页面/卡片里，各自的按钮
 *   各建各的画像，用户很难理解「最后到底用了哪些歌」。现在合并成一页：
 *     · 左半：外部歌单（QQ / 网易云 / 酷我 / 酷狗，可多张混加）
 *     · 右半：本机歌单（收藏 / 试听列表 / 自建歌单，多选）
 *     · 底部：一个按钮「开始建立画像」，显示会用多少首
 *   全部加载完 → 去重合并 → 一次 ingest → 可选云端分析关键词。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PlaySession, SongItem, songFromSearch } from '../core/player/PlaySession';
import { sharedHeartRadio } from '../core/heart/HeartRadio';
import { getPlaylistDetail, LxListDetail, PLATFORM_NAMES } from '../core/music/MusicList';
import { LxMusicInfo } from '../core/music/MusicSearch';
import { LocalLibrary } from '../core/sync/LocalLibrary';
import { fromLxMusicInfo } from '../core/sync/SyncConvert';
import { RecommendSettings } from '../core/settings/RecommendSettings';
import { cloudChat, CloudKeywordConfig } from '../core/ai/CloudKeywords';
import { parseKeywords } from '../core/ai/AiKeywords';
import { HintText, ToggleSetting } from '../ui/SettingWidgets';
import { C_BG, C_CARD, C_RED, C_TEXT, C_TEXT_WEAK, R_CARD } from '../ui/Theme';
import { cardWidthOf, K_WINDOW_WIDTH } from '../ui/Layout';

const DOMAIN: number = 0x0001;
const TAG: string = 'ProfileBuild';
/** 一次建立画像最多吸收多少首（多了会把画像冲平，也拖慢建库） */
const PROFILE_IMPORT_MAX: number = 300;

/** 待导入的一张外部歌单 */
class PendingPlaylist {
  platform: string = '';
  id: string = '';

  constructor(platform: string, id: string) {
    this.platform = platform;
    this.id = id;
  }
}

/** 本机可用来建立画像的一份歌单 */
class LocalPlaylistOption {
  key: string = '';
  name: string = '';
  count: number = 0;
  songs: SongItem[] = [];

  constructor(key: string, name: string, songs: SongItem[]) {
    this.key = key;
    this.name = name;
    this.songs = songs;
    this.count = songs.length;
  }
}

@Component
export struct ProfileBuildView {
  @Prop topInset: number = 0;
  @Prop bottomInset: number = 0;
  @StorageLink(K_WINDOW_WIDTH) windowWidth: number = 0;

  /** 外部：平台 + 输入框 + 待导入列表 */
  @State importPlatform: string = 'tx';
  @State tidText: string = '';
  @State pending: PendingPlaylist[] = [];
  /** 本机歌单与勾选 */
  @State localLists: LocalPlaylistOption[] = [];
  @State localSelected: string[] = [];

  /** 建立时是否让云端分析一次（产出关键词） */
  @State useCloudAnalyze: boolean = false;
  @State busy: boolean = false;
  @State message: string = '';
  @State lastImportText: string = '';
  /** 画像描述 */
  @State profileDesc: string = '';
  @State profileReadout: string = '';

  aboutToAppear(): void {
    this.profileDesc = RecommendSettings.getInstance().getProfileDesc();
    this.profileReadout = sharedHeartRadio().describeProfile();
    this.loadLocalLists();
    const last: number = RecommendSettings.getInstance().getLastImportCount();
    if (last > 0) {
      this.lastImportText = `上次导入：${last} 首`;
    }
  }

  // ------------------------------------------------------------ 外部歌单

  private addPending(): void {
    const id: string = this.tidText.trim();
    if (id.length === 0) {
      this.message = '先填歌单 ID / 链接，再点「添加」';
      return;
    }
    for (const item of this.pending) {
      if (item.platform === this.importPlatform && item.id === id) {
        this.message = '这张已经在列表里了';
        return;
      }
    }
    this.pending.push(new PendingPlaylist(this.importPlatform, id));
    this.tidText = '';
    this.message = `已添加：${PLATFORM_NAMES[this.importPlatform]} ${id}（共 ${this.pending.length} 张）`;
  }

  private removePending(index: number): void {
    if (index < 0 || index >= this.pending.length) {
      return;
    }
    this.pending.splice(index, 1);
    this.pending = this.pending.slice();
    this.message = `已移除（还剩 ${this.pending.length} 张）`;
  }

  // ------------------------------------------------------------ 本机歌单

  private loadLocalLists(): void {
    try {
      const data = LocalLibrary.getInstance().listData();
      const out: LocalPlaylistOption[] = [];
      if (data.loveList !== undefined && data.loveList.length > 0) {
        const songs: SongItem[] = [];
        for (const info of data.loveList) {
          songs.push(fromLxMusicInfo(info));
        }
        out.push(new LocalPlaylistOption('love', '收藏', songs));
      }
      if (data.defaultList !== undefined && data.defaultList.length > 0) {
        const songs: SongItem[] = [];
        for (const info of data.defaultList) {
          songs.push(fromLxMusicInfo(info));
        }
        out.push(new LocalPlaylistOption('default', '试听列表', songs));
      }
      for (const list of data.userList) {
        const songs: SongItem[] = [];
        for (const info of list.list) {
          songs.push(fromLxMusicInfo(info));
        }
        out.push(new LocalPlaylistOption(list.id, list.name, songs));
      }
      this.localLists = out;
      hilog.info(DOMAIN, TAG, '本机歌单：%{public}d 张', out.length);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '读本机歌单失败：%{public}s', String(e));
    }
  }

  private isLocalChecked(key: string): boolean {
    return this.localSelected.indexOf(key) >= 0;
  }

  private toggleLocal(key: string): void {
    const idx: number = this.localSelected.indexOf(key);
    if (idx >= 0) {
      this.localSelected.splice(idx, 1);
    } else {
      this.localSelected.push(key);
    }
    this.localSelected = this.localSelected.slice();
  }

  /** 已添加的外部歌单（显示用） */
  private pendingLabels(): string[] {
    const out: string[] = [];
    for (const ref of this.pending) {
      out.push(`${PLATFORM_NAMES[ref.platform]} ${ref.id}`);
    }
    return out;
  }

  /** 已勾选的本机歌单（显示用） */
  private localLabels(): string[] {
    const out: string[] = [];
    for (const list of this.localLists) {
      if (this.isLocalChecked(list.key)) {
        out.push(`${list.name}（${list.count} 首）`);
      }
    }
    return out;
  }

  private selectedLocalCount(): number {
    let n: number = 0;
    for (const list of this.localLists) {
      if (this.isLocalChecked(list.key)) {
        n += list.count;
      }
    }
    return n;
  }

  // ------------------------------------------------------------ 一起建立

  /** 外部全部拉取 + 本机全部选中 → 合并去重 → 一次性灌入画像 */
  private async startBuild(): Promise<void> {
    if (this.busy) {
      return;
    }
    if (this.pending.length === 0 && this.localSelected.length === 0) {
      this.message = '先添加外部歌单，或勾选本机歌单 —— 至少一样';
      return;
    }
    this.busy = true;
    const quality: string = PlaySession.getInstance().quality;
    const merged: SongItem[] = [];
    const seen: Set<string> = new Set<string>();
    const failList: string[] = [];
    let externalCount: number = 0;
    let localCount: number = 0;
    try {
      // ① 外部
      for (let i = 0; i < this.pending.length; i++) {
        const ref: PendingPlaylist = this.pending[i];
        this.message = `正在拉取 ${i + 1}/${this.pending.length}：${PLATFORM_NAMES[ref.platform]} ${ref.id}…`;
        try {
          const detail: LxListDetail = await getPlaylistDetail(ref.platform, ref.id, 1);
          const infos: LxMusicInfo[] = detail.list;
          if (infos.length === 0) {
            failList.push(`${PLATFORM_NAMES[ref.platform]} ${ref.id}（空）`);
            continue;
          }
          for (const info of infos) {
            if (merged.length >= PROFILE_IMPORT_MAX) {
              break;
            }
            const item: SongItem = songFromSearch(info, quality);
            const key: string = (item.name.trim() + '|' + item.singer.trim()).toLowerCase();
            if (seen.has(key)) {
              continue;
            }
            seen.add(key);
            merged.push(item);
            externalCount += 1;
          }
        } catch (e) {
          failList.push(`${PLATFORM_NAMES[ref.platform]} ${ref.id}（失败）`);
        }
        if (merged.length >= PROFILE_IMPORT_MAX) {
          break;
        }
      }
      // ② 本机
      for (const list of this.localLists) {
        if (!this.isLocalChecked(list.key)) {
          continue;
        }
        for (const song of list.songs) {
          if (merged.length >= PROFILE_IMPORT_MAX) {
            break;
          }
          const key: string = (song.name.trim() + '|' + song.singer.trim()).toLowerCase();
          if (seen.has(key)) {
            continue;
          }
          seen.add(key);
          merged.push(song);
          localCount += 1;
        }
      }
      if (merged.length === 0) {
        this.message = '一首都没拿到：' + failList.join('、');
        return;
      }
      // ③ 一次性灌入，单首权重 0.3
      const count: number = sharedHeartRadio().ingestTaste(merged, 0.3);
      RecommendSettings.getInstance().setLastImport(0, count);
      this.lastImportText = `上次导入：${count} 首（外部 ${externalCount} / 本机 ${localCount}）`;
      this.message = `画像已更新：${count} 首（外部 ${externalCount} / 本机 ${localCount}）`
        + (failList.length > 0 ? `\n未成功：${failList.join('、')}` : '');
      this.profileReadout = sharedHeartRadio().describeProfile();
      hilog.info(DOMAIN, TAG, '建立画像：%{public}d 首（外部 %{public}d / 本机 %{public}d）',
        count, externalCount, localCount);
      // ④ 可选云端分析
      if (this.useCloudAnalyze) {
        const words: string[] = await this.analyzeWithCloud(merged);
        if (words.length > 0) {
          RecommendSettings.getInstance().setImportedKeywords(words);
          this.message += `\n云端关键词 ${words.length} 个：${words.join('、')}`;
        }
      }
    } finally {
      this.busy = false;
    }
  }

  /** 把合并后的歌名/歌手发给云端，总结出这批歌的口味词 */
  private async analyzeWithCloud(items: SongItem[]): Promise<string[]> {
    const settings = RecommendSettings.getInstance();
    const config: CloudKeywordConfig = new CloudKeywordConfig();
    config.baseUrl = settings.getAiCloudBase();
    config.apiKey = settings.getAiCloudKey();
    config.model = settings.getAiCloudModel();
    if (config.apiKey.trim().length === 0 || items.length === 0) {
      return [];
    }
    const names: string[] = [];
    for (let i = 0; i < items.length && i < 80; i++) {
      names.push(`${items[i].name} - ${items[i].singer}`);
    }
    const prompt: string = '根据下面这批歌，总结出这个人的音乐口味关键词（8~12 个，中文）。\n'
      + '只输出 JSON 数组，例如：["古风","女声","伤感","夜晚"]\n\n'
      + names.join('\n');
    try {
      const text: string = await cloudChat(config, prompt, '导入分析', '建立画像时分析合并歌单');
      return parseKeywords(text);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '云端分析失败：%{public}s', String(e));
      return [];
    }
  }

  /** 不导入歌单，直接用现有画像重算一次关键词 */
  private async recalcProfile(): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.message = '正在用现有画像重算…';
    try {
      const words: string[] = await sharedHeartRadio().refreshProfileKeywords();
      if (words.length === 0) {
        this.message = '重算失败：云端没配置或没有画像数据（先听几首歌）';
      } else {
        this.message = `已按现有画像重算：${words.length} 个词\n${words.join('、')}`;
      }
      this.profileReadout = sharedHeartRadio().describeProfile();
    } finally {
      this.busy = false;
    }
  }

  private saveDesc(): void {
    RecommendSettings.getInstance().setProfileDesc(this.profileDesc.trim());
    this.message = '画像描述已保存';
    this.profileReadout = sharedHeartRadio().describeProfile();
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column().height(this.topInset + 6).width('100%')

        // ---- ① 外部歌单 ----
        Column({ space: 8 }) {
          Text('① 外部歌单')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text('同平台多张、跨平台混着加都行；填歌单 ID 或整条分享链接')
            .fontSize(12)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
          Row({ space: 6 }) {
            ForEach(['tx', 'wy', 'kw', 'kg'], (platform: string) => {
              Text(PLATFORM_NAMES[platform])
                .fontSize(12.5)
                .fontColor(this.importPlatform === platform ? Color.White : C_TEXT)
                .backgroundColor(this.importPlatform === platform ? C_RED : C_BG)
                .borderRadius(12)
                .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                .onClick(() => {
                  this.importPlatform = platform;
                })
            }, (platform: string) => 'pf_' + platform + '_' + this.importPlatform)
          }
          .width('100%')
          .justifyContent(FlexAlign.Start)
          Row({ space: 8 }) {
            TextInput({ placeholder: '歌单 ID 或整条分享链接', text: this.tidText })
              .layoutWeight(1)
              .height(38)
              .fontSize(13)
              .backgroundColor(C_BG)
              .borderRadius(8)
              .onChange((value: string) => {
                this.tidText = value;
              })
            Button('添加')
              .height(38)
              .width(64)
              .fontSize(13)
              .fontColor(Color.White)
              .backgroundColor(C_RED)
              .borderRadius(8)
              .onClick(() => {
                this.addPending();
              })
          }
          .width('100%')
          if (this.pending.length > 0) {
            Column({ space: 4 }) {
              ForEach(this.pending, (ref: PendingPlaylist, index: number) => {
                Row({ space: 8 }) {
                  Text(`${PLATFORM_NAMES[ref.platform]} ${ref.id}`)
                    .fontSize(12.5)
                    .fontColor(C_TEXT)
                    .layoutWeight(1)
                    .textAlign(TextAlign.Start)
                  Text('移除')
                    .fontSize(12)
                    .fontColor(C_TEXT_WEAK)
                    .onClick(() => {
                      this.removePending(index);
                    })
                }
                .width('100%')
                .padding({ top: 6, bottom: 6 })
              }, (ref: PendingPlaylist, index: number) => 'pd_' + index + '_' + ref.platform + ref.id)
            }
            .width('100%')
          }
          HintText({
            text: '歌单 ID 取分享链接里那串数字：y.qq.com/n/ryqq/playlist/9812278204 里的 9812278204。'
              + '也可以直接粘整条链接，会自动识别。',
          })
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- ② 本机歌单 ----
        Column({ space: 8 }) {
          Text('② 本机歌单')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text('收藏、试听列表、自己建的歌单都能直接用')
            .fontSize(12)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)
          if (this.localLists.length === 0) {
            Text('本机还没有歌单（收藏 / 试听列表都为空）')
              .fontSize(12.5)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
              .padding({ top: 4, bottom: 4 })
          } else {
            ForEach(this.localLists, (list: LocalPlaylistOption) => {
              Row({ space: 8 }) {
                Text(this.isLocalChecked(list.key) ? '☑' : '☐')
                  .fontSize(16)
                  .fontColor(this.isLocalChecked(list.key) ? C_RED : C_TEXT_WEAK)
                Text(list.name)
                  .fontSize(13.5)
                  .fontColor(C_TEXT)
                  .layoutWeight(1)
                  .textAlign(TextAlign.Start)
                Text(list.count + ' 首')
                  .fontSize(12)
                  .fontColor(C_TEXT_WEAK)
              }
              .width('100%')
              .padding({ top: 8, bottom: 8 })
              .onClick(() => {
                this.toggleLocal(list.key);
              })
            }, (list: LocalPlaylistOption) => 'lp_' + list.key + '_' + String(this.isLocalChecked(list.key)))
          }
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- ③ 一起建立 ----
        Column({ space: 10 }) {
          Text('③ 一起建立画像')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text(`已选：外部 ${this.pending.length} 张 / 本机 ${this.localSelected.length} 份（${this.selectedLocalCount()} 首）`
            + `\n合并去重后最多取 ${PROFILE_IMPORT_MAX} 首，单首权重 0.3`)
            .fontSize(12.5)
            .fontColor(C_TEXT_WEAK)
            .width('100%')
            .textAlign(TextAlign.Start)

          // 已添加清单：外部和本机都列出来，一眼确认到底会用到哪些
          if (this.pending.length > 0) {
            Column({ space: 3 }) {
              Text('已添加的外部歌单')
                .fontSize(12)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
              ForEach(this.pendingLabels(), (label: string) => {
                Text('· ' + label)
                  .fontSize(12.5)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }, (label: string) => 'plist_' + label)
            }
            .width('100%')
          }
          if (this.localSelected.length > 0) {
            Column({ space: 3 }) {
              Text('已添加的本机歌单')
                .fontSize(12)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
              ForEach(this.localLabels(), (label: string) => {
                Text('· ' + label)
                  .fontSize(12.5)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
              }, (label: string) => 'llist_' + label)
            }
            .width('100%')
          }
          if (this.pending.length === 0 && this.localSelected.length === 0) {
            Text('还没有添加任何歌单：上面 ①② 里选好，会在这里列出来')
              .fontSize(12)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
          /*
           * 不用 ToggleSetting：它的标签是单行 + 省略号（RowLabel.maxLines(1)），
           * 这句「建立后让云端分析一次（产出口味关键词）」会被压成「…」。
           * 这里自己排：标题一行、说明一行、开关在右，长句也能完整显示。
           */
          Row({ space: 8 }) {
            Column({ space: 2 }) {
              Text('建立后让云端分析一次')
                .fontSize(14)
                .fontColor(C_TEXT)
                .width('100%')
                .textAlign(TextAlign.Start)
              Text('产出一组口味关键词，约 500 tokens（可随时关掉）')
                .fontSize(11.5)
                .fontColor(C_TEXT_WEAK)
                .width('100%')
                .textAlign(TextAlign.Start)
            }
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.useCloudAnalyze })
              .selectedColor(C_RED)
              .onChange((isOn: boolean) => {
                this.useCloudAnalyze = isOn;
              })
          }
          .width('100%')
          .padding({ top: 2, bottom: 2 })
          Button(this.busy ? '建立中…' : '开始建立画像')
            .width('100%')
            .height(44)
            .fontSize(15)
            .fontColor(Color.White)
            .backgroundColor(C_RED)
            .borderRadius(12)
            .enabled(!this.busy)
            .onClick(() => {
              void this.startBuild();
            })
          /*
           * 「没拉到歌也能重算」的入口。
           *
           * 外部歌单拉取失败、或用户压根不想导入歌单时，用当前画像（历史 + 收藏 + 标签）
           * 直接问一次云端，重新生成一批召回词 —— 不用非得先导入成功。
           */
          Button(this.busy ? '处理中…' : '不导入，用现有画像重算')
            .width('100%')
            .height(40)
            .fontSize(13.5)
            .fontColor(C_TEXT)
            .backgroundColor(C_BG)
            .borderRadius(10)
            .enabled(!this.busy)
            .onClick(() => {
              void this.recalcProfile();
            })
          HintText({
            text: '外部歌单拉不到、或者你就是想按当前口味换一批词时用这个：'
              + '直接拿播放历史 + 收藏 + 标签统计问一次云端，不依赖导入是否成功。',
          })
          /*
           * 结果按行渲染：一条 Text 里塞 \n 时，长句在某些字体/宽度下会被压成
           * 单行加省略号（用户看到的「…」就是这么来的）。拆成多行分别布局，
           * 每行都能自己换行、自动撑高。
           */
          if (this.message.length > 0) {
            Column({ space: 2 }) {
              ForEach(this.message.split('\n'), (line: string, index: number) => {
                Text(line)
                  .fontSize(12)
                  .fontColor(C_TEXT)
                  .width('100%')
                  .textAlign(TextAlign.Start)
                  .lineHeight(18)
              }, (line: string, index: number) => 'msg_' + index + '_' + line)
            }
            .width('100%')
          }
          if (this.lastImportText.length > 0) {
            Text(this.lastImportText)
              .fontSize(11.5)
              .fontColor(C_TEXT_WEAK)
              .width('100%')
              .textAlign(TextAlign.Start)
          }
        }
        .width(cardWidthOf(this.windowWidth))
        .padding({ left: 16, right: 16, top: 14, bottom: 14 })
        .borderRadius(R_CARD)
        .backgroundColor(C_CARD)

        // ---- ④ 画像描述 ----
        Column({ space: 8 }) {
          Text('用户画像描述')
            .fontSize(15)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
          Text(this.profileReadout)
            .fontSize(12.5)
            .fontColor(C_TEXT)
            .width('100%')
            .textAlign(TextAlign.Start)
            .lineHeight(19)
          HintText({
            text: '上面这段是系统从收听记录里读出来的（只读）。下面可以补一句你自己的描述，'
              + '比如「喜欢古风女声」「不要电音」—— 云端生成关键词时会带上它。',
          })
          TextArea({ text: this.profileDesc, placeholder: '例：喜欢古风女声和钢琴伴奏，不要太吵' })
            .width('100%')
            .height(76)
            .fontSize(13)
            .backgroundColor(C_BG)
            .borderRadius(8)
            .onChange((value: string) => {
              this.profileDesc = value;
            })
          Button('保存描述')
            .width('100%')
            .height(38)
            .fontSize(13.5)
            .fontColor(C_TEXT)
            .backgroundColor(C_BG)
            .borderRadius(10)
            .onClick(() => {
              this.saveDesc();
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

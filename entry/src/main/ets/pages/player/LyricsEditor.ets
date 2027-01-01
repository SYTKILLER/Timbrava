// 歌词编辑器(打轴,#37):播放中逐行标记时间戳 → LRC;存 lyrics_cache + 可导出 .lrc 文件。
// 数据源:lyrics_cache / 文件头内嵌;每行可标记/清除时间,文本可改。
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { PlayerController } from '../../service/PlayerController';
import { LibraryStore } from '../../data/LibraryStore';
import { Db } from '../../data/Db';
import { Song, formatDuration } from '../../data/Model';
import { extractLyricsFromHead } from '../../data/lyrics/LyricsExtractor';
import { L } from '../../common/Lang';
import { openTargetOf } from '../../common/PathUtil';

const TAG = '[Timbrava][LrcEditor]';
const DOMAIN = 0x0001;

class EditorLine {
  private static nextId: number = 1;
  id: number = 0;
  text: string = '';
  timeMs: number = -1; // -1 未打轴

  constructor(text: string, timeMs: number, id?: number) {
    this.id = id !== undefined ? id : EditorLine.nextId++;
    this.text = text;
    this.timeMs = timeMs;
  }
}

function fmtLrcTime(ms: number): string {
  const total = Math.max(0, ms);
  const m = Math.floor(total / 60000);
  const s = Math.floor((total % 60000) / 1000);
  const cs = Math.floor((total % 1000) / 10);
  return `${m < 10 ? '0' : ''}${m}:${s < 10 ? '0' : ''}${s}.${cs < 10 ? '0' : ''}${cs}`;
}

@Component
export struct LyricsEditorDest {
  @StorageProp('playerVer') playerVer: number = 0;
  @StorageProp('posVer') posVer: number = 0;
  @StorageProp('topSafeVp') topSafeVp: number = 36; // 全屏沉浸后手动避让状态栏
  @StorageProp('bottomSafeVp') bottomSafeVp: number = 28; // 底部手势条避让(0.16.0 补齐)
  @State lines: EditorLine[] = [];
  @State songId: number = -1;
  @State loaded: boolean = false;
  @State savedTip: ResourceStr = '';
  private loadVersion: number = 0;
  private pathStack: NavPathStack | null = null;

  aboutToAppear(): void {
    // onReady 之前先尝试从控制器当前曲取
    const cur = PlayerController.get().currentSong;
    if (cur !== null) {
      this.songId = cur.id;
    }
    this.loadAsync(this.songId);
  }

  private song(): Song | null {
    if (this.songId >= 0) {
      return LibraryStore.get().song(this.songId);
    }
    return PlayerController.get().currentSong;
  }

  private async loadAsync(id: number): Promise<void> {
    if (id < 0) {
      return;
    }
    const version: number = ++this.loadVersion;
    let text = PlayerController.get().currentLyrics;
    if (text.length === 0) {
      text = await Db.get().getLyricsCache(id);
    }
    const song = this.song();
    if (text.length === 0 && song !== null) {
      let file: fs.File | null = null;
      try {
        file = await fs.open(openTargetOf(song.path), fs.OpenMode.READ_ONLY);
        const st = await fs.stat(file.fd);
        const readLen = Math.min(st.size, 4 * 1024 * 1024);
        if (readLen > 0) {
          const buf = new ArrayBuffer(readLen);
          const n = await fs.read(file.fd, buf);
          text = extractLyricsFromHead(new Uint8Array(buf, 0, n));
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'head extract fail %{public}s', (e as Error).message);
      } finally {
        if (file !== null) {
          try {
            await fs.close(file);
          } catch (e2) {
          }
        }
      }
    }
    if (version !== this.loadVersion) {
      return;
    }
    const arr: EditorLine[] = this.parseLines(text);
    this.lines = arr;
    this.loaded = true;
  }

  // LRC/纯文本 → 编辑行(时间戳行保留,无时间戳行待打轴;导入与加载共用)
  private parseLines(text: string): EditorLine[] {
    const arr: EditorLine[] = [];
    if (text.length === 0) {
      return arr;
    }
    for (const raw of text.split('\n')) {
      const line = raw.replace(/\r$/, '');
      const m = line.match(/^\s*\[(\d{1,2}):(\d{1,2})(?:\.(\d{1,3}))?\](.*)$/);
      if (m !== null) {
        const mm = parseInt(m[1], 10);
        const ss = parseInt(m[2], 10);
        const fracStr = m[3] ?? '0';
        const frac = parseInt(fracStr.padEnd(3, '0').substring(0, 3), 10);
        const rest = m[4] ?? '';
        if (rest.trim().length > 0) {
          arr.push(new EditorLine(rest, (mm * 60 + ss) * 1000 + frac));
        }
      } else if (line.trim().length > 0 && !line.startsWith('[')) {
        arr.push(new EditorLine(line, -1));
      }
    }
    return arr;
  }

  // 导入本地 .lrc(0.16.0):选择文件 → 读文本进编辑器(带时间戳则直接可用)
  private async importLrc(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const opts = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const uris: Array<string> = await docPicker.select(opts);
      if (uris === undefined || uris.length === 0) {
        return;
      }
      const f = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
      let text = '';
      try {
        const st = fs.statSync(f.fd);
        const buf = new ArrayBuffer(Math.min(st.size, 512 * 1024));
        const n = fs.readSync(f.fd, buf);
        const dec = new util.TextDecoder('utf-8');
        text = dec.decodeToString(new Uint8Array(buf, 0, n));
      } finally {
        fs.closeSync(f);
      }
      const arr = this.parseLines(text);
      if (arr.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.lrc_import_failed') });
        return;
      }
      this.loadVersion++; // 导入成功后忽略仍在加载的内嵌歌词
      this.lines = arr;
      this.loaded = true;
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.lrc_imported') });
      hilog.info(DOMAIN, TAG, 'lrc imported lines=%{public}d', arr.length);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'import lrc fail %{public}s', (e as Error).message);
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.lrc_import_failed') });
    }
  }

  private markLine(i: number): void {
    const pos = Math.round(PlayerController.get().positionMs);
    const next = this.lines.slice();
    next[i] = new EditorLine(this.lines[i].text, pos, this.lines[i].id);
    this.lines = next;
    hilog.info(DOMAIN, TAG, 'mark line %{public}d -> %{public}dms', i, pos);
  }

  private clearLine(i: number): void {
    const next = this.lines.slice();
    next[i] = new EditorLine(this.lines[i].text, -1, this.lines[i].id);
    this.lines = next;
  }

  // 文本编辑原地更新不触发 ListItem 重建,防止敲字丢失焦点
  private updateText(i: number, t: string): void {
    if (i >= 0 && i < this.lines.length) {
      this.lines[i].text = t;
    }
  }

  // 排序生成 LRC(未打轴行跳过)
  private buildLrc(): string {
    const marked = this.lines.filter((l: EditorLine): boolean => l.timeMs >= 0);
    const sorted = marked.slice().sort((a: EditorLine, b: EditorLine): number => a.timeMs - b.timeMs);
    const out: string[] = [];
    for (const l of sorted) {
      out.push(`[${fmtLrcTime(l.timeMs)}]${l.text}`);
    }
    return out.join('\n');
  }

  private async save(): Promise<void> {
    const lrc = this.buildLrc();
    if (lrc.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.lrc_none_marked') });
      return;
    }
    await Db.get().putLyricsCache(this.songId, lrc);
    PlayerController.get().currentLyrics = lrc;
    this.savedTip = $r('app.string.str_saved');
    this.getUIContext().getPromptAction().showToast({ message: $r('app.string.lyrics_saved') });
    hilog.info(DOMAIN, TAG, 'saved song=%{public}d lines=%{public}d', this.songId, this.lines.length);
  }

  // 导出 .lrc(零权限 DocumentViewPicker;模拟器保存键缺陷留真机验证)
  private async exportLrc(): Promise<void> {
    const lrc = this.buildLrc();
    if (lrc.length === 0) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.lrc_none_marked') });
      return;
    }
    const song = this.song();
    const baseName = song !== null ? song.displayTitle().replace(/[\\/:*?"<>|]/g, '_') : 'lyrics';
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const opts = new picker.DocumentSaveOptions();
      opts.newFileNames = [`${baseName}.lrc`];
      const docPicker = new picker.DocumentViewPicker(ctx);
      const uris = await docPicker.save(opts);
      if (uris === undefined || uris.length === 0) {
        return;
      }
      const enc = new util.TextEncoder();
      const bytes = enc.encodeInto(lrc);
      let f: fs.File | null = null;
      try {
        f = fs.openSync(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        fs.writeSync(f.fd, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
      } finally {
        if (f !== null) {
          try {
            fs.closeSync(f);
          } catch (e2) {
          }
        }
      }
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.lrc_exported') });
      hilog.info(DOMAIN, TAG, 'exported %{public}d bytes', bytes.length);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'export fail %{public}s', (e as Error).message);
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.str_export_failed') });
    }
  }

  build() {
    NavDestination() {
      Column() {
        // 顶部:歌曲 + 播放位置
        Row({ space: 10 }) {
          Column({ space: 2 }) {
            Text(this.song() !== null ? (this.song() as Song).displayTitle() : $r('app.string.not_playing'))
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(L($r('app.string.lrc_editor_pos'), formatDuration(Math.round(PlayerController.get().positionMs))))
              .fontSize(11)
              .fontColor($r('app.color.text_secondary'))
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          Button({ stateEffect: true }) {
            SymbolGlyph(PlayerController.get().isPlaying ? $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'))
              .fontSize(20)
              .fontColor([$r('app.color.on_accent')])
          }
          .width(40)
          .height(40)
          .borderRadius(20)
          .backgroundColor($r('app.color.accent'))
          .onClick(() => {
            PlayerController.get().playPause();
          })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 10, bottom: 8 })

        if (!this.loaded) {
          Column({ space: 8 }) {
            LoadingProgress().width(28).height(28).color($r('app.color.accent'))
            Text($r('app.string.reading_lyrics'))
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.lines.length === 0) {
          Column({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.doc_plaintext'))
              .fontSize(40)
              .fontColor([$r('app.color.text_secondary')])
            Text($r('app.string.lrc_editor_empty'))
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .textAlign(TextAlign.Center)
              .padding({ left: 24, right: 24 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else {
          List({ space: 0 }) {
            ForEach(this.lines, (l: EditorLine, i: number) => {
              ListItem() {
                Row({ space: 8 }) {
                  Text(l.timeMs >= 0 ? fmtLrcTime(l.timeMs) : '--:--.--')
                    .fontSize(11)
                    .fontColor(l.timeMs >= 0 ? $r('app.color.accent') : $r('app.color.text_secondary'))
                    .width(64)
                  TextInput({ text: l.text })
                    .fontSize(13)
                    .height(36)
                    .layoutWeight(1)
                    .backgroundColor(Color.Transparent)
                    .onChange((v: string): void => {
                      this.updateText(i, v);
                    })
                  if (l.timeMs >= 0) {
                    Button({ stateEffect: true }) {
                      SymbolGlyph($r('sys.symbol.minus_circle'))
                        .fontSize(15)
                        .fontColor([$r('app.color.text_secondary')])
                    }
                    .width(40)
                    .height(40)
                    .backgroundColor(Color.Transparent)
                    .onClick(() => {
                      this.clearLine(i);
                    })
                  }
                  Button($r('app.string.str_mark'))
                    .fontSize(11)
                    .height(36)
                    .responseRegion({ x: 0, y: -2, width: '100%', height: 40 }) // 最小可点目标 40vp(0.17.0)
                    .fontColor($r('app.color.on_accent'))
                    .backgroundColor($r('app.color.accent'))
                    .onClick(() => {
                      this.markLine(i);
                    })
                }
                .width('100%')
                .padding({ left: 16, right: 12, top: 3, bottom: 3 })
              }
            }, (l: EditorLine): string => `lrc_${l.id}`)
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
        }

        // 底部操作
        Row({ space: 10 }) {
          Text(this.savedTip)
            .fontSize(11)
            .fontColor($r('app.color.text_secondary'))
          Blank()
          Button($r('app.string.import_lrc'))
            .fontSize(12)
            .height(40)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.badge_bg'))
            .onClick(() => {
              this.importLrc();
            })
          Button($r('app.string.export_lrc'))
            .fontSize(12)
            .height(40)
            .fontColor($r('app.color.text_primary'))
            .backgroundColor($r('app.color.badge_bg'))
            .onClick(() => {
              this.exportLrc();
            })
          Button($r('app.string.save_lyrics'))
            .fontSize(12)
            .height(40)
            .fontColor($r('app.color.on_accent'))
            .backgroundColor($r('app.color.accent'))
            .onClick(() => {
              this.save();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: Math.max(this.bottomSafeVp, 28) })
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('app.color.page_bg'))
    }
    .padding({ top: this.topSafeVp })
    .title($r('app.string.lyrics_sync_title'))
    .onReady((ctx: NavDestinationContext): void => {
      this.pathStack = ctx.pathStack;
      const p: Object | undefined = ctx.pathInfo.param as Object | undefined;
      if (p !== null && p !== undefined && typeof p === 'number') {
        const id = p as number;
        if (id !== this.songId) {
          this.songId = id;
          this.loadAsync(id);
        }
      }
    })
  }
}

@Builder
export function LyricsEditorBuilder() {
  LyricsEditorDest()
}

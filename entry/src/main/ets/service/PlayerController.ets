// 播放控制器(单例):引擎选路 + AVSession + 后台连续任务 + 音频焦点 + 设备断开暂停 + 收藏 + 统计。
import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';

import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { avSession } from '@kit.AVSessionKit';
import { audio } from '@kit.AudioKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from '../data/Db';
import { LibraryStore } from '../data/LibraryStore';
import { ScanService } from '../data/ScanService';
import { PlaylistRepo } from '../data/PlaylistRepo';
import { SettingsService, PlayerBridge } from './SettingsService';
import { QueueService } from './QueueService';
import { Song, RepeatMode } from '../data/Model';
import { LrcLibClient } from './LrcLibClient';
import { LiveViewService } from './LiveViewService';
import { IAudioEngine, EngineKind, EngineEventData, EngineEventKind, EngineTrackInfo } from './engine/EngineTypes';
import { SystemEngine } from './engine/SystemEngine';
import { LosslessEngine, NativeAnalyzeResult, NativeVizResult } from './engine/LosslessEngine';
import { PEQ_FREQS, presetBands } from './EqPresets';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { extractLyricsFromHead } from '../data/lyrics/LyricsExtractor';
import { L } from '../common/Lang';
import { openTargetOf } from '../common/PathUtil';

const TAG = '[Timbrava][Player]';
const DOMAIN = 0x0001;

const BT_TYPES: number[] = [audio.DeviceType.BLUETOOTH_A2DP, audio.DeviceType.BLUETOOTH_SCO];
const WIRED_TYPES: number[] = [audio.DeviceType.WIRED_HEADSET, audio.DeviceType.WIRED_HEADPHONES,
  audio.DeviceType.USB_HEADSET];

export class PlayerController {
  private static instance: PlayerController | null = null;
  static get(): PlayerController {
    if (PlayerController.instance === null) {
      PlayerController.instance = new PlayerController();
    }
    return PlayerController.instance;
  }

  private ctx: common.UIAbilityContext | null = null;
  private systemEngine: SystemEngine = new SystemEngine();
  private losslessEngine: LosslessEngine = new LosslessEngine();
  private engine: IAudioEngine | null = null;
  private queue: QueueService = QueueService.get();

  currentSong: Song | null = null;
  isPlaying: boolean = false;
  positionMs: number = 0;
  durationMs: number = 0;
  engineKind: EngineKind = EngineKind.SYSTEM;
  engineInfo: string = '';
  speed: number = 1.0;                 // 倍速(0.25~3.0)
  volume: number = 1.0;                // 引擎音量 0~1(0.14.0 播放页音量条;渐弱时临时下调)
  abStartMs: number = -1;              // A-B 重复起点(-1 未设)
  abEndMs: number = -1;                // A-B 重复终点(-1 未设)
  private abSeekAtMs: number = 0;      // A-B 回跳发起时刻:引擎 seek 异步,落地前 positionMs 仍读旧值,
                                       // 250ms ticker 会重复发起 seek 形成风暴致播放卡死(0.24.0 修复)
  currentLyrics: string = '';          // 当前曲 LRC 原文(缓存/文件头/LRCLIB;空=无)
  private lyricsLoadedFor: number = -1;

  // gapless(M3):预排目标(队列 index;-1 未预排)。引擎不重开,native 尾部无缝交接。
  private gaplessTargetIdx: number = -1;
  private gaplessCheckTick: number = 0;   // ticker 周期校验队列是否仍指向预排目标
  private cueAdvancing: boolean = false;  // CUE 区间切换哨兵(seek 生效前 ticker 防重入)
  private autoAdvancing: boolean = false; // 自动推进互斥:末轨 CUE 终点(cueAdvance)与引擎 EOF(TRACK_END)
                                          // 在同一位置相遇时吸收第二发,防连跳两曲/双 recordPlay
  private playSeq: number = 0;            // 切曲/回退请求代际号:快速切曲时取消过期异步 open,防双引擎同响
  private playChain: Promise<void> = Promise.resolve(); // 串行化引擎 open/stop,防并发驱动同一引擎实例

  private session: avSession.AVSession | null = null;
  private ticker: number = -1;
  private pausedByInterrupt: boolean = false;
  private bgTaskRunning: boolean = false;
  private initDone: boolean = false;
  private sleepAtMs: number = 0; // 0=未设置;到点前 30s 线性渐弱(0.14.0,依赖引擎音量)

  private bumpPlayer(): void {
    AppStorage.setOrCreate('playerVer', (AppStorage.get<number>('playerVer') ?? 0) + 1);
    this.pushCardThrottled(); // 服务卡片(M5):状态变化节流推送
    this.syncLiveView();      // 26-6 实况窗:状态/曲目变化即刷,进度内部按步进节流
  }

  private bumpPos(): void {
    AppStorage.setOrCreate('posVer', (AppStorage.get<number>('posVer') ?? 0) + 1);
    this.syncLiveView(); // 进度环走步进节流(5%),实际 updateLiveView 频率被服务内部限流
  }

  private syncLiveView(): void {
    const song = this.currentSong;
    if (!this.isPlaying || song === null) {
      LiveViewService.get().sync(false, '', '', 0);
      return;
    }
    const pct = this.durationMs > 0 ? this.positionMs / this.durationMs * 100 : 0;
    LiveViewService.get().sync(true, song.displayTitle(), song.displayArtist(), pct);
  }

  // ============ 初始化 ============

  async init(ctx: common.UIAbilityContext): Promise<void> {
    if (this.initDone) {
      return;
    }
    this.ctx = ctx;
    try {
      await Db.get().init(ctx);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'db init fail %{public}s', (e as Error).message);
      return;
    }
    await SettingsService.get().load();
    await PlaylistRepo.get().init(ctx);
    ScanService.get().init(ctx);
    await LibraryStore.get().reload();
    await this.queue.restore();
    await this.queue.restoreLoopExt();
    // 重启恢复上次播放曲与位置(不自动播):迷你条/AVSession 立即可用(主流共识)
    const restoredId = this.queue.currentSongId();
    if (restoredId >= 0) {
      const rs = LibraryStore.get().song(restoredId);
      if (rs !== null) {
        this.currentSong = rs;
        this.durationMs = rs.cueEndMs > rs.cueStartMs ? rs.cueEndMs - rs.cueStartMs : rs.durationMs;
        if (this.queue.restoredPosMs > 0 &&
          (this.durationMs <= 0 || this.queue.restoredPosMs < this.durationMs - 1000)) {
          this.positionMs = this.queue.restoredPosMs;
        }
        this.bumpPlayer();
      }
    }
    this.speed = SettingsService.get().playSpeed;
    this.volume = SettingsService.get().playerVolume;
    this.initDone = true;
    PlayerBridge.onDspChanged = (): void => {
      this.applyDspToEngine();
    };
    hilog.info(DOMAIN, TAG, 'controller init done');

    this.systemEngine.setEventCb((ev: EngineEventData): void => {
      this.onEngineEvent(ev);
    });
    this.losslessEngine.setEventCb((ev: EngineEventData): void => {
      this.onEngineEvent(ev);
    });
    this.startTicker();
    await this.initAvSession(ctx);
    this.initAudioFocus();
    this.initDeviceListener(ctx);
    // 身份收敛(fp/pcm_md5/SHA-256;0.13.0,升级后续算;fire-and-forget,不阻塞首帧)
    ScanService.get().convergeIdentities();
    this.bumpPlayer();
  }

  private startTicker(): void {
    if (this.ticker >= 0) {
      return;
    }
    this.ticker = setInterval((): void => {
      // 睡眠定时:到点前 30s 线性渐弱(音量条链路),到点暂停并还原音量
      if (this.sleepAtMs > 0 && this.engine !== null) {
        const remainMs = this.sleepAtMs - Date.now();
        if (remainMs <= 0) {
          this.sleepAtMs = 0;
          if (this.isPlaying) {
            this.saveTrackPosOf(this.currentSong !== null ? this.currentSong.id : -1, this.positionMs);
            this.engine?.pause();
            this.isPlaying = false;
            this.syncSessionState();
            this.bumpPlayer();
          }
          this.engine?.setVolume(this.volume);
          hilog.info(DOMAIN, TAG, 'sleep timer fired, paused');
        } else if (remainMs < 30000 && this.isPlaying) {
          const fade = remainMs / 30000;
          this.engine?.setVolume(Math.max(0.0, this.volume * fade));
        }
      }
      if (this.engine !== null && this.isPlaying) {
        const song = this.currentSong;
        const cueStart = song !== null && song.cueStartMs > 0 ? song.cueStartMs : 0;
        const rawPos = this.engine.getPositionMs();
        this.positionMs = rawPos - cueStart;
        this.bumpPos();
        // CUE 区间终点 → 区间衔接(同文件下一轨保引擎 seek 衔接,跨文件走普通切曲)。
        // 末轨 cue_end=文件时长时终点与引擎 EOF 重合:竞态由 autoAdvancing 哨兵吸收,不在此判别。
        if (song !== null && song.cueEndMs > song.cueStartMs && rawPos >= song.cueEndMs &&
          !this.autoAdvancing) {
          hilog.info(DOMAIN, TAG, 'cue range end -> next');
          this.cueAdvance();
        } else if (this.abStartMs >= 0 && this.abEndMs > this.abStartMs && this.positionMs >= this.abEndMs) {
          // A-B 重复:到 B 点回跳 A 点。seek 异步:回跳后引擎 positionMs 仍会报旧值(≥B 点)
          // 数百 ms,守卫窗口内不得重复发起,否则 seek 风暴致引擎/AVPlayer 卡死不再出声
          const now = Date.now();
          if (now - this.abSeekAtMs > 1200) {
            this.abSeekAtMs = now;
            hilog.info(DOMAIN, TAG, 'ab repeat loop back %{public}d', Math.round(this.abStartMs));
            this.seekTo(this.abStartMs);
          }
        }
      }
      if (this.engineKind === EngineKind.LOSSLESS) {
        this.losslessEngine.pollNativeEvents();
      }
      // gapless 预排周期校验(队列被编辑/随机/删除后失效则重排;~2s 一次)
      if (this.gaplessTargetIdx >= 0 && (++this.gaplessCheckTick % 8) === 0) {
        if (this.gaplessTargetIdx !== this.queue.nextIndex(true)) {
          hilog.info(DOMAIN, TAG, 'gapless target stale, refresh');
          this.refreshGaplessPrefetch();
        }
      }
    }, 250) as number;
  }

  // ============ 引擎选路 ============

  private chooseEngine(song: Song): IAudioEngine {
    const losslessPref = SettingsService.get().losslessEngine;
    const isNativeCodec = song.codec === 'flac' || song.codec === 'wav' || song.codec === 'dsd';
    const pick = losslessPref && isNativeCodec && this.losslessEngine.available();
    hilog.info(DOMAIN, TAG, 'route codec=%{public}s losslessPref=%{public}s native=%{public}s -> %{public}d',
      song.codec, String(losslessPref), String(isNativeCodec), pick ? 1 : 0);
    if (pick) {
      return this.losslessEngine;
    }
    return this.systemEngine;
  }

  private stopEngine(): void {
    this.losslessEngine.clearNext();
    this.gaplessTargetIdx = -1;
    this.losslessEngine.stop();
    this.systemEngine.stop();
  }

  // 打开并播放指定曲目(代际取消 + 串行链,快速连切彻底杜绝双引擎同响)
  async playSong(song: Song, resumeFromMs: number = 0): Promise<void> {
    if (!this.initDone) {
      hilog.warn(DOMAIN, TAG, 'controller 未就绪,忽略 playSong');
      return;
    }
    const seq = ++this.playSeq;
    const task = this.playChain.then((): Promise<void> => this.runPlaySong(song, resumeFromMs, seq))
      .catch((e: Error): void => {
        hilog.error(DOMAIN, TAG, 'playSong chain error %{public}s', e.message);
      });
    this.playChain = task;
    await task;
  }

  private async runPlaySong(song: Song, resumeFromMs: number, seq: number): Promise<void> {
    if (seq !== this.playSeq) {
      return; // 已被更新的切曲请求取代,跳过本次 open
    }
    const prevSong = this.currentSong;
    const previousPlayedMs = prevSong !== null ? this.positionMs : 0;
    this.stopEngine();
    let target = this.chooseEngine(song);
    let info: EngineTrackInfo | null = null;
    // DSP/频谱/crossfade 设置先于 open 下发(0.23.0 修复:openTrack 依 crossfade 开关决定
    // 渲染格式 F32/整型——首曲 open 时设置未到会选整型直通,过渡永不触发且 decode 线程
    // 卡死 park 分支;提前下发保证首曲即 F32)
    if (target.getKind() === EngineKind.LOSSLESS) {
      this.applySongDsp(song);
    }
    try {
      info = await target.open(openTargetOf(song.path));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'engine %{public}d open fail: %{public}s', target.getKind(), (e as Error).message);
      if (seq !== this.playSeq) {
        target.stop();
        return;
      }
      if (target.getKind() === EngineKind.LOSSLESS) {
        this.losslessEngine.stop();
        target = this.systemEngine;
        try {
          info = await target.open(openTargetOf(song.path));
        } catch (e2) {
          hilog.error(DOMAIN, TAG, 'system engine fallback also fail %{public}s', (e2 as Error).message);
        }
      }
    }
    if (seq !== this.playSeq) {
      target.stop();
      return;
    }
    if (info === null) {
      this.isPlaying = false;
      this.syncSessionState();
      this.bumpPlayer();
      return;
    }
    // 每曲进度记忆(0.19.0):开档且无显式续播点时,先读记住位置再切换状态
    if (resumeFromMs === 0 && SettingsService.get().resumePerTrack && !(song.cueEndMs > song.cueStartMs)) {
      const saved = await Db.get().getTrackPos(song.id);
      if (seq !== this.playSeq) {
        target.stop();
        return;
      }
      if (saved > 5000 && (song.durationMs <= 0 || saved < song.durationMs - 5000)) {
        resumeFromMs = saved;
        hilog.info(DOMAIN, TAG, 'resume per track song=%{public}d at %{public}dms', song.id, saved);
      }
    }
    this.engine = target;
    this.engineKind = target.getKind();
    if (target.getKind() === EngineKind.LOSSLESS) {
      this.engineInfo = info.codec === 'dsd' && info.dsdRate > 0
        ? L($r('app.string.engine_dsd'), Math.round(info.dsdRate / 44100))
        : L($r('app.string.engine_lossless'), info.codec.toUpperCase(), info.bitDepth, info.sampleRate);
    } else {
      this.engineInfo = L($r('app.string.engine_system'));
    }
    this.currentSong = song;
    this.abStartMs = -1;
    this.abEndMs = -1;
    this.cueAdvancing = false;
    const cueStart = song.cueStartMs > 0 ? song.cueStartMs : 0;
    // CUE 分轨时长:末轨 cue_end_ms=-1(文件末尾,解析器语义)——区间时长已落在 duration_ms,
    // 兜底必须用 song.durationMs;用引擎 info.durationMs 会拿到整文件时长(实测 CueB 列表 0:16/播放 0:44 分裂,
    // recordPlay 灌水 44695ms)。cueEnd>cueStart 覆盖首轨(start=0,end=下轨起点)与中轨。
    if (cueStart > 0 || song.cueEndMs > 0) {
      this.durationMs = song.cueEndMs > cueStart ? song.cueEndMs - cueStart : song.durationMs;
    } else {
      this.durationMs = info.durationMs > 0 ? info.durationMs : song.durationMs;
    }
    this.positionMs = 0;
    const effectiveResume = cueStart + resumeFromMs;
    if (effectiveResume > 0) {
      target.seek(effectiveResume);
      this.positionMs = resumeFromMs;
    }
    // ReplayGain/PEQ/跳过静音/倍速/音量/声道平衡:按设置应用到本曲
    target.setSpeed(this.speed);
    target.setVolume(this.volume);
    target.setSkipSilence(SettingsService.get().skipSilence);
    target.setBalance(SettingsService.get().balancePct / 100, SettingsService.get().monoMode);
    target.play();
    this.isPlaying = true;
    // 上一曲统计与进度落库不阻塞新曲起播,避免额外 await 窗口引入切曲竞态
    if (prevSong !== null && previousPlayedMs > 10000 && prevSong.id !== song.id) {
      Db.get().recordPlay(prevSong.id, previousPlayedMs).catch((e: Error): void => {
        hilog.warn(DOMAIN, TAG, 'recordPlay fail %{public}s', e.message);
      });
    }
    if (prevSong !== null && prevSong.id !== song.id) {
      this.saveTrackPosOf(prevSong.id, previousPlayedMs); // 切曲前记上一曲进度(0.19.0)
    }
    this.ensureBgTask();
    this.syncSessionNowPlaying();
    this.syncSessionState();
    this.bumpPlayer();
    this.loadLyricsAsync(song);
    this.refreshGaplessPrefetch();
    hilog.info(DOMAIN, TAG, 'playSong [%{public}s] %{public}s via %{public}s', song.codec, song.displayTitle(),
      this.engineInfo);
  }

  // RG/EQ(含按曲目/按专辑覆盖)下发无损引擎;playSong 与 gapless/CUE 衔接共用
  // DSP/频谱/crossfade 设置下发(0.23.0 起无条件直推 losslessEngine 单例:
  // 系统引擎活 native 空闲时收设置无副作用,无损 openTrack 时按声明重应用;
  // 原 engineKind 守卫会让冷启动首曲的 pre-open 下发被吞,渲染格式退回整型直通)
  private applySongDsp(song: Song): void {
    const settings = SettingsService.get();
    if (settings.rgMode > 0) {
      this.losslessEngine.setReplayGain(song.rgTrackGain, song.rgTrackPeak > 0 ? song.rgTrackPeak : 1,
        song.rgAlbumGain, song.rgAlbumPeak > 0 ? song.rgAlbumPeak : 1, settings.rgMode);
    }
    this.losslessEngine.setPeq(settings.eqOn);
    if (settings.eqOn) {
      this.applyEqToEngine();
    }
    // 频谱开关随曲下发(0.23.0 修复 0.18.0 遗留:vizSetEnabled 此前仅在手动切换时下发,
    // 新装/重启后 native 侧恒关——频谱零能量呈虚线)
    this.losslessEngine.vizSetEnabled(settings.vizEnabled);
    // crossfade 设置随曲下发(0.23.0;时长/开关可能在上次打开后变化)
    this.losslessEngine.setCrossfade(settings.crossfadeOn, settings.crossfadeMs);
  }

  // 歌词按需加载(全异步 I/O 避免阻塞 UI 主线程):缓存 → 伴生 .lrc → 文件头内嵌 → LRCLIB(默认关)
  private loadLyricsAsync(song: Song): void {
    this.currentLyrics = '';
    this.lyricsLoadedFor = song.id;
    this.runLoadLyrics(song).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, 'loadLyricsAsync fail %{public}s', e.message);
    });
  }

  private async runLoadLyrics(song: Song): Promise<void> {
    const cached = await Db.get().getLyricsCache(song.id);
    if (this.lyricsLoadedFor !== song.id) {
      return;
    }
    if (cached.length > 0) {
      this.currentLyrics = cached;
      this.syncSessionNowPlaying();
      this.bumpPlayer();
      return;
    }
    // 伴生 .lrc(同目录同名;仅非 uri: 且文件名含扩展名时查找,避免无点路径误拼 ".lrc")
    if (!song.path.startsWith('uri:')) {
      const slash = song.path.lastIndexOf('/');
      const dot = song.path.lastIndexOf('.');
      if (dot > slash) {
        const sidecar = `${song.path.substring(0, dot)}.lrc`;
        let sf: fs.File | null = null;
        try {
          sf = await fs.open(openTargetOf(sidecar), fs.OpenMode.READ_ONLY);
          const sst = await fs.stat(sf.fd);
          const readLen = Math.min(sst.size, 512 * 1024);
          if (readLen > 0) {
            const sbuf = new ArrayBuffer(readLen);
            const n = await fs.read(sf.fd, sbuf);
            if (this.lyricsLoadedFor !== song.id) {
              return;
            }
            const sdec = new util.TextDecoder('utf-8');
            const lrcText = sdec.decodeToString(new Uint8Array(sbuf, 0, n));
            if (lrcText.trim().length > 0) {
              this.currentLyrics = lrcText;
              Db.get().putLyricsCache(song.id, lrcText);
              this.syncSessionNowPlaying();
              this.bumpPlayer();
              hilog.info(DOMAIN, TAG, 'lyrics from sidecar lrc song=%{public}d len=%{public}d', song.id, lrcText.length);
              return;
            }
          }
        } catch (e2) {
          // 无伴生文件:继续内嵌提取
        } finally {
          if (sf !== null) {
            try {
              fs.closeSync(sf);
            } catch (e3) {
            }
          }
        }
      }
    }
    if (this.lyricsLoadedFor !== song.id) {
      return;
    }
    // 文件头内嵌歌词(异步按需读入,上限 4MB,避免主线程同步分配/读取致切曲掉帧)
    let file: fs.File | null = null;
    try {
      file = await fs.open(openTargetOf(song.path), fs.OpenMode.READ_ONLY);
      const st = await fs.stat(file.fd);
      const readLen = Math.min(st.size, 4 * 1024 * 1024);
      if (readLen > 0) {
        const buf = new ArrayBuffer(readLen);
        const n = await fs.read(file.fd, buf);
        if (this.lyricsLoadedFor !== song.id) {
          return;
        }
        const text = extractLyricsFromHead(new Uint8Array(buf, 0, n));
        if (text.length > 0) {
          this.currentLyrics = text;
          Db.get().putLyricsCache(song.id, text);
          this.syncSessionNowPlaying();
          this.bumpPlayer();
          hilog.info(DOMAIN, TAG, 'lyrics extracted song=%{public}d len=%{public}d', song.id, text.length);
          return;
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'loadLyrics fail %{public}s', (e as Error).message);
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (e2) {
        }
      }
    }
    if (this.lyricsLoadedFor !== song.id) {
      return;
    }
    // 联网歌词(LRCLIB,默认关)
    if (SettingsService.get().onlineLyrics) {
      const lrc = await LrcLibClient.fetch(song.displayArtist(), song.displayTitle(), song.displayAlbum(), song.durationMs);
      if (this.lyricsLoadedFor !== song.id || lrc.length === 0) {
        return;
      }
      this.currentLyrics = lrc;
      Db.get().putLyricsCache(song.id, lrc);
      this.syncSessionNowPlaying();
      this.bumpPlayer();
      hilog.info(DOMAIN, TAG, 'lyrics from lrclib song=%{public}d len=%{public}d', song.id, lrc.length);
    }
  }

  private async onEngineEvent(ev: EngineEventData): Promise<void> {
    if (ev.kind === EngineEventKind.TRACK_END) {
      // 自动推进互斥:末轨 CUE 终点(cueAdvance)与引擎 EOF 在同一位置相遇时,第二发直接忽略
      // (实测引擎对个别 wav 报的时长偏大,EOF 可能落在 cueEnd 附近,单靠终点判据区分不可靠)
      if (this.autoAdvancing) {
        hilog.info(DOMAIN, TAG, 'track end ignored (auto advancing)');
        return;
      }
      this.autoAdvancing = true;
      hilog.info(DOMAIN, TAG, 'track end');
      try {
        if (this.currentSong !== null) {
          await Db.get().recordPlay(this.currentSong.id, this.durationMs);
          Db.get().clearTrackPos(this.currentSong.id); // 自然播完:清进度记忆(再播从头)
        }
        await this.autoNext();
      } finally {
        this.autoAdvancing = false;
      }
    } else if (ev.kind === EngineEventKind.GAPLESS_NEXT) {
      // native 已无缝交接解码器(引擎/renderer 未动),此处仅同步曲目状态
      await this.onGaplessAdvanced();
    } else if (ev.kind === EngineEventKind.INTERRUPT) {
      await this.onInterruptHint(ev.hint);
    } else if (ev.kind === EngineEventKind.ERROR) {
      hilog.error(DOMAIN, TAG, 'engine error %{public}s', ev.message);
      // 播放中错误:串行化并受 playSeq 保护地回退至系统引擎续播(先停无损引擎、补 cueStart、同步倍速/音量/AVSession)
      if (this.engine !== null && this.engine.getKind() === EngineKind.LOSSLESS && this.currentSong !== null) {
        const song = this.currentSong;
        const resumeAt = Math.max(0, this.positionMs);
        const seq = ++this.playSeq;
        hilog.warn(DOMAIN, TAG, 'lossless error → fallback to system at %{public}dms', resumeAt);
        const task = this.playChain.then(async (): Promise<void> => {
          if (seq !== this.playSeq) {
            return;
          }
          this.losslessEngine.clearNext();
          this.gaplessTargetIdx = -1;
          this.losslessEngine.stop();
          try {
            await this.systemEngine.open(openTargetOf(song.path));
            if (seq !== this.playSeq) {
              this.systemEngine.stop();
              return;
            }
            this.engine = this.systemEngine;
            this.engineKind = EngineKind.SYSTEM;
            this.engineInfo = L($r('app.string.engine_fallback'));
            const cueStart = song.cueStartMs > 0 ? song.cueStartMs : 0;
            const effectiveSeek = cueStart + resumeAt;
            if (effectiveSeek > 0) {
              this.systemEngine.seek(effectiveSeek);
            }
            this.systemEngine.setSpeed(this.speed);
            this.systemEngine.setVolume(this.volume);
            this.systemEngine.play();
            this.isPlaying = true;
            this.syncSessionNowPlaying();
            this.syncSessionState();
            this.bumpPlayer();
          } catch (e) {
            hilog.error(DOMAIN, TAG, 'fallback fail %{public}s', (e as Error).message);
            if (seq === this.playSeq) {
              this.isPlaying = false;
              this.syncSessionState();
              this.bumpPlayer();
            }
          }
        });
        this.playChain = task;
        await task;
      }
    } else if (ev.kind === EngineEventKind.SEEK_DONE) {
      // hint 为文件绝对位置:CUE 分轨要减 cueStart 换算成区间内位置(否则 seek 后进度条跳出区间,
      // 且 playSong 的 prevSong 补记拿到污染值——实测 recordPlay 27500)
      const s = this.currentSong;
      const cs = s !== null && s.cueStartMs > 0 ? s.cueStartMs : 0;
      this.positionMs = Math.max(0, ev.hint - cs);
      this.bumpPos();
      this.syncSessionState();
    } else if (ev.kind === EngineEventKind.UNDERRUN) {
      hilog.warn(DOMAIN, TAG, 'underrun');
    }
  }

  private async autoNext(): Promise<void> {
    const next = this.queue.nextIndex(true);
    if (next < 0) {
      // 播完停止
      this.isPlaying = false;
      this.positionMs = this.durationMs;
      this.stopEngine();
      this.syncSessionState();
      this.bumpPlayer();
      hilog.info(DOMAIN, TAG, 'queue end, stop');
      return;
    }
    const song = this.queue.songAt(next);
    this.queue.jumpTo(next);
    if (song !== null) {
      await this.playSong(song, 0);
    }
  }

  // ===== gapless(M3) =====

  // 预排下一曲:无损引擎 + 倍速为 1 + 自然推进可达下一曲时,提前把 fd 交给 native。
  // native 在当前曲 EOF 后交换解码器续填 ring,渲染无感;格式不一致时 openNext 返回 false 走普通路径。
  private refreshGaplessPrefetch(): void {
    this.losslessEngine.clearNext();
    this.gaplessTargetIdx = -1;
    if (this.engineKind !== EngineKind.LOSSLESS || this.engine === null || this.currentSong === null) {
      return;
    }
    if (this.speed !== 1.0) {
      return; // 倍速重采样游标跨曲不可拼接(native 侧同样防御)
    }
    if (this.queue.stopAfterCurrent) {
      return;
    }
    const cur = this.currentSong;
    const isCueRange = cur.cueEndMs > cur.cueStartMs; // 当前曲为 CUE 区间:终点走 cueAdvance,不预排
    if (isCueRange) {
      return;
    }
    const next = this.queue.nextIndex(true);
    if (next < 0) {
      return; // 队列尽头/受推进边界限制
    }
    if (next <= this.queue.locateCurrent()) {
      // 循环回绕(最后一首→第一首)不预排:swap 穿界通知与 end 事件在回绕边界竞态,
      // 会让 ArkTS 滞留旧曲(0.15.x 实测"最后一首播完卡住");回绕走普通 TRACK_END→autoNext
      return;
    }
    const song = this.queue.songAt(next);
    if (song === null) {
      return;
    }
    if (song.cueEndMs > song.cueStartMs || song.cueStartMs > 0) {
      return; // 下一曲是 CUE 区间(需要区间播放,交接后要走 cueAdvance 语义)
    }
    if (this.losslessEngine.openNext(openTargetOf(song.path))) {
      this.gaplessTargetIdx = next;
      hilog.info(DOMAIN, TAG, 'gapless prefetch idx=%{public}d', next);
    }
  }

  // native 无缝交接完成:同步曲目状态(引擎继续播,不重开)
  private async onGaplessAdvanced(): Promise<void> {
    const prev = this.currentSong;
    if (prev !== null) {
      await Db.get().recordPlay(prev.id, this.durationMs);
      Db.get().clearTrackPos(prev.id); // gapless 播完交接:上一曲清进度记忆
    }
    const nextIdx = this.gaplessTargetIdx >= 0 ? this.gaplessTargetIdx : this.queue.nextIndex(true);
    this.gaplessTargetIdx = -1;
    if (nextIdx < 0) {
      // 异常兜底:按普通路径处理
      hilog.warn(DOMAIN, TAG, 'gapless advanced but no target, stop');
      this.isPlaying = false;
      this.stopEngine();
      this.syncSessionState();
      this.bumpPlayer();
      return;
    }
    const song = this.queue.songAt(nextIdx);
    if (song === null) {
      this.isPlaying = false;
      this.stopEngine();
      this.syncSessionState();
      this.bumpPlayer();
      return;
    }
    this.queue.jumpTo(nextIdx);
    this.currentSong = song;
    this.abStartMs = -1;
    this.abEndMs = -1;
    this.durationMs = song.durationMs;
    this.positionMs = 0;
    // engineInfo:格式一致才 gapless,文案按新曲 spec 更新
    if (song.codec === 'dsd') {
      this.engineInfo = L($r('app.string.engine_dsd'), Math.round(song.sampleRate * 8 / 44100));
    } else {
      this.engineInfo = L($r('app.string.engine_lossless'), song.codec.toUpperCase(), song.bitDepth, song.sampleRate);
    }
    this.applySongDsp(song);
    this.syncSessionNowPlaying();
    this.syncSessionState();
    this.bumpPlayer();
    this.loadLyricsAsync(song);
    this.refreshGaplessPrefetch(); // 链式:继续预排下下曲
    hilog.info(DOMAIN, TAG, 'gapless advanced to [%{public}s]', song.displayTitle());
  }

  // CUE 区间终点衔接:同文件连续轨保引擎 seek 衔接(不重开);其余走普通切曲
  private cueAdvance(): void {
    if (this.cueAdvancing || this.autoAdvancing) {
      return; // seek 生效前 ticker 防重入;EOF 竞态由推进互斥吸收
    }
    this.cueAdvancing = true;
    this.autoAdvancing = true;
    const done = (): void => {
      this.cueAdvancing = false;
      this.autoAdvancing = false;
    };
    const next = this.queue.nextIndex(true);
    const cur = this.currentSong;
    const nextSong = next >= 0 ? this.queue.songAt(next) : null;
    if (cur !== null && nextSong !== null && nextSong.path === cur.path &&
      this.engineKind === EngineKind.LOSSLESS && this.engine !== null) {
      // 区间 gapless:同一解码文件内 seek 到下一轨起点,renderer 连续
      Db.get().clearTrackPos(cur.id); // CUE 区间播完:清进度记忆
      Db.get().recordPlay(cur.id, cur.cueEndMs - cur.cueStartMs).then((): void => {
        this.queue.jumpTo(next);
        this.currentSong = nextSong;
        this.abStartMs = -1;
        this.abEndMs = -1;
        this.durationMs = nextSong.cueEndMs > nextSong.cueStartMs
          ? nextSong.cueEndMs - nextSong.cueStartMs : nextSong.durationMs;
        this.positionMs = 0;
        this.engine?.seek(nextSong.cueStartMs);
        this.applySongDsp(nextSong);
        this.syncSessionNowPlaying();
        this.syncSessionState();
        this.bumpPlayer();
        this.loadLyricsAsync(nextSong);
        hilog.info(DOMAIN, TAG, 'cue advance(seek) to [%{public}s]', nextSong.displayTitle());
      }).then(done, done);
      return;
    }
    this.autoNext().then(done, done);
  }

  // ============ 对外控制 ============

  async playPause(): Promise<void> {
    if (this.currentSong === null) {
      // 未选曲:尝试从队列恢复
      const song = this.queue.currentSong();
      if (song !== null) {
        this.queue.jumpTo(this.queue.locateCurrent());
        await this.playSong(song, 0);
      }
      return;
    }
    if (this.engine === null) {
      const resumePos = this.positionMs > 0 ? this.positionMs : 0;
      await this.playSong(this.currentSong, resumePos);
      return;
    }
    if (this.isPlaying) {
      this.saveTrackPosOf(this.currentSong !== null ? this.currentSong.id : -1, this.positionMs);
      this.engine.pause();
      this.isPlaying = false;
    } else {
      this.engine.play();
      this.isPlaying = true;
    }
    this.pausedByInterrupt = false;
    this.syncSessionState();
    this.bumpPlayer();
  }

  async playNext(): Promise<void> {
    const next = this.queue.nextIndex(false);
    if (next < 0) {
      return;
    }
    const song = this.queue.songAt(next);
    this.queue.jumpTo(next);
    if (song !== null) {
      await this.playSong(song, 0);
    }
  }

  async playPrev(): Promise<void> {
    // 播放超过 3s:回到本曲开头(主流行为)
    if (this.positionMs > 3000 && this.currentSong !== null) {
      this.seekTo(0);
      return;
    }
    const prev = this.queue.prevIndex();
    if (prev < 0) {
      return;
    }
    const song = this.queue.songAt(prev);
    this.queue.jumpTo(prev);
    if (song !== null) {
      await this.playSong(song, 0);
    }
  }

  async playQueueIndex(orderIndex: number): Promise<void> {
    const song = this.queue.songAt(orderIndex);
    if (song === null) {
      return;
    }
    this.queue.jumpTo(orderIndex);
    await this.playSong(song, 0);
  }

  seekTo(ms: number): void {
    if (this.engine !== null) {
      const song = this.currentSong;
      const cueStart = song !== null && song.cueStartMs > 0 ? song.cueStartMs : 0;
      this.engine.seek(cueStart + ms);
      this.positionMs = ms;
      this.bumpPos();
    }
  }

  // EQ 曲线解析:按曲目覆盖 > 按专辑覆盖 > 全局(内置预设名或自定义 31 段)。
  // override 查询为异步,应用时校验仍处同一曲防切曲竞态。
  private applyEqToEngine(): void {
    const settings = SettingsService.get();
    const globalBands = settings.eqPreset === 'custom' && settings.eqBands.length === 31
      ? settings.eqBands : presetBands(settings.eqPreset);
    const song = this.currentSong;
    if (song === null) {
      this.applyEqBands(globalBands);
      return;
    }
    const songId = song.id;
    const albumTarget = `album:${song.albumArtist}\u0001${song.displayAlbum()}`;
    const applyResolved = (albumBands: number[] | null): Promise<void> => {
      return Db.get().getEqAssign(`song:${songId}`).then((songBands: number[] | null): void => {
        if (this.currentSong === null || this.currentSong.id !== songId) {
          return; // 已切曲,丢弃过期结果
        }
        const use = songBands !== null ? songBands : (albumBands !== null ? albumBands : globalBands);
        this.applyEqBands(use);
      });
    };
    Db.get().getEqAssign(albumTarget).then(applyResolved);
  }

  private applyEqBands(bands: number[]): void {
    const engine = this.losslessEngine;
    engine.setPeqBand(31, 0, 1000, 0, 1); // 重置全部为平坦
    for (let i = 0; i < 31 && i < bands.length; i++) {
      if (bands[i] !== 0) {
        engine.setPeqBand(i, 0, PEQ_FREQS[i], bands[i], 1.1);
      }
    }
  }

  private applyDspToEngine(): void {
    if (this.engineKind !== EngineKind.LOSSLESS || this.currentSong === null) {
      return;
    }
    const settings = SettingsService.get();
    this.applySongDsp(this.currentSong);
    this.losslessEngine.setSkipSilence(settings.skipSilence);
    // 设置变更即时生效:重新 openTrack 太重,P1 简化为下次切曲应用(PEQ 开关即时,曲线即时)
    hilog.info(DOMAIN, TAG, 'dsp settings applied rg=%{public}d eq=%{public}s skip=%{public}s',
      settings.rgMode, settings.eqOn ? settings.eqPreset : 'off', String(settings.skipSilence));
  }

  setRepeat(mode: RepeatMode): void {
    this.queue.setRepeat(mode);
    this.syncSessionLoopMode();
  }

  // ===== 倍速 / 音量 / A-B 重复 / 跳过静音 =====

  // 引擎音量 0~1:持久化 + 即时下发(渐弱恢复时用 restoreVolume 走内存值免重复落盘)
  async setVolume(v: number): Promise<void> {
    this.volume = Math.min(1.0, Math.max(0.0, v));
    await SettingsService.get().setPlayerVolume(this.volume);
    if (this.engine !== null) {
      this.engine.setVolume(this.volume);
    }
    hilog.info(DOMAIN, TAG, 'volume -> %{public}d', Math.round(this.volume * 100));
  }

  async setSpeed(v: number): Promise<void> {
    this.speed = Math.min(3.0, Math.max(0.25, v));
    await SettingsService.get().setPlaySpeed(this.speed);
    if (this.engine !== null) {
      this.engine.setSpeed(this.speed);
    }
    this.syncSessionState();
    this.bumpPlayer();
    this.refreshGaplessPrefetch(); // 倍速变化影响 gapless 有效性(≠1 禁用,回 1 恢复)
    hilog.info(DOMAIN, TAG, 'speed -> %{public}d', Math.round(this.speed * 100));
  }

  // A-B 重复:第一击记 A,第二击记 B,第三击取消。返回当前状态('off'|'a'|'ab')
  setAbPoint(): string {
    if (this.abStartMs < 0) {
      this.abStartMs = Math.max(0, this.positionMs);
      this.abEndMs = -1;
      this.bumpPlayer();
      return 'a';
    }
    if (this.abEndMs < 0) {
      const b = Math.max(0, this.positionMs);
      if (b <= this.abStartMs + 500) {
        // B 点太近:视为取消
        this.abStartMs = -1;
        this.abEndMs = -1;
        this.bumpPlayer();
        return 'off';
      }
      this.abEndMs = b;
      this.bumpPlayer();
      return 'ab';
    }
    this.abStartMs = -1;
    this.abEndMs = -1;
    this.bumpPlayer();
    return 'off';
  }

  abState(): string {
    if (this.abStartMs >= 0 && this.abEndMs > this.abStartMs) {
      return 'ab';
    }
    if (this.abStartMs >= 0) {
      return 'a';
    }
    return 'off';
  }

  async toggleSkipSilence(): Promise<void> {
    await this.setSkipSilenceOn(!SettingsService.get().skipSilence);
  }

  // 绝对置位(Toggle 直控;0.24.0 抽出)
  async setSkipSilenceOn(on: boolean): Promise<void> {
    if (SettingsService.get().skipSilence === on) {
      return;
    }
    await SettingsService.get().setSkipSilence(on);
    if (this.engineKind === EngineKind.LOSSLESS && this.engine !== null) {
      this.engine.setSkipSilence(on);
    }
    this.bumpPlayer();
  }

  isSkipSilenceOn(): boolean {
    return SettingsService.get().skipSilence;
  }

  // ===== 频谱可视化(0.18.0) =====
  // 开关持久化;轮询仅在播放页可见 + 播放中 + 无损引擎时有数据(其余返回 null)。
  async toggleViz(): Promise<void> {
    await this.setVizEnabled(!SettingsService.get().vizEnabled);
  }

  // 绝对置位(Toggle 直控;0.24.0 抽出):与当前态一致时幂等跳过
  async setVizEnabled(on: boolean): Promise<void> {
    if (SettingsService.get().vizEnabled === on) {
      return;
    }
    await SettingsService.get().setVizEnabled(on);
    this.losslessEngine.vizSetEnabled(on); // 系统引擎态下开关仅影响下次无损播放
    this.bumpPlayer();
  }

  vizOn(): boolean {
    return SettingsService.get().vizEnabled;
  }

  // 30fps 轮询入口(播放页 VizView 调):无损引擎返回最新快照,系统引擎 null
  vizPoll(): NativeVizResult | null {
    if (this.engineKind !== EngineKind.LOSSLESS) {
      return null;
    }
    const r = this.losslessEngine.vizPoll();
    return r.ok ? r : null;
  }

  // ===== 声道平衡 / 单声道(0.18.0) =====
  // 持久化 + 即时下发(系统引擎 no-op,由 IAudioEngine 契约兜底)
  async setBalance(pct: number, mono: boolean): Promise<void> {
    await SettingsService.get().setBalance(pct, mono);
    this.engine?.setBalance(pct / 100, mono);
  }

  // ===== crossfade 淡入淡出(0.23.0) =====
  // 持久化 + 即时下发;native 在当前曲解码 EOF 且预排有效时发起重叠混音
  async setCrossfade(on: boolean, ms: number): Promise<void> {
    await SettingsService.get().setCrossfade(on, ms);
    this.engine?.setCrossfade(on, ms);
  }

  // ReplayGain 扫描通道(AnalysisService 用;无损引擎独有,系统引擎格式不支持)
  async analyzeFdForScan(fd: number): Promise<NativeAnalyzeResult> {
    return this.losslessEngine.analyzeFd(fd);
  }

  // 波形包络通道(0.19.0 波形进度条;flac/wav;fd 在 promise 完成前保持有效)
  async envelopeFor(fd: number, buckets: number): Promise<Float32Array | null> {
    const r = await this.losslessEngine.envelopeFd(fd, buckets);
    return r.ok ? r.data : null;
  }

  // ===== 每曲进度记忆(0.19.0,设置 resumePerTrack) =====
  // 写点:暂停/切曲/断连/睡眠到点(>5s 才记);清点:自然播完(再播从头)。
  private saveTrackPosOf(songId: number, posMs: number): void {
    if (songId <= 0 || !SettingsService.get().resumePerTrack || posMs < 5000) {
      return;
    }
    Db.get().saveTrackPos(songId, Math.round(posMs)).then((): void => {
      hilog.debug(DOMAIN, TAG, 'track pos saved song=%{public}d pos=%{public}d', songId, Math.round(posMs));
    });
  }

  // 扫描完成后即时重应用 DSP(正在播放曲目用新增益)
  reapplyCurrentDsp(): void {
    this.applyDspToEngine();
  }

  toggleFavorite(): void {
    if (this.currentSong === null) {
      return;
    }
    this.toggleFavoriteFor(this.currentSong.id);
  }

  toggleFavoriteFor(songId: number): void {
    const fav = !LibraryStore.get().isFavorite(songId);
    LibraryStore.get().setFavorite(songId, fav).then((): void => {
      hilog.info(DOMAIN, TAG, 'favorite song=%{public}d -> %{public}s', songId, fav ? 'on' : 'off');
      // 收藏落库后即时回报 AVSession(状态栏/控制中心红心同步);切到该曲时才生效
      if (this.currentSong !== null && this.currentSong.id === songId) {
        this.syncSessionState();
      }
    });
  }

  // ============ AVSession ============

  private async initAvSession(ctx: common.UIAbilityContext): Promise<void> {
    try {
      this.session = await avSession.createAVSession(ctx, 'timbrava_player', 'audio');
      const s = this.session;
      s.on('play', (): void => {
        this.playPause();
      });
      s.on('pause', (): void => {
        if (this.isPlaying) {
          this.playPause();
        }
      });
      s.on('playNext', (): void => {
        this.playNext();
      });
      s.on('playPrevious', (): void => {
        this.playPrev();
      });
      s.on('seek', (time: number): void => {
        this.seekTo(time);
      });
      s.on('setLoopMode', (mode: avSession.LoopMode): void => {
        const map: RepeatMode = mode === avSession.LoopMode.LOOP_MODE_SINGLE ? RepeatMode.ONE
          : mode === avSession.LoopMode.LOOP_MODE_LIST ? RepeatMode.ALL : RepeatMode.OFF;
        this.setRepeat(map);
      });
      s.on('toggleFavorite', (assetId: string): void => {
        const id = parseInt(assetId, 10);
        if (!Number.isNaN(id)) {
          this.toggleFavoriteFor(id);
        }
      });
      await s.activate();
      // 24-6:显式声明后台播放模式,规范后台行为(音乐类语义=允许后台播放)
      await s.setBackgroundPlayMode(avSession.BackgroundPlayMode.ENABLE_BACKGROUND_PLAY);
      hilog.info(DOMAIN, TAG, 'avsession activated');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'avsession init fail %{public}s', (e as Error).message);
    }
  }

  private syncSessionNowPlaying(): void {
    const s = this.session;
    const song = this.currentSong;
    if (s === null || song === null) {
      return;
    }
    const meta: avSession.AVMetadata = {
      assetId: String(song.id),
      title: song.displayTitle(),
      artist: song.displayArtist(),
      album: song.displayAlbum(),
      duration: this.durationMs
    };
    if (song.artPath.length > 0) {
      meta.mediaImage = song.artPath;
    }
    // 桌面歌词(P2):带 LRC 原文,系统侧渲染
    if (this.currentLyrics.length > 0) {
      meta.lyric = this.currentLyrics;
    }
    s.setAVMetadata(meta).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, 'setAVMetadata fail %{public}s', e.message);
    });
    // 队列(上限 30 条,锁屏展示)
    const items: avSession.AVQueueItem[] = [];
    const start = Math.max(0, this.queue.currentOrderIndex - 5);
    const end = Math.min(this.queue.list.length, start + 30);
    for (let i = start; i < end; i++) {
      const qSong = this.queue.songAt(i);
      if (qSong === null) {
        continue;
      }
      const desc: avSession.AVMediaDescription = {
        assetId: String(qSong.id),
        title: qSong.displayTitle(),
        artist: qSong.displayArtist()
      };
      const item: avSession.AVQueueItem = { itemId: qSong.id, description: desc };
      items.push(item);
    }
    if (items.length > 0) {
      s.setAVQueueTitle(song.displayAlbum());
      s.setAVQueueItems(items).catch((e: Error): void => {
        hilog.warn(DOMAIN, TAG, 'setAVQueueItems fail %{public}s', e.message);
      });
    }
  }

  private syncSessionState(): void {
    const s = this.session;
    if (s === null) {
      return;
    }
    const pos: avSession.PlaybackPosition = { elapsedTime: this.positionMs, updateTime: Date.now() };
    const state: avSession.AVPlaybackState = {
      state: this.isPlaying ? avSession.PlaybackState.PLAYBACK_STATE_PLAY : avSession.PlaybackState.PLAYBACK_STATE_PAUSE,
      position: pos,
      speed: this.speed,
      // 收藏态上报:控制中心/状态栏媒体卡片的红心按钮依此渲染与置灰;漏报则收藏按钮不可操作
      isFavorite: this.currentSong !== null && LibraryStore.get().isFavorite(this.currentSong.id)
    };
    s.setAVPlaybackState(state).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, 'setAVPlaybackState fail %{public}s', e.message);
    });
  }

  private syncSessionLoopMode(): void {
    const s = this.session;
    if (s === null) {
      return;
    }
    const loop: avSession.LoopMode = this.queue.repeat === RepeatMode.ONE ? avSession.LoopMode.LOOP_MODE_SINGLE
      : this.queue.repeat === RepeatMode.ALL ? avSession.LoopMode.LOOP_MODE_LIST : avSession.LoopMode.LOOP_MODE_SEQUENCE;
    const state: avSession.AVPlaybackState = { loopMode: loop };
    s.setAVPlaybackState(state).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, 'setAVPlaybackState loopMode fail %{public}s', e.message);
    });
  }

  // ============ 音频焦点 ============

  private initAudioFocus(): void {
    try {
      const audioManager = audio.getAudioManager();
      const sessionManager = audioManager.getSessionManager();
      // 焦点中断经引擎事件(AVPlayer audioInterrupt / native renderer interrupt)上报
      sessionManager.activateAudioSession({ concurrencyMode: audio.AudioConcurrencyMode.CONCURRENCY_DEFAULT })
        .then((): void => {
          hilog.info(DOMAIN, TAG, 'audio session activated');
        })
        .catch((e: Error): void => {
          hilog.warn(DOMAIN, TAG, 'activateAudioSession fail %{public}s', e.message);
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'initAudioFocus fail %{public}s', (e as Error).message);
    }
  }

  private async onInterruptHint(hint: number): Promise<void> {
    // INTERRUPT_HINT: 0 NONE 1 RESUME 2 PAUSE 3 STOP 4 DUCK 5 UNDUCK
    if (hint === 2 || hint === 3) {
      if (this.isPlaying) {
        this.pausedByInterrupt = true;
        this.saveTrackPosOf(this.currentSong !== null ? this.currentSong.id : -1, this.positionMs);
        this.engine?.pause();
        this.isPlaying = false;
        this.syncSessionState();
        this.bumpPlayer();
        hilog.info(DOMAIN, TAG, 'interrupt pause');
      }
    } else if (hint === 1) {
      if (this.pausedByInterrupt && SettingsService.get().resumeAfterInterrupt) {
        this.engine?.play();
        this.isPlaying = true;
        this.pausedByInterrupt = false;
        this.syncSessionState();
        this.bumpPlayer();
        hilog.info(DOMAIN, TAG, 'interrupt resume');
      }
    }
    // DUCK/UNDUCK 由系统压音,不处理
  }

  // ============ 设备断开暂停 ============

  private initDeviceListener(ctx: common.UIAbilityContext): void {
    try {
      const routing = audio.getAudioManager().getRoutingManager();
      routing.on('deviceChange', audio.DeviceFlag.OUTPUT_DEVICES_FLAG,
        (action: audio.DeviceChangeAction): void => {
          if (action.type !== audio.DeviceChangeType.DISCONNECT) {
            return;
          }
          let relevant = false;
          let isBt = false;
          for (const d of action.deviceDescriptors) {
            if (BT_TYPES.indexOf(d.deviceType) >= 0) {
              relevant = true;
              isBt = true;
              hilog.info(DOMAIN, TAG, 'output device disconnected bt type=%{public}d', d.deviceType);
            } else if (WIRED_TYPES.indexOf(d.deviceType) >= 0) {
              relevant = true;
              hilog.info(DOMAIN, TAG, 'output device disconnected wired type=%{public}d', d.deviceType);
            }
          }
          if (!relevant || !this.isPlaying) {
            return;
          }
          const settings = SettingsService.get();
          if ((isBt && settings.pauseOnBtOff) || (!isBt && settings.pauseOnHeadphoneOff)) {
            this.saveTrackPosOf(this.currentSong !== null ? this.currentSong.id : -1, this.positionMs);
            this.engine?.pause();
            this.isPlaying = false;
            this.syncSessionState();
            this.bumpPlayer();
            hilog.info(DOMAIN, TAG, 'device disconnect → pause');
          }
        });
      hilog.info(DOMAIN, TAG, 'device listener ok');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'initDeviceListener fail %{public}s', (e as Error).message);
    }
  }

  // ============ 后台连续任务 ============

  private async ensureBgTask(): Promise<void> {
    if (this.bgTaskRunning || this.ctx === null) {
      return;
    }
    try {
      const want: Want = { bundleName: 'com.march.timbrava', abilityName: 'EntryAbility' };
      const waParam: wantAgent.WantAgentInfo = {
        wants: [want],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0
      };
      const wa: WantAgent = await wantAgent.getWantAgent(waParam);
      await backgroundTaskManager.startBackgroundRunning(this.ctx,
        backgroundTaskManager.BackgroundMode.AUDIO_PLAYBACK, wa);
      this.bgTaskRunning = true;
      hilog.info(DOMAIN, TAG, 'background task started');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'startBackgroundRunning fail %{public}s', (e as Error).message);
    }
  }

  setSleepTimer(minutes: number): void {
    if (minutes <= 0) {
      this.sleepAtMs = 0;
      hilog.info(DOMAIN, TAG, 'sleep timer cancelled');
    } else {
      this.sleepAtMs = Date.now() + minutes * 60000;
      hilog.info(DOMAIN, TAG, 'sleep timer set %{public}dmin', minutes);
    }
    AppStorage.setOrCreate('sleepVer', (AppStorage.get<number>('sleepVer') ?? 0) + 1);
  }

  // ============ 服务卡片推送(M5) ============
  // formId 由 EntryFormAbility 持久化在 RDB(跨进程);每次推送前按需刷新列表,支持运行中新添卡片即时收推。
  private cardPushTimer: number = -1;
  private cardFormIds: string[] = [];
  private cardFormIdsLoadedAt: number = 0;

  private pushCardThrottled(): void {
    if (this.cardPushTimer >= 0) {
      return;
    }
    this.cardPushTimer = setTimeout((): void => {
      this.cardPushTimer = -1;
      this.pushCardNow();
    }, 600) as number;
  }

  private pushCardNow(): void {
    const now = Date.now();
    if (now - this.cardFormIdsLoadedAt > 5000) {
      this.cardFormIdsLoadedAt = now;
      Db.get().getSetting('cardFormIds', '').then((raw: string): void => {
        this.cardFormIds = raw.length > 0 ? raw.split(',').filter((s: string): boolean => s.length > 0) : [];
        this.sendCardUpdate();
      }).catch((): void => {
      });
      return;
    }
    this.sendCardUpdate();
  }

  private sendCardUpdate(): void {
    if (this.cardFormIds.length === 0) {
      return;
    }
    const song = this.currentSong;
    const data: Record<string, Object> = {
      'title': song !== null ? song.displayTitle() : '',
      'artist': song !== null ? song.displayArtist() : '',
      'playing': this.isPlaying,
      'hasSong': song !== null
    };
    const fb = formBindingData.createFormBindingData(data);
    for (const id of this.cardFormIds) {
      formProvider.updateForm(id, fb).catch((e: Error): void => {
        hilog.warn(DOMAIN, TAG, 'updateForm %{public}s fail %{public}s', id, e.message);
      });
    }
  }

  sleepRemainMin(): number {
    if (this.sleepAtMs <= 0) {
      return 0;
    }
    return Math.max(0, Math.ceil((this.sleepAtMs - Date.now()) / 60000));
  }

  persistAll(): void {
    this.queue.persistNow(this.positionMs);
  }

  async shutdown(): Promise<void> {
    if (this.ticker >= 0) {
      clearInterval(this.ticker);
      this.ticker = -1;
    }
    LiveViewService.get().stop();
    this.queue.persistNow(this.positionMs);
    this.stopEngine();
    if (this.session !== null) {
      try {
        await this.session.destroy();
      } catch (e) {
      }
      this.session = null;
    }
    if (this.bgTaskRunning && this.ctx !== null) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(this.ctx);
      } catch (e) {
      }
      this.bgTaskRunning = false;
    }
    this.systemEngine.release();
    this.losslessEngine.release();
    hilog.info(DOMAIN, TAG, 'shutdown done');
  }
}

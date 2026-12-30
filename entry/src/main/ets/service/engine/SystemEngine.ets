// SystemEngine:AVPlayer 封装(兜底引擎,格式覆盖广)。
// 单实例复用:reset → url → prepared → play;completed 状态驱动下一曲。
import { media } from '@kit.MediaKit';
import { audio } from '@kit.AudioKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { IAudioEngine, EngineKind, EngineTrackInfo, EngineEventData, EngineEventKind, EngineEventCb } from './EngineTypes';
import { openTargetOf } from '../../common/PathUtil';

const TAG = '[Timbrava][SysEngine]';
const DOMAIN = 0x0001;

export class SystemEngine implements IAudioEngine {
  private player: media.AVPlayer | null = null;
  private fd: number = -1;
  private cb: EngineEventCb | null = null;
  private state: string = 'idle';
  private curUri: string = '';
  private durationMs: number = 0;
  private lastPosMs: number = 0;
  private seekTargetMs: number = -1;
  private lastSpeed: number = 1.0;
  private lastVolume: number = 1.0; // 0.14.0 播放页音量条:开新曲 prepared 后重放

  getKind(): EngineKind {
    return EngineKind.SYSTEM;
  }

  setEventCb(cb: EngineEventCb): void {
    this.cb = cb;
  }

  available(): boolean {
    return true;
  }

  private async ensurePlayer(): Promise<media.AVPlayer> {
    if (this.player !== null) {
      return this.player;
    }
    const p = await media.createAVPlayer();
    p.on('stateChange', (state: string, reason: media.StateChangeReason) => {
      hilog.info(DOMAIN, TAG, 'state %{public}s reason=%{public}d', state, reason);
      this.state = state;
      if (state === 'completed') {
        this.emit(EngineEventKind.TRACK_END, 0, 'completed');
      } else if (state === 'error') {
        this.emit(EngineEventKind.ERROR, 0, 'avplayer error state');
      } else if (state === 'prepared') {
        this.durationMs = p.duration > 0 ? p.duration : this.durationMs;
        if (this.seekTargetMs > 0) {
          try {
            p.seek(this.seekTargetMs, media.SeekMode.SEEK_PREV_SYNC);
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'pending seek fail %{public}s', (e as Error).message);
          }
          this.seekTargetMs = -1;
        }
      }
    });
    p.on('timeUpdate', (time: number) => {
      this.lastPosMs = time;
    });
    p.on('durationUpdate', (duration: number) => {
      this.durationMs = duration;
    });
    p.on('seekDone', (pos: number) => {
      this.lastPosMs = pos;
      this.emit(EngineEventKind.SEEK_DONE, pos, 'seekDone');
    });
    p.on('audioInterrupt', (event: audio.InterruptEvent) => {
      hilog.info(DOMAIN, TAG, 'interrupt type=%{public}d force=%{public}d hint=%{public}d',
        event.eventType, event.forceType, event.hintType);
      this.emit(EngineEventKind.INTERRUPT, event.hintType, 'avplayer interrupt');
    });
    p.on('error', (err: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'avplayer error %{public}d %{public}s', err.code, err.message);
      this.emit(EngineEventKind.ERROR, err.code, err.message);
    });
    this.player = p;
    return p;
  }

  private emit(kind: EngineEventKind, hint: number, msg: string): void {
    if (this.cb !== null) {
      this.cb(new EngineEventData(kind, hint, msg));
    }
  }

  async open(uri: string): Promise<EngineTrackInfo> {
    uri = openTargetOf(uri); // 库键可能带 'uri:' 前缀(picker 授权根)
    // 立即清零上一曲残留状态,避免切曲初期 ticker 误读旧进度触发 CUE 提前切轨或 A-B 回跳
    this.lastPosMs = 0;
    this.durationMs = 0;
    this.seekTargetMs = -1;
    const p = await this.ensurePlayer();
    // 复用实例:先 reset 回 idle,无论是否抛错都确保关闭旧 fd
    if (this.state !== 'idle') {
      try {
        await p.reset();
      } finally {
        this.closeFd();
        this.state = 'idle';
      }
    } else {
      this.closeFd();
    }
    this.curUri = uri;
    try {
      const f = await fs.open(uri, fs.OpenMode.READ_ONLY);
      this.fd = f.fd;
      p.url = `fd://${this.fd}`;
      // url 设置是异步迁移,必须等 initialized 事件再 prepare;遇 error/released 立即早退
      const waitInit = async (): Promise<void> => {
        for (let i = 0; i < 50; i++) {
          if (this.state === 'initialized') {
            return;
          }
          if (this.state === 'error' || this.state === 'released') {
            throw new Error(`avplayer entered ${this.state} while initializing`);
          }
          await new Promise<void>((r: () => void) => setTimeout(r, 20));
        }
        throw new Error('timeout waiting initialized state');
      };
      await waitInit();
      await p.prepare();
      this.durationMs = p.duration > 0 ? p.duration : 0;
      // 恢复倍速(prepared 态才可设)
      if (this.lastSpeed !== 1.0) {
        this.applySpeed(this.lastSpeed);
      }
      this.applyVolume(this.lastVolume);
      hilog.info(DOMAIN, TAG, 'open ok dur=%{public}d uri_len=%{public}d', this.durationMs, uri.length);
      const info = new EngineTrackInfo();
      info.durationMs = this.durationMs;
      info.codec = '';
      return info;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'open fail %{public}s', (e as Error).message);
      this.closeFd();
      throw e as Error;
    }
  }

  play(): void {
    if (this.player !== null && (this.state === 'prepared' || this.state === 'paused' || this.state === 'completed')) {
      this.player.play().then(() => {
        hilog.info(DOMAIN, TAG, 'play ok');
      }).catch((e: BusinessError) => {
        hilog.error(DOMAIN, TAG, 'play fail %{public}s', e.message);
      });
    }
  }

  pause(): void {
    if (this.player !== null && this.state === 'playing') {
      this.player.pause().catch((e: BusinessError) => {
        hilog.error(DOMAIN, TAG, 'pause fail %{public}s', e.message);
      });
    }
  }

  stop(): void {
    this.lastPosMs = 0;
    this.seekTargetMs = -1;
    if (this.player !== null && (this.state === 'playing' || this.state === 'paused' || this.state === 'prepared')) {
      this.player.stop().catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'stop fail %{public}s', e.message);
      });
    }
  }

  seek(ms: number): void {
    if (this.player === null) {
      return;
    }
    if (this.state === 'prepared' || this.state === 'playing' || this.state === 'paused' || this.state === 'completed') {
      try {
        this.player.seek(ms, media.SeekMode.SEEK_PREV_SYNC);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'seek fail %{public}s', (e as Error).message);
      }
    } else {
      this.seekTargetMs = ms; // prepared 后补
    }
  }

  getPositionMs(): number {
    return this.lastPosMs;
  }

  getDurationMs(): number {
    return this.durationMs;
  }

  // float 倍速 → 最近 AVPlayer 档位(KB:无 2.5x;档位 0.125~3.0)
  private static readonly SPEED_STEPS: number[] = [0.125, 0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 3.0];

  private static toPlaybackSpeed(v: number): media.PlaybackSpeed {
    const steps = SystemEngine.SPEED_STEPS;
    let best = 1.0;
    let bestDiff = Number.MAX_VALUE;
    for (const s of steps) {
      const d = Math.abs(s - v);
      if (d < bestDiff) {
        bestDiff = d;
        best = s;
      }
    }
    if (best === 0.125) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_125_X;
    }
    if (best === 0.25) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_25_X;
    }
    if (best === 0.5) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_50_X;
    }
    if (best === 0.75) {
      return media.PlaybackSpeed.SPEED_FORWARD_0_75_X;
    }
    if (best === 1.25) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_25_X;
    }
    if (best === 1.5) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_50_X;
    }
    if (best === 1.75) {
      return media.PlaybackSpeed.SPEED_FORWARD_1_75_X;
    }
    if (best === 2.0) {
      return media.PlaybackSpeed.SPEED_FORWARD_2_00_X;
    }
    if (best === 3.0) {
      return media.PlaybackSpeed.SPEED_FORWARD_3_00_X;
    }
    return media.PlaybackSpeed.SPEED_FORWARD_1_00_X;
  }

  private applySpeed(v: number): void {
    const p = this.player;
    if (p === null) {
      return;
    }
    if (this.state === 'prepared' || this.state === 'playing' || this.state === 'paused') {
      try {
        p.setSpeed(SystemEngine.toPlaybackSpeed(v));
        hilog.info(DOMAIN, TAG, 'speed -> %{public}d', Math.round(v * 100));
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setSpeed fail %{public}s', (e as Error).message);
      }
    }
  }

  setSpeed(speed: number): void {
    this.lastSpeed = speed;
    this.applySpeed(speed);
  }

  private applyVolume(v: number): void {
    const p = this.player;
    if (p === null) {
      return;
    }
    if (this.state === 'prepared' || this.state === 'playing' || this.state === 'paused') {
      try {
        p.setVolume(v);
        hilog.info(DOMAIN, TAG, 'volume -> %{public}d', Math.round(v * 100));
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'setVolume fail %{public}s', (e as Error).message);
      }
    }
  }

  setVolume(v: number): void {
    this.lastVolume = Math.min(1.0, Math.max(0.0, v));
    this.applyVolume(this.lastVolume);
  }

  setSkipSilence(on: boolean): void {
    // 系统引擎不支持,静默忽略
  }

  setCrossfade(on: boolean, ms: number): void {
    // 系统引擎(AVPlayer)无重叠混音能力,静默忽略(设置页有"仅无损引擎生效"说明)
  }

  setBalance(balance: number, mono: boolean): void {
    // 系统引擎(AVPlayer)无逐声道增益 API,静默忽略(专业页有"仅无损引擎生效"说明)
  }

  release(): void {
    this.lastPosMs = 0;
    this.durationMs = 0;
    this.seekTargetMs = -1;
    this.state = 'released';
    if (this.player !== null) {
      this.player.release().catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'release fail %{public}s', e.message);
      });
      this.player = null;
    }
    this.closeFd();
  }

  private closeFd(): void {
    if (this.fd >= 0) {
      try {
        fs.closeSync(this.fd);
      } catch (e) {
      }
      this.fd = -1;
    }
  }
}

// 设置服务:app_settings KV + AppStorage token 同步(页面 @StorageProp 绑定)。
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from '../data/Db';

const TAG = '[Timbrava][Settings]';

// 设置变更 → 无损引擎 DSP 重应用(避免 SettingsService 反向依赖引擎层)
export class PlayerBridge {
  static onDspChanged: (() => void) | null = null;

  static notifyDspChanged(): void {
    if (PlayerBridge.onDspChanged !== null) {
      PlayerBridge.onDspChanged();
    }
  }
}
const DOMAIN = 0x0001;

export class ThemeMode {
  static readonly SYSTEM: string = 'system';
  static readonly LIGHT: string = 'light';
  static readonly DARK: string = 'dark';
}

export class SettingsService {
  private static instance: SettingsService | null = null;
  static get(): SettingsService {
    if (SettingsService.instance === null) {
      SettingsService.instance = new SettingsService();
    }
    return SettingsService.instance;
  }

  // 内存快照(权威)
  themeMode: string = ThemeMode.SYSTEM;
  losslessEngine: boolean = true;
  pauseOnHeadphoneOff: boolean = true;
  pauseOnBtOff: boolean = true;
  resumeAfterInterrupt: boolean = true;
  rgMode: number = 0;          // 0 off 1 track 2 album
  eqOn: boolean = false;
  eqPreset: string = 'flat';
  eqBands: number[] = [];      // 自定义 31 段增益(dB;空数组=全平)
  skipSilence: boolean = false;
  playSpeed: number = 1.0;     // 0.25~3.0
  onlineLyrics: boolean = false; // LRCLIB 联网歌词(默认关,#38 零联网定位)
  playerSkin: string = 'standard'; // standard 大封面 | minimal 极简 | immersive 沉浸模糊(#0.14.0)
  playerVolume: number = 1.0;    // 引擎音量 0~1(0.14.0 播放页音量条)
  vizEnabled: boolean = true;    // 频谱可视化(0.18.0;仅播放页打开+无损引擎+播放中轮询,其余时刻零开销)
  waveEnabled: boolean = true;   // 波形进度条(0.19.0;0.25.0 起可关,关=播放页波形区彻底移除且不再解码包络)
  balancePct: number = 0;        // 声道平衡 -100~100(0.18.0;负偏左/正偏右,仅无损引擎)
  monoMode: boolean = false;     // 单声道合并(0.18.0;仅无损引擎)
  resumePerTrack: boolean = false; // 每曲进度记忆(0.19.0;有声书/播客场景,默认关)
  dblTapFav: boolean = true;     // 双击封面收藏(0.20.0;默认开,可关防误触)
  smartShuffle: boolean = false; // 智能随机·减少重复(0.21.0;近期已播降权,默认关)
  crossfadeOn: boolean = false;  // crossfade 淡入淡出(0.23.0;默认关,仅无损引擎)
  crossfadeMs: number = 6000;    // 过渡时长 ms(500~12000)

  private loaded: boolean = false;

  private token(name: string, value: string | number | boolean): void {
    AppStorage.setOrCreate(name, value);
  }

  async load(force: boolean = false): Promise<void> {
    if ((this.loaded && !force) || !Db.get().ready()) {
      return;
    }
    const db = Db.get();
    this.themeMode = await db.getSetting('themeMode', ThemeMode.SYSTEM);
    if (this.themeMode === 'black') {
      this.themeMode = ThemeMode.DARK; // 纯黑选项已移除,旧值迁移为深色
    }
    this.losslessEngine = (await db.getSetting('losslessEngine', '1')) === '1';
    this.pauseOnHeadphoneOff = (await db.getSetting('pauseOnHeadphoneOff', '1')) === '1';
    this.pauseOnBtOff = (await db.getSetting('pauseOnBtOff', '1')) === '1';
    this.resumeAfterInterrupt = (await db.getSetting('resumeAfterInterrupt', '1')) === '1';
    this.rgMode = parseInt(await db.getSetting('rgMode', '0'), 10);
    if (Number.isNaN(this.rgMode)) {
      this.rgMode = 0;
    }
    this.eqOn = (await db.getSetting('eqOn', '0')) === '1';
    this.eqPreset = await db.getSetting('eqPreset', 'flat');
    this.eqBands = Db.parseBands(await db.getSetting('eqBands', '[]'));
    this.skipSilence = (await db.getSetting('skipSilence', '0')) === '1';
    const sp = parseFloat(await db.getSetting('playSpeed', '1.0'));
    this.playSpeed = Number.isFinite(sp) && sp >= 0.25 && sp <= 3.0 ? sp : 1.0;
    this.onlineLyrics = (await db.getSetting('onlineLyrics', '0')) === '1';
    const skin = await db.getSetting('playerSkin', 'standard');
    this.playerSkin = skin === 'minimal' || skin === 'immersive' ? skin : 'standard';
    const vol = parseFloat(await db.getSetting('playerVolume', '1.0'));
    this.playerVolume = Number.isFinite(vol) && vol >= 0 && vol <= 1 ? vol : 1.0;
    this.vizEnabled = (await db.getSetting('vizEnabled', '1')) === '1';
    this.waveEnabled = (await db.getSetting('waveEnabled', '1')) === '1';
    const bal = parseFloat(await db.getSetting('balancePct', '0'));
    this.balancePct = Number.isFinite(bal) && bal >= -100 && bal <= 100 ? bal : 0;
    this.monoMode = (await db.getSetting('monoMode', '0')) === '1';
    this.resumePerTrack = (await db.getSetting('resumePerTrack', '0')) === '1';
    this.dblTapFav = (await db.getSetting('dblTapFav', '1')) === '1';
    this.smartShuffle = (await db.getSetting('smartShuffle', '0')) === '1';
    this.crossfadeOn = (await db.getSetting('crossfadeOn', '0')) === '1';
    const cfm = parseFloat(await db.getSetting('crossfadeMs', '6000'));
    this.crossfadeMs = Number.isFinite(cfm) && cfm >= 500 && cfm <= 12000 ? cfm : 6000;
    this.loaded = true;
    this.syncTokens();
    hilog.info(DOMAIN, TAG, 'settings loaded');
  }

  syncTokens(): void {
    this.token('prefThemeMode', this.themeMode);
    this.token('prefLossless', this.losslessEngine);
    this.token('prefPauseHeadphone', this.pauseOnHeadphoneOff);
    this.token('prefPauseBt', this.pauseOnBtOff);
    this.token('prefResumeInterrupt', this.resumeAfterInterrupt);
    this.token('prefRgMode', this.rgMode);
    this.token('prefEqOn', this.eqOn);
    this.token('prefEqPreset', this.eqPreset);
    this.token('prefEqBands', Db.stringifyBands(this.eqBands));
    this.token('prefSkipSilence', this.skipSilence);
    this.token('prefPlaySpeed', this.playSpeed);
    this.token('prefOnlineLyrics', this.onlineLyrics);
    this.token('prefPlayerSkin', this.playerSkin);
    this.token('prefPlayerVolume', this.playerVolume);
    this.token('prefVizEnabled', this.vizEnabled);
    this.token('prefWaveEnabled', this.waveEnabled);
    this.token('prefBalancePct', this.balancePct);
    this.token('prefMonoMode', this.monoMode);
    this.token('prefResumeTrack', this.resumePerTrack);
    this.token('prefDblTapFav', this.dblTapFav);
    this.token('prefSmartShuffle', this.smartShuffle);
    this.token('prefCrossfadeOn', this.crossfadeOn);
    this.token('prefCrossfadeMs', this.crossfadeMs);
  }

  private async save(key: string, value: string): Promise<void> {
    await Db.get().setSetting(key, value);
  }

  async setThemeMode(mode: string): Promise<void> {
    this.themeMode = mode;
    this.syncTokens();
    AppStorage.setOrCreate('themeVer', (AppStorage.get<number>('themeVer') ?? 0) + 1);
    await this.save('themeMode', mode);
  }

  async setLosslessEngine(on: boolean): Promise<void> {
    this.losslessEngine = on;
    this.syncTokens();
    await this.save('losslessEngine', on ? '1' : '0');
  }

  async setPauseOnHeadphoneOff(on: boolean): Promise<void> {
    this.pauseOnHeadphoneOff = on;
    this.syncTokens();
    await this.save('pauseOnHeadphoneOff', on ? '1' : '0');
  }

  async setPauseOnBtOff(on: boolean): Promise<void> {
    this.pauseOnBtOff = on;
    this.syncTokens();
    await this.save('pauseOnBtOff', on ? '1' : '0');
  }

  async setRgMode(mode: number): Promise<void> {
    this.rgMode = mode;
    this.syncTokens();
    await this.save('rgMode', String(mode));
    PlayerBridge.notifyDspChanged();
  }

  async setEq(on: boolean, preset: string): Promise<void> {
    this.eqOn = on;
    this.eqPreset = preset;
    this.syncTokens();
    await this.save('eqOn', on ? '1' : '0');
    await this.save('eqPreset', preset);
    PlayerBridge.notifyDspChanged();
  }

  // 自定义 31 段(逐段编辑 UI / 预设 / AutoEq 导入共用的权威存储)
  async setEqBands(bands: number[]): Promise<void> {
    this.eqBands = bands;
    this.eqPreset = 'custom';
    this.syncTokens();
    await this.save('eqBands', Db.stringifyBands(bands));
    await this.save('eqPreset', 'custom');
    PlayerBridge.notifyDspChanged();
  }

  async setSkipSilence(on: boolean): Promise<void> {
    this.skipSilence = on;
    this.syncTokens();
    await this.save('skipSilence', on ? '1' : '0');
    PlayerBridge.notifyDspChanged();
  }

  async setPlaySpeed(v: number): Promise<void> {
    this.playSpeed = Math.min(3.0, Math.max(0.25, v));
    this.syncTokens();
    await this.save('playSpeed', String(this.playSpeed));
  }

  async setPlayerSkin(skin: string): Promise<void> {
    this.playerSkin = skin === 'minimal' || skin === 'immersive' ? skin : 'standard';
    this.syncTokens();
    await this.save('playerSkin', this.playerSkin);
  }

  async setPlayerVolume(v: number): Promise<void> {
    this.playerVolume = Math.min(1.0, Math.max(0.0, v));
    this.syncTokens();
    await this.save('playerVolume', String(this.playerVolume));
  }

  async setOnlineLyrics(on: boolean): Promise<void> {
    this.onlineLyrics = on;
    this.syncTokens();
    await this.save('onlineLyrics', on ? '1' : '0');
    hilog.info(DOMAIN, TAG, 'online lyrics -> %{public}s', String(on));
  }

  // 频谱可视化开关(0.18.0):播放页更多菜单切换
  async setVizEnabled(on: boolean): Promise<void> {
    this.vizEnabled = on;
    this.syncTokens();
    await this.save('vizEnabled', on ? '1' : '0');
    hilog.info(DOMAIN, TAG, 'viz -> %{public}s', String(on));
  }

  // 波形进度条开关(0.25.0):关=播放页进度条上方波形区整区移除,loadWaveform 守卫不再解码包络
  async setWaveEnabled(on: boolean): Promise<void> {
    this.waveEnabled = on;
    this.syncTokens();
    await this.save('waveEnabled', on ? '1' : '0');
    hilog.info(DOMAIN, TAG, 'wave bar -> %{public}s', String(on));
  }

  // 声道平衡/单声道(0.18.0):persist 后由 PlayerController 即时下发无损引擎
  async setBalance(pct: number, mono: boolean): Promise<void> {
    this.balancePct = Math.min(100, Math.max(-100, Math.round(pct)));
    this.monoMode = mono;
    this.syncTokens();
    await this.save('balancePct', String(this.balancePct));
    await this.save('monoMode', mono ? '1' : '0');
    hilog.info(DOMAIN, TAG, 'balance -> %{public}d mono=%{public}s', this.balancePct, String(mono));
  }

  async setResumeAfterInterrupt(on: boolean): Promise<void> {
    this.resumeAfterInterrupt = on;
    this.syncTokens();
    await this.save('resumeAfterInterrupt', on ? '1' : '0');
  }

  // 每曲进度记忆(0.19.0):开=每曲暂停/切曲记位,再播续从记住处;自然播完清点
  async setResumePerTrack(on: boolean): Promise<void> {
    this.resumePerTrack = on;
    this.syncTokens();
    await this.save('resumePerTrack', on ? '1' : '0');
    hilog.info(DOMAIN, TAG, 'resume per track -> %{public}s', String(on));
  }

  // 双击封面收藏(0.20.0):默认开,可关防误触
  async setDblTapFav(on: boolean): Promise<void> {
    this.dblTapFav = on;
    this.syncTokens();
    await this.save('dblTapFav', on ? '1' : '0');
    hilog.info(DOMAIN, TAG, 'dbl tap fav -> %{public}s', String(on));
  }

  // 智能随机·减少重复(0.21.0):洗牌时近期已播排尾段,随机跳过优先选未近播曲目
  async setSmartShuffle(on: boolean): Promise<void> {
    this.smartShuffle = on;
    this.syncTokens();
    await this.save('smartShuffle', on ? '1' : '0');
    hilog.info(DOMAIN, TAG, 'smart shuffle -> %{public}s', String(on));
  }

  // crossfade(0.23.0):开关/时长持久化;下发由 PlayerController 即时执行
  async setCrossfade(on: boolean, ms: number): Promise<void> {
    this.crossfadeOn = on;
    this.crossfadeMs = Math.min(12000, Math.max(500, Math.round(ms)));
    this.syncTokens();
    await this.save('crossfadeOn', on ? '1' : '0');
    await this.save('crossfadeMs', String(this.crossfadeMs));
    hilog.info(DOMAIN, TAG, 'crossfade -> %{public}s %{public}dms', String(on), this.crossfadeMs);
  }
}

import { AbilityConstant, common, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { PlayerController } from '../service/PlayerController';
import { AppTheme } from '../common/Theme';
import { Breakpoint } from '../common/Breakpoint';
import { SettingsService } from '../service/SettingsService';
import { ScanService } from '../data/ScanService';
import { RgScanner } from '../service/RgScanner';
import { Db } from '../data/Db';
import { LibraryStore } from '../data/LibraryStore';
import { QueueService, } from '../service/QueueService';
import { RepeatMode } from '../data/Model';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { rpc } from '@kit.IPCKit';
import BuildProfile from 'BuildProfile';

class CardCallReply implements rpc.Parcelable {
  marshalling(_dataOut: rpc.MessageSequence): boolean {
    return true;
  }

  unmarshalling(_dataIn: rpc.MessageSequence): boolean {
    return true;
  }
}

const DBG_DOMAIN = 0x0001;
const DBG_TAG = '[Timbrava][DebugCmd]';
const MAX_DEBUG_CLONE_COUNT = 200;

// 调试直通命令(want.parameters,仅 Debug 构建生效;正式包彻底关闭)
async function runDebugCommands(ctx: common.UIAbilityContext, params: Record<string, Object>): Promise<void> {
  if (!BuildProfile.DEBUG) {
    return;
  }
  const player = PlayerController.get();
  const get = (k: string): string => {
    const v = params[k];
    return v === undefined || v === null ? '' : String(v);
  };
  try {
    if (get('debugArtFix') === '1') {
      await Db.get().migrateArtUri();
      await LibraryStore.get().reload();
    }
    const theme = get('debugTheme');
    if (theme.length > 0) {
      await SettingsService.get().setThemeMode(theme);
      AppTheme.apply(ctx);
    }
    if (get('debugDump') === '1') {
      await Db.get().dumpArtPaths();
    }
    if (get('debugImport') === '1') {
      await ScanService.get().ensureSandboxRoot();
      await ScanService.get().importFromHost();
    }
    if (get('debugSeedRaw') === '1') {
      // 验证通道:rawfile 内置 mp3/flac 语料落沙箱
      await ScanService.get().ensureSandboxRoot();
      await ScanService.get().seedRawfileCorpus();
    }
    if (get('debugImportUris') === '1') {
      // 验证通道:沙箱音频以 file:// URI 走「导入即入库」代码路径(模拟器无 AudioViewPicker UI)
      const added = await ScanService.get().debugImportSandboxUris();
      hilog.info(DBG_DOMAIN, DBG_TAG, 'debugImportUris added=%{public}d', added);
    }
    if (get('debugUriRoot') === '1') {
      // 验证通道:沙箱音频登记为 file:// URI 根(picker 'file' 根同链路)
      await ScanService.get().ensureSandboxRoot();
      await ScanService.get().registerSandboxFileUriRoots();
    }
    if (get('debugGenCorpus') === '1') {
      // SELinux 拦 shell 写沙箱时的语料通道:应用内生成正弦波 WAV+CUE
      await ScanService.get().ensureSandboxRoot();
      await ScanService.get().genDebugCorpus();
      await ScanService.get().rescan();
    }
    if (get('debugScan') === '1') {
      await ScanService.get().rescan();
    }
    const playIdx = get('debugPlay');
    if (playIdx.length > 0) {
      const idx = parseInt(playIdx, 10);
      const lib = LibraryStore.get();
      if (Number.isFinite(idx) && lib.songs.length > 0) {
        const q = QueueService.get();
        q.setQueueNow(lib.songs, Math.max(0, Math.min(lib.songs.length - 1, idx)), '调试全库');
        await player.playQueueIndex(q.locateCurrent());
      } else {
        hilog.warn(DBG_DOMAIN, DBG_TAG, 'debugPlay ignored: empty library or invalid index');
      }
    }
    if (get('debugPause') === '1') {
      await player.playPause();
    }
    if (get('debugNext') === '1') {
      const q = QueueService.get();
      hilog.info(DBG_DOMAIN, DBG_TAG, 'queue state n=%{public}d idx=%{public}d repeat=%{public}d shuffled=%{public}s mode=%{public}s',
        q.list.length, q.currentOrderIndex, q.repeat as number, String(q.shuffled), q.playMode());
      await player.playNext();
    }
    if (get('debugPrev') === '1') {
      await player.playPrev();
    }
    const seekMs = get('debugSeek');
    if (seekMs.length > 0) {
      const ms = parseInt(seekMs, 10);
      if (Number.isFinite(ms) && ms >= 0) {
        player.seekTo(ms);
      }
    }
    const repeat = get('debugRepeat');
    if (repeat.length > 0) {
      const rep = parseInt(repeat, 10);
      if (Number.isFinite(rep)) {
        player.setRepeat(rep as RepeatMode);
      }
    }
    if (get('debugShuffle') === '1') {
      QueueService.get().toggleShuffle();
    }
    if (get('debugFav') === '1') {
      player.toggleFavorite();
    }
    const speed = get('debugSpeed');
    if (speed.length > 0) {
      const sp = parseFloat(speed);
      if (Number.isFinite(sp)) {
        await player.setSpeed(sp);
      }
    }
    if (get('debugAb') === '1') {
      hilog.info(DBG_DOMAIN, DBG_TAG, 'ab -> %{public}s', player.setAbPoint());
    }
    if (get('debugSkipSilence') === '1') {
      await player.toggleSkipSilence();
    }
    const vizArg = get('debugViz');
    if (vizArg.length > 0) {
      await player.setVizEnabled(vizArg === '1'); // 频谱可视化绝对置位(模拟器验证直通)
    }
    const waveArg = get('debugWave');
    if (waveArg.length > 0) {
      await SettingsService.get().setWaveEnabled(waveArg === '1'); // 波形进度条开关(模拟器验证直通)
    }
    if (get('debugPlayer') === '1') {
      const stack = AppStorage.get<NavPathStack>('navStack') ?? null;
      if (stack !== null) {
        stack.pushPathByName('FullPlayer', null); // 直开播放页(绕过迷你条点击)
      }
    }
    if (get('debugRg') === '1') {
      hilog.info(DBG_DOMAIN, DBG_TAG, 'debugRg trigger');
      RgScanner.get().scan(LibraryStore.get().songs);
    }
    if (get('debugRgCancel') === '1') {
      RgScanner.get().cancel();
    }
    const cloneN = get('debugClone');
    if (cloneN.length > 0) {
      // 验证通道:批量复制语料为不同名文件并入库(列表滚动/横滑卡/去重页大数据验证)
      const dir = `${ctx.filesDir}/music`;
      const srcs = [`${dir}/Song16_441.flac`, `${dir}/Test_Tone.flac`, `${dir}/Test_Sine.mp3`, `${dir}/dbg_a.wav`];
      let src = '';
      for (const s of srcs) {
        try {
          if (fs.accessSync(s)) {
            src = s;
            break;
          }
        } catch (e) {
          // continue
        }
      }
      if (src.length > 0) {
        const rawN = parseInt(cloneN, 10);
        const n = Number.isFinite(rawN) ? Math.min(MAX_DEBUG_CLONE_COUNT, Math.max(0, rawN)) : 0;
        // 清理历史 .wav 克隆(扩展名与源不匹配致 parse fail 的旧批次)
        for (let i = 1; i <= 50; i++) {
          try {
            fs.unlinkSync(`${dir}/Clone_${String(i).padStart(2, '0')}.wav`);
          } catch (e) {
            break; // 不存在即停止
          }
        }
        for (let i = 1; i <= n && src.length > 0; i++) {
          const dst = `${dir}/Clone_${String(i).padStart(2, '0')}.flac`;
          let f: fs.File | null = null;
          try {
            await fs.copyFile(src, dst);
            // 尾部写独特样本:同源克隆各自内容不同,绕开内容查重(本通道用于滚动/列表大数据验证)
            f = await fs.open(dst, fs.OpenMode.READ_WRITE);
            const st = await fs.stat(f.fd);
            const ab = new ArrayBuffer(1024);
            const dv = new DataView(ab);
            for (let k = 0; k < 512; k++) {
              dv.setInt16(k * 2, Math.round(20000 * Math.sin(2 * Math.PI * (300 + i * 40) * k / 44100)), true);
            }
            await fs.write(f.fd, ab, { offset: Math.max(0, st.size - 1024), length: 1024 });
          } catch (e) {
            hilog.warn(DBG_DOMAIN, DBG_TAG, 'clone %{public}d fail %{public}s', i, (e as Error).message);
          } finally {
            if (f !== null) {
              try {
                fs.closeSync(f);
              } catch (e2) {
              }
            }
          }
        }
        hilog.info(DBG_DOMAIN, DBG_TAG, 'clone done n=%{public}d', n);
      }
      await ScanService.get().rescan();
    }
    if (get('debugDup') === '1') {
      // 造重复语料:同内容跨路径文件 + 重扫(0.12.0 hash 查重验证:期望 deduped 跳过)
      const dir = `${ctx.filesDir}/music`;
      const dst = `${dir}/Dup_Song.flac`;
      try {
        if (!fs.accessSync(dst)) {
          // 语料源回退:取现存的任一语料文件(旧 Song16_441.flac 可能已不在)
          const srcs = [`${dir}/Song16_441.flac`, `${dir}/Test_Tone.flac`, `${dir}/Moved_Tone.flac`, `${dir}/dbg_a.wav`];
          let src = '';
          for (const s of srcs) {
            if (fs.accessSync(s)) {
              src = s;
              break;
            }
          }
          if (src.length > 0) {
            fs.copyFileSync(src, dst);
            hilog.info(DBG_DOMAIN, DBG_TAG, 'dup file created from %{public}s', src);
          } else {
            hilog.warn(DBG_DOMAIN, DBG_TAG, 'dup create skip: no corpus source');
          }
        }
      } catch (e) {
        hilog.warn(DBG_DOMAIN, DBG_TAG, 'dup create fail %{public}s', (e as Error).message);
      }
      await ScanService.get().rescan();
    }
    if (get('debugMove') === '1') {
      // 造移动场景:重命名语料文件 + 重扫(0.12.0 hash 移动认领验证:期望 relinked 且关系保留)
      const dir = `${ctx.filesDir}/music`;
      try {
        if (fs.accessSync(`${dir}/Test_Tone.flac`)) {
          fs.renameSync(`${dir}/Test_Tone.flac`, `${dir}/Moved_Tone.flac`);
          hilog.info(DBG_DOMAIN, DBG_TAG, 'move: Test_Tone.flac -> Moved_Tone.flac');
        } else if (fs.accessSync(`${dir}/Moved_Tone.flac`)) {
          fs.renameSync(`${dir}/Moved_Tone.flac`, `${dir}/Test_Tone.flac`);
          hilog.info(DBG_DOMAIN, DBG_TAG, 'move: Moved_Tone.flac -> Test_Tone.flac');
        } else {
          hilog.warn(DBG_DOMAIN, DBG_TAG, 'move skip: no corpus source');
        }
      } catch (e) {
        hilog.warn(DBG_DOMAIN, DBG_TAG, 'move fail %{public}s', (e as Error).message);
      }
      await ScanService.get().rescan();
    }
  } catch (e) {
    hilog.error(DBG_DOMAIN, DBG_TAG, 'runDebugCommands fail %{public}s', (e as Error).message);
  }
}

function wantParamsOf(want: Want): Record<string, Object> {
  const p: Record<string, Object> = {};
  const keys = Object.keys(want.parameters ?? {});
  for (const k of keys) {
    p[k] = (want.parameters as Record<string, Object>)[k];
  }
  // 服务卡片(M5) router 事件:postCardAction params 打包在 want.parameters.params(JSON 串)
  const cardParams = p['params'];
  if (typeof cardParams === 'string' && cardParams.length > 0) {
    try {
      const inner = JSON.parse(cardParams) as Record<string, Object>;
      const cmd = inner['cardCmd'];
      if (typeof cmd === 'string' && cmd.length > 0) {
        p['cardCmd'] = cmd;
      }
    } catch (e) {
      hilog.warn(DBG_DOMAIN, DBG_TAG, 'card params parse fail');
    }
  }
  return p;
}

// 服务卡片控制命令(toggle/next/prev):与 debug 通道共用 want 参数管线
async function runCardCommands(params: Record<string, Object>): Promise<void> {
  const cmd = params['cardCmd'];
  if (typeof cmd !== 'string' || cmd.length === 0) {
    return;
  }
  const player = PlayerController.get();
  hilog.info(DBG_DOMAIN, DBG_TAG, 'card cmd %{public}s', cmd);
  if (cmd === 'toggle') {
    await player.playPause();
  } else if (cmd === 'next') {
    await player.playNext();
  } else if (cmd === 'prev') {
    await player.playPrev();
  }
}

const DOMAIN = 0x0001;
const TAG = '[Timbrava][Ability]';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'Ability onCreate');
    AppStorage.setOrCreate('uiAbilityContext', this.context);
    AppStorage.setOrCreate('playerVer', 0);
    AppStorage.setOrCreate('posVer', 0);
    AppStorage.setOrCreate('libVer', 0);
    AppStorage.setOrCreate('queueVer', 0);
    AppStorage.setOrCreate('scanVer', 0);
    AppStorage.setOrCreate('themeVer', 0);
    AppStorage.setOrCreate('rgScanVer', 0);
    AppStorage.setOrCreate('hashVer', 0);
    AppStorage.setOrCreate('prefThemeMode', 'system');
    AppStorage.setOrCreate('themePageBg', '');
    AppStorage.setOrCreate('appForeground', true);
    PlayerController.get().init(this.context).then(async (): Promise<void> => {
      hilog.info(DOMAIN, TAG, 'controller ready');
      AppTheme.apply(this.context);
      // 重启后激活已导入 URI 歌曲的持久化授权(否则 file://docs 音频不可读)
      await ScanService.get().activateImportedUriPermissions();
      const params = wantParamsOf(want);
      await runCardCommands(params);
      if (BuildProfile.DEBUG) {
        await runDebugCommands(this.context, params);
      }
    });
    // 卡片后台播控 call 通道:避免切歌/暂停强拉主应用前台
    try {
      this.callee.on('cardCmd', (data: rpc.MessageSequence): rpc.Parcelable => {
        try {
          const raw = data.readString();
          const parsed = JSON.parse(raw) as Record<string, Object>;
          const cmd = parsed['cardCmd'];
          if (typeof cmd === 'string' && cmd.length > 0) {
            PlayerController.get().init(this.context).then((): Promise<void> => {
              const p: Record<string, Object> = {};
              p['cardCmd'] = cmd;
              return runCardCommands(p);
            }).catch((e: Error): void => {
              hilog.warn(DOMAIN, TAG, 'card call fail %{public}s', e.message);
            });
          }
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'card call parse fail %{public}s', (e as Error).message);
        }
        return new CardCallReply();
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'callee register fail %{public}s', (e as Error).message);
    }
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'onNewWant');
    const params = wantParamsOf(want);
    runCardCommands(params).then((): Promise<void> => {
      if (BuildProfile.DEBUG) {
        return runDebugCommands(this.context, params);
      }
      return Promise.resolve();
    });
  }

  onDestroy(): void {
    hilog.info(DOMAIN, TAG, 'Ability onDestroy');
    try {
      this.callee.off('cardCmd');
    } catch (e) {
    }
  }

  // 系统配置变更(深浅色切换/语言):只重算主题覆盖位,不重设 colorMode(否则无限递归)
  onConfigurationUpdate(newConfig: Configuration): void {
    if (!AppTheme.isReapplyingColorMode()) {
      AppTheme.recomputeOverride(this.context);
    }
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, 'onWindowStageCreate');
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load content: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(DOMAIN, TAG, 'loadContent ok');
      // 沉浸式:必须在 loadContent 完成回调内调用(过早静默失败 1300002)
      const mainWin = windowStage.getMainWindowSync();
      // 断点服务(0.22.0 多端适配):windowSizeChange→bp/bpWide/bpMdPlus tokens,折叠悬停 foldHover
      Breakpoint.init(mainWin);
      mainWin.setWindowLayoutFullScreen(true).then(async (): Promise<void> => {
        hilog.info(DOMAIN, TAG, 'layoutFullScreen on');
        // 全屏生效后再读一次避让区(此前读的是全屏前的旧值),并挂实时监听
        await AppTheme.safeAreas(this.context);
        AppTheme.watchAvoidAreas(this.context);
      }).catch((e: Error): void => {
        hilog.warn(DOMAIN, TAG, 'layoutFullScreen fail %{public}s', e.message);
      });
      AppTheme.apply(this.context);
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, 'onWindowStageDestroy');
    Breakpoint.dispose();
    AppTheme.unwatchAvoidAreas();
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, 'onForeground');
    AppStorage.setOrCreate('appForeground', true);
  }

  onBackground(): void {
    hilog.info(DOMAIN, TAG, 'onBackground');
    AppStorage.setOrCreate('appForeground', false);
    PlayerController.get().persistAll();
  }
}

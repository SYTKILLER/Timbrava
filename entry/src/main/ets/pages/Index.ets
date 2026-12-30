// 应用根:Navigation + HdsTabs(sm/md 底部悬浮页签 / lg/xl 侧边页签)+ 播放条
// (sm/md:HdsTabs miniBar 悬浮迷你条;lg/xl:全宽 PlayerBar 底部播放条,叠于 Navigation 之上)。
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HdsTabs, HdsTabsFloatingStyle, hdsMaterial, HdsBarLayoutMode, HdsTabsController, HdsBarStyle,
  HdsTabsBarChangeMode } from '@kit.UIDesignKit';
import { SymbolGlyphModifier } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { KeyCode } from '@kit.InputKit';
import { PlayerController } from '../service/PlayerController';
import { SongRow } from '../components/SongRow';
import { AppTheme, SafeAreaResult } from '../common/Theme';
import { BarCollapse } from '../common/BarCollapse';
import { MiniPlayer } from '../components/MiniPlayer';
import { PlayerBar } from '../components/PlayerBar';
import { LibraryTab } from './library/LibraryTab';
import { LibraryManageDest } from './library/LibraryManage';
import { ProTab } from './pro/ProTab';
import { MineTab } from './mine/MineTab';
import { SettingsDest } from './settings/SettingsTab';
import { FullPlayerDest } from './player/FullPlayer';
import { DrivingModeDest } from './player/DrivingMode';
import { LyricsEditorDest } from './player/LyricsEditor';
import { SongListDest } from './detail/SongList';
import { EqualizerDest } from './settings/Equalizer';
import { AboutDest } from './settings/About';
import { SearchDest } from './detail/Search';
import { QueueBoardDest } from './queue/QueueBoard';
import { TagEditorDest } from './detail/TagEditor';
import { DuplicatesDest } from './library/Duplicates';
import { SmartPlEditorDest } from './playlist/SmartPlEditor';
import { PlayHistoryDest } from './detail/PlayHistory';

const TAG = '[Timbrava][Index]';
const DOMAIN = 0x0001;

// 26-2 全局复用池宿主:root 常驻,shared 池接收 SongRow(@Reusable)回收实例——
// 曲库/歌单/搜索/队列四处滚动节点跨页面互相复用(26 能力;24 运行时忽略未知 option)。
@Entry
@Component({ freezeWhenInactive: false, reusePool: 'shared', poolAccepts: [SongRow] })
struct Index {
  @Provide navStack: NavPathStack = new NavPathStack();
  @StorageProp('playerVer') playerVer: number = 0;
  @StorageProp('posVer') posVer: number = 0;
  @StorageProp('themeVer') themeVer: number = 0;
  @StorageProp('bpWide') bpWide: boolean = false;   // lg/xl:侧边页签+宽播放条(0.22.0)
  @StorageProp('fullPlayerInStack') fullPlayerInStack: boolean = false; // 播放页在栈顶时隐藏宽播放条
  @State activeTab: number = 0;
  @StorageProp('eqFullscreen') eqFullscreen: boolean = false; // EQ 页在栈顶时强制 Stack(横屏不分栏)
  @State topSafe: number = 36;
  @State bottomSafe: number = 28;
  private hdsController: HdsTabsController = new HdsTabsController();
  // barFloatingStyle 样式对象记忆化:每次 build 生成新对象会让 HdsTabs 重新初始化迷你栏
  // (回落官方默认折叠态)——切页签 activeTab 变化触发重建即复现"折叠态被重置"(0.15.0 修复)
  private floatingStyleCache: HdsTabsFloatingStyle | null = null;

  aboutToAppear(): void {
    AppStorage.setOrCreate('navStack', this.navStack);
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    AppTheme.safeAreas(ctx).then((r: SafeAreaResult): void => {
      this.topSafe = r.topVp;
      this.bottomSafe = r.bottomVp;
      hilog.info(DOMAIN, TAG, 'safe areas top=%{public}d bottom=%{public}d', Math.round(r.topVp), Math.round(r.bottomVp));
    });
    // 滚动折叠迷你条(华为音乐共识交互):页签内容滚动方向 → applyMiniBarStyle 带默认动效折叠/展开
    BarCollapse.bind((collapsed: boolean): void => {
      if (!this.hasSong()) {
        return; // 无播放内容时迷你条为空壳,不做折叠动画
      }
      hilog.info(DOMAIN, TAG, 'applyMiniBarStyle %{public}s', collapsed ? 'COLLAPSE' : 'EXPAND');
      this.hdsController.applyMiniBarStyle(collapsed ? HdsBarStyle.COLLAPSE : HdsBarStyle.EXPAND);
      this.syncCacheStyle(collapsed ? HdsBarStyle.COLLAPSE : HdsBarStyle.EXPAND);
    });
  }

  aboutToDisappear(): void {
    BarCollapse.unbind();
  }

  pageBg(): ResourceColor {
    const override = AppStorage.get<string>('themePageBg') ?? '';
    return override.length > 0 ? override : $r('app.color.page_bg');
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Navigation(this.navStack) {
        Stack({ alignContent: Alignment.Bottom }) {
          // 0.22.0 双形态:if/else 两实例(实测 barWidth 等属性逐项切换与悬浮样式互相干扰,整树切换最稳)。
          // lg/xl:侧边页签 vertical(true)+barWidth(96);sm/md:底部悬浮页签(现状,悬浮三约束不变)
          if (this.bpWide) {
            HdsTabs({ barPosition: BarPosition.Start, index: this.activeTab, controller: this.hdsController }) {
              this.TabItems()
            }
            .vertical(true)
            .barWidth(96)
            .scrollable(false)
            .barOverlap(false) // 侧边非悬浮,barFloatingStyle 不适用(官方约束 End+vertical(false))
            .onChange((index: number) => {
              this.activeTab = index;
            })
            .width('100%')
            .height('100%')
          } else {
            HdsTabs({ barPosition: BarPosition.End, index: this.activeTab, controller: this.hdsController }) {
              this.TabItems()
            }
            .vertical(false)
            .scrollable(true)
            .barOverlap(true) // 悬浮约束:页签栏叠加在内容之上,barFloatingStyle 生效前提
            .barFloatingStyle(this.ensureFloatingStyle())
            .onChange((index: number) => {
              this.activeTab = index;
              // 0.15.1:HdsTabs 切页签会内部把迷你栏回落到配置态(mode=NORMAL)——
              // 用户态已持续同步进配置对象(syncCacheStyle),回落即无感;
              // 若回落态与用户镜像不一致,onBarStyleChange 内当场重新断言(不再延时补救)
            })
            .width('100%')
            .height('100%')
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor(this.pageBg())
      }
      .navDestination(this.pagesMap)
      .hideTitleBar(true)
    // 播放页 pop 自定义转场(0.17.0 #4 全量修复):默认 pop 是系统级横向转场——即使上层页已透明/滑出,
    // 下层页面仍会横向滑入(实测 f4 帧),且非转场期下层页面被系统隐藏,手动 translate 只能露出白底。
    // 自定义转场期间系统保持前后页面同时可见:播放页纵向滑出、下层页面原地静止,双重动画与露白一并消除。
    .customNavContentTransition(this.playerNavTransition)
    // 分栏(#54):宽屏(≥600vp)自动 Split(库列表 + 右侧详情),手机保持 Stack;
    // EQ 页在栈顶时强制 Stack——横屏分栏会把下层页面露在左侧,EQ 须全屏(0.15.1)
    .mode(this.eqFullscreen ? NavigationMode.Stack : NavigationMode.Auto)
    .navBarWidth('46%')
    .minContentWidth(360)

      // lg/xl 宽屏底部播放条(0.22.0):全宽浮于 Navigation 之上;播放页在栈顶时隐藏(其自带完整播控)。
      // playerVer 读入条件注册依赖(直接 hasSong() 读服务非响应式,起播后 build 不重评——实测首验踩坑)
      if (this.bpWide && !this.fullPlayerInStack && this.hasSong() && this.playerVer >= 0) {
        PlayerBar()
      }
    }
    .width('100%')
    .height('100%')
    // 全局键盘快捷键(0.22.0 PC/2in1 键鼠适配):stage3 派发在输入法消费之后——
    // 文本框内 Space/字符不会到达此处,输入不受影响;无曲目按键放行走焦
    .onKeyEventDispatch((event: KeyEvent): boolean => {
      return this.onGlobalKey(event);
    })
  }

  // 全局键处理:媒体键(系统媒体键/键盘媒体钮)始终响应;Space 播放暂停;
  // Esc 关闭播放页;方向键仅在播放页栈顶时 ±10s seek(其余场景放行走焦)
  private onGlobalKey(event: KeyEvent): boolean {
    if (event.type !== KeyType.Down) {
      return false;
    }
    const c = event.keyCode;
    const player = PlayerController.get();
    if (c === KeyCode.KEYCODE_MEDIA_PLAY_PAUSE || c === KeyCode.KEYCODE_PLAYPAUSE) {
      player.playPause();
      return true;
    }
    if (c === KeyCode.KEYCODE_MEDIA_NEXT) {
      player.playNext();
      return true;
    }
    if (c === KeyCode.KEYCODE_MEDIA_PREVIOUS) {
      player.playPrev();
      return true;
    }
    if (c === KeyCode.KEYCODE_MEDIA_STOP && player.isPlaying) {
      player.playPause();
      return true;
    }
    const hasSong = player.currentSong !== null;
    if (c === KeyCode.KEYCODE_SPACE && hasSong) {
      player.playPause();
      return true;
    }
    if (c === KeyCode.KEYCODE_ESCAPE && this.fullPlayerInStack) {
      const stack = AppStorage.get<NavPathStack>('navStack');
      if (stack !== undefined && stack !== null) {
        stack.pop();
      }
      return true;
    }
    if (this.fullPlayerInStack &&
      (c === KeyCode.KEYCODE_DPAD_LEFT || c === KeyCode.KEYCODE_DPAD_RIGHT)) {
      const step = c === KeyCode.KEYCODE_DPAD_LEFT ? -10000 : 10000;
      player.seekTo(Math.max(0, Math.min(player.durationMs, player.positionMs + step)));
      return true;
    }
    return false;
  }

  // 首次构建生成并缓存;后续 rebuild 返回同一引用,避免迷你栏被重新初始化
  private ensureFloatingStyle(): HdsTabsFloatingStyle {
    if (this.floatingStyleCache !== null) {
      return this.floatingStyleCache;
    }
    const st: HdsTabsFloatingStyle = {
      barSideMargin: 16,
      barBottomMargin: 28, // 抬起高度 28vp
      // 半透明渐变蒙版(参考 PixLume):浅色/深色各一份 token,高度=栏高56+16
      gradientMask: { maskColor: $r('app.color.tab_bar_mask'), maskHeight: 72 },
      systemMaterialEffect: { // 沉浸光感材质
        materialType: hdsMaterial.MaterialType.IMMERSIVE,
        materialLevel: hdsMaterial.MaterialLevel.ADAPTIVE
      },
      // 迷你栏(HdsTabs 6.1.0(23) 能力):音乐迷你条悬浮于页签栏上方,VERTICAL 两行排布
      miniBar: {
        miniBarBuilder: (): void => {
          this.miniBarBuilder();
        },
        barLayoutMode: HdsBarLayoutMode.VERTICAL,
        // 初始展开(官方默认折叠);当前态经 syncCacheStyle 同步到本配置对象——
        // HdsTabs 内部回落以配置态为准,用户折叠中切页签回落即折叠(无感)
        miniBarStyle: BarCollapse.isCollapsed() ? HdsBarStyle.COLLAPSE : HdsBarStyle.EXPAND,
        onBarStyleChange: (style: HdsBarStyle, _tabStyle: HdsBarStyle, _miniW: number, _tabW: number,
          mode: HdsTabsBarChangeMode): void => {
          // 折叠态镜像回写(含 USER_CLICK 点击折叠条原生展开),仅同步不通知,避免 apply 回环。
          // 0.15.1:切页签/旋转时 HdsTabs 内部把迷你栏回落到配置态(mode=NORMAL,非用户点击)——
          // 当场按用户镜像态重新断言(消除"重置后闪恢复"),污染值不写入镜像
          if (mode !== HdsTabsBarChangeMode.USER_CLICK && this.hasSong() &&
            (style === HdsBarStyle.COLLAPSE) !== BarCollapse.isCollapsed()) {
            const want = BarCollapse.isCollapsed() ? HdsBarStyle.COLLAPSE : HdsBarStyle.EXPAND;
            hilog.info(DOMAIN, TAG, 'internal reset %{public}s -> reassert %{public}s',
              style === HdsBarStyle.COLLAPSE ? 'COLLAPSE' : 'EXPAND',
              want === HdsBarStyle.COLLAPSE ? 'COLLAPSE' : 'EXPAND');
            this.hdsController.applyMiniBarStyle(want);
            this.syncCacheStyle(want);
            return;
          }
          BarCollapse.sync(style === HdsBarStyle.COLLAPSE, false);
          this.syncCacheStyle(style);
        }
      }
    };
    this.floatingStyleCache = st;
    return st;
  }

  // 用户态样式写入缓存配置对象:HdsTabs 内部回落(切页签/旋转)以配置态为准,
  // 同步后回落即落在用户当前态,从源头消除"重置→恢复"闪动
  private syncCacheStyle(style: HdsBarStyle): void {
    if (this.floatingStyleCache !== null && this.floatingStyleCache.miniBar !== null &&
      this.floatingStyleCache.miniBar !== undefined) {
      this.floatingStyleCache.miniBar.miniBarStyle = style;
    }
  }

  @Builder
  miniBarBuilder() {
    MiniPlayer()
  }

  // 播放页 pop 转场:playerExitY(0→视口高)经 @StorageProp 驱动 FullPlayer 整层 translate 纵向滑出;
  // playerExitFrom 为手势下滑已有的位移(从当前位置继续滑出,视觉连续)。其余页面返回 undefined 走系统默认。
  private playerNavTransition = (from: NavContentInfo, to: NavContentInfo,
    operation: NavigationOperation): NavigationAnimatedTransition | undefined => {
    if (operation === NavigationOperation.POP && from.name === 'FullPlayer') {
      return {
        timeout: 600,
        transition: (proxy: NavigationTransitionProxy): void => {
          const fromVp = AppStorage.get<number>('playerExitFrom') ?? 0;
          const winH = AppStorage.get<number>('winHVp') ?? 0;
          const vh = winH > 0 ? winH : 800;
          this.getUIContext().animateTo({
            duration: 240,
            curve: Curve.Friction,
            onFinish: (): void => {
              proxy.finishTransition();
            }
          }, (): void => {
            AppStorage.setOrCreate('playerExitY', vh + 60 - fromVp);
          });
        }
      };
    }
    return undefined;
  };

  // 三页签内容(0.22.0 双形态 HdsTabs 共用;@Builder 内联展开,TabContent 保持直接子组件语义)
  @Builder
  TabItems() {
    TabContent() {
      LibraryTab()
    }
    .tabBar(this.tabIcon($r('sys.symbol.music_note_list'), $r('app.string.tab_library'), 0))

    TabContent() {
      ProTab()
    }
    .tabBar(this.tabIcon($r('sys.symbol.waveform'), $r('app.string.tab_pro'), 1))

    TabContent() {
      MineTab()
    }
    .tabBar(this.tabIcon($r('sys.symbol.person'), $r('app.string.tab_mine'), 2))
  }

  @Builder
  tabIcon(res: Resource, label: ResourceStr, idx: number) {
    Column({ space: 3 }) {
      SymbolGlyph(res)
        .fontSize(22)
        .fontColor([this.activeTab === idx ? $r('app.color.accent') : $r('app.color.text_secondary')])
      Text(label)
        .fontSize(10)
        .fontColor(this.activeTab === idx ? $r('app.color.accent') : $r('app.color.text_secondary'))
    }
    .width('100%')
    .justifyContent(FlexAlign.Center)
    .height(52)
  }

  private hasSong(): boolean {
    return PlayerController.get().currentSong !== null;
  }

  private isPlayingNow(): boolean {
    return PlayerController.get().isPlaying;
  }

  private currentTitle(): string {
    const s = PlayerController.get().currentSong;
    return s !== null ? s.displayTitle() : '';
  }

  private currentArtist(): string {
    const s = PlayerController.get().currentSong;
    return s !== null ? s.displayArtist() : '';
  }

  private currentArt(): string {
    const s = PlayerController.get().currentSong;
    return s !== null ? s.artPath : '';
  }

  private posMs(): number {
    return PlayerController.get().positionMs;
  }

  private durMs(): number {
    return PlayerController.get().durationMs;
  }

  // 路由表(if/else if 链)
  @Builder
  pagesMap(name: string) {
    if (name === 'FullPlayer') {
      FullPlayerDest()
    } else if (name === 'LyricsEditor') {
      LyricsEditorDest()
    } else if (name === 'SongList') {
      SongListDest()
    } else if (name === 'Equalizer') {
      EqualizerDest()
    } else if (name === 'About') {
      AboutDest()
    } else if (name === 'Search') {
      SearchDest()
    } else if (name === 'QueueBoard') {
      QueueBoardDest()
    } else if (name === 'TagEditor') {
      TagEditorDest()
    } else if (name === 'Duplicates') {
      DuplicatesDest()
    } else if (name === 'LibraryManage') {
      LibraryManageDest()
    } else if (name === 'Settings') {
      SettingsDest()
    } else if (name === 'SmartPlEditor') {
      SmartPlEditorDest()
    } else if (name === 'DrivingMode') {
      DrivingModeDest()
    } else if (name === 'PlayHistory') {
      PlayHistoryDest()
    }
  }
}

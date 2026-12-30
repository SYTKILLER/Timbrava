// 断点服务(0.22.0 多端适配公共底座:折叠屏/平板/PC 三端共用)。
// 主通道 window.on('windowSizeChange')(官方 bpta-multi-device-responsive-layout 推荐),防抖=值无变化不写;
// avoidAreaChange(旋转/折叠必触发)作双保险由 AppTheme.watchAvoidAreas 回调里调 recompute。
// foldStatusChange 只做悬停态功能分支(foldHover token),不参与布局判定(官方 screen-diff 结论)。
import { display, UIContext, window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = '[Timbrava][Breakpoint]';
const DOMAIN = 0x0001;

export class Breakpoint {
  private static inited: boolean = false;
  private static lastWVp: number = -1;
  private static lastHover: boolean = false;
  private static mainWin: window.Window | null = null;
  private static uiCtx: UIContext | null = null;
  private static winSizeCb: ((sz: window.Size) => void) | null = null;
  private static foldCb: ((st: display.FoldStatus) => void) | null = null;

  // EntryAbility.onWindowStageCreate(loadContent 回调内)调用
  static init(mainWindow: window.Window): void {
    if (Breakpoint.inited) {
      Breakpoint.dispose();
    }
    Breakpoint.inited = true;
    Breakpoint.mainWin = mainWindow;
    try {
      Breakpoint.uiCtx = mainWindow.getUIContext();
    } catch (e) {
      Breakpoint.uiCtx = null;
    }
    Breakpoint.recompute(mainWindow);
    try {
      Breakpoint.winSizeCb = (_sz: window.Size): void => {
        Breakpoint.recompute(mainWindow);
      };
      mainWindow.on('windowSizeChange', Breakpoint.winSizeCb);
    } catch (e) {
      Breakpoint.winSizeCb = null;
      hilog.warn(DOMAIN, TAG, 'windowSizeChange watch fail %{public}s', (e as Error).message);
    }
    if (display.isFoldable()) {
      Breakpoint.syncFoldHover();
      try {
        Breakpoint.foldCb = (_st: display.FoldStatus): void => {
          Breakpoint.syncFoldHover();
        };
        display.on('foldStatusChange', Breakpoint.foldCb);
      } catch (e) {
        Breakpoint.foldCb = null;
        hilog.warn(DOMAIN, TAG, 'foldStatusChange watch fail %{public}s', (e as Error).message);
      }
    }
  }

  // 窗口销毁时解绑全部监听器,避免 WindowStage 重建造成重复注册与引用泄漏
  static dispose(): void {
    if (Breakpoint.mainWin !== null && Breakpoint.winSizeCb !== null) {
      try {
        Breakpoint.mainWin.off('windowSizeChange', Breakpoint.winSizeCb);
      } catch (e) {
      }
    }
    if (Breakpoint.foldCb !== null) {
      try {
        display.off('foldStatusChange', Breakpoint.foldCb);
      } catch (e) {
      }
    }
    Breakpoint.winSizeCb = null;
    Breakpoint.foldCb = null;
    Breakpoint.mainWin = null;
    Breakpoint.uiCtx = null;
    Breakpoint.inited = false;
    Breakpoint.lastWVp = -1;
  }

  // 窗口级 px -> vp 换算(优先当前窗口 UIContext.px2vp,规避废弃 display.getDefaultDisplaySync)
  static pxToVp(px: number, win?: window.Window): number {
    try {
      if (win !== undefined) {
        return win.getUIContext().px2vp(px);
      }
      if (Breakpoint.uiCtx !== null) {
        return Breakpoint.uiCtx.px2vp(px);
      }
    } catch (e) {
      // 回落 displayId / 缓存密度
    }
    const d = Breakpoint.currentDensity(win);
    return px / d;
  }

  private static currentDensity(win?: window.Window): number {
    const targetWin = win ?? Breakpoint.mainWin;
    if (targetWin !== null) {
      try {
        const displayId = targetWin.getWindowProperties().displayId;
        const d = display.getDisplayByIdSync(displayId).densityPixels;
        if (d > 0) {
          return d;
        }
      } catch (e) {
      }
    }
    const cached = AppStorage.get<number>('winDensity') ?? 0;
    return cached > 0 ? cached : 3;
  }

  // 窗口宽 vp → 断点 tokens(写 AppStorage,@StorageProp 消费)。
  // 取 drawableRect(自由窗口下排除标题栏,PC 布局面积以可绘制区为准),缺失回落 windowRect。
  static recompute(mainWindow: window.Window): void {
    try {
      const props = mainWindow.getWindowProperties();
      const drawable = props.drawableRect;
      const rect = (drawable !== undefined && drawable !== null && drawable.width > 0)
        ? drawable : props.windowRect;
      const wVp = Breakpoint.pxToVp(rect.width, mainWindow);
      const hVp = Breakpoint.pxToVp(rect.height, mainWindow);
      if (wVp > 0 && rect.width > 0) {
        AppStorage.setOrCreate('winDensity', rect.width / wVp);
      }
      if (Math.abs(wVp - Breakpoint.lastWVp) < 0.5 && Breakpoint.lastWVp >= 0) {
        AppStorage.setOrCreate('winHVp', Math.round(hVp));
        return; // 防抖:拖拽每帧触发,值未变不重写断点(避免全页重布局)
      }
      Breakpoint.lastWVp = wVp;
      const bp = wVp >= 1440 ? 'xl' : wVp >= 840 ? 'lg' : wVp >= 600 ? 'md' : 'sm';
      AppStorage.setOrCreate('winWVp', Math.round(wVp));
      AppStorage.setOrCreate('winHVp', Math.round(hVp));
      AppStorage.setOrCreate('bp', bp);
      AppStorage.setOrCreate('bpWide', bp === 'lg' || bp === 'xl');
      AppStorage.setOrCreate('bpMdPlus', bp !== 'sm');
      hilog.info(DOMAIN, TAG, 'bp=%{public}s w=%{public}dvp h=%{public}dvp', bp, Math.round(wVp), Math.round(hVp));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'recompute fail %{public}s', (e as Error).message);
    }
  }

  // 悬停态(半折叠听歌,FOLD_STATUS_HALF_FOLDED=3):播放页切悬停布局
  static syncFoldHover(): void {
    let hover = false;
    try {
      hover = display.isFoldable() &&
        display.getFoldStatus() === display.FoldStatus.FOLD_STATUS_HALF_FOLDED;
    } catch (e) {
      // 保持 false
    }
    if (hover === Breakpoint.lastHover) {
      return;
    }
    Breakpoint.lastHover = hover;
    AppStorage.setOrCreate('foldHover', hover);
    hilog.info(DOMAIN, TAG, 'foldHover=%{public}s', String(hover));
  }

  // 折痕上缘 vp(悬停布局上半屏高度上限;无折痕/异常回落 0)
  static creaseTopVp(): number {
    try {
      const region = display.getCurrentFoldCreaseRegion();
      const rects = region.creaseRects;
      if (rects.length > 0) {
        return Breakpoint.pxToVp(rects[0].top);
      }
    } catch (e) {
      // 回落 0
    }
    return 0;
  }
}

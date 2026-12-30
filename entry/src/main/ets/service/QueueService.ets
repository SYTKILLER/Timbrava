// 队列服务:内存为权威 + relationalStore 持久化(防抖双写)。
// 语义:playNow 替换队列;playNext 插到当前后;append 追加;随机 = 重排列表(originalList 记忆,可还原)。
import { hilog } from '@kit.PerformanceAnalysisKit';
import { relationalStore } from '@kit.ArkData';
import { Db } from '../data/Db';
import { LibraryStore } from '../data/LibraryStore';
import { Song, RepeatMode } from '../data/Model';
import { L } from '../common/Lang';
import { SettingsService } from './SettingsService';

const TAG = '[Timbrava][Queue]';
const DOMAIN = 0x0001;
const QUEUE_ID = 'main';

// 统一播放模式(华为音乐/QQ音乐共识四态)
export type PlayMode = 'order' | 'loop' | 'one' | 'shuffle';

export class QueueBrief {
  id: string = '';
  title: string = '';
  songCount: number = 0;
  isActive: boolean = false;
  createdAt: number = 0;
}

export class QueueService {
  private static instance: QueueService | null = null;
  static get(): QueueService {
    if (QueueService.instance === null) {
      QueueService.instance = new QueueService();
    }
    return QueueService.instance;
  }

  list: number[] = [];              // 实际播放顺序(song id)
  originalList: number[] = [];      // 随机前原序(还原用)
  currentOrderIndex: number = -1;
  repeat: RepeatMode = RepeatMode.OFF;
  shuffled: boolean = false;
  queueTitle: string = '';
  // 循环扩展(#16):推进边界(下一曲跨出边界即停止)+ 播完当前停止
  boundary: string = 'none';        // none | album | artist | folder
  stopAfterCurrent: boolean = false;
  restoredPosMs: number = 0;        // 上次持久化时的曲目位置(供冷启恢复)
  private lastSavedPosMs: number = 0;

  // 智能随机防重复(0.21.0):近 3 天已播曲目降权集合(60s TTL 异步刷新,nextIndex 同步读缓存)
  private recentIds: Set<number> = new Set<number>();
  private recentLoadedAt: number = 0;

  private saveTimer: number = -1;

  // 近期已播集合异步刷新(TTL 节流;同步路径只读上次缓存,首用回落全随机)
  private refreshRecentAsync(): void {
    const now = Date.now();
    if (now - this.recentLoadedAt < 60000) {
      return;
    }
    this.recentLoadedAt = now;
    Db.get().listRecentPlayedIds(3).then((ids: number[]): void => {
      this.recentIds = new Set<number>(ids);
      hilog.info(DOMAIN, TAG, 'smart shuffle recent ids=%{public}d', ids.length);
    }).catch((e: Error): void => {
      hilog.warn(DOMAIN, TAG, 'smart shuffle recent load fail %{public}s', e.message);
    });
  }

  // Fisher-Yates 原地洗牌
  private fisherYates(arr: number[]): void {
    for (let i = arr.length - 1; i > 0; i--) {
      const j = Math.floor(Math.random() * (i + 1));
      const t = arr[i];
      arr[i] = arr[j];
      arr[j] = t;
    }
  }

  // ===== 多队列(QueueBoard,P1 简化版:切换=重建播放流) =====

  currentQueueId(): string {
    return QUEUE_ID;
  }

  async listQueues(): Promise<QueueBrief[]> {
    const db = Db.get();
    if (!db.ready()) {
      return [];
    }
    try {
      return await db.withResultSet(
        'SELECT q.id, q.title, q.created_at, COUNT(qi.song_id) AS cnt FROM queues q ' +
        'LEFT JOIN queue_items qi ON qi.queue_id = q.id GROUP BY q.id ORDER BY q.created_at DESC',
        [],
        (rs: relationalStore.ResultSet): QueueBrief[] => {
          const out: QueueBrief[] = [];
          while (rs.goToNextRow()) {
            const id = rs.getString(0);
            const title = rs.getString(1);
            const createdAt = rs.getLong(2);
            const n = rs.getLong(3);
            const brief = new QueueBrief();
            brief.id = id;
            brief.title = title.length > 0 ? title : L($r('app.string.queue_unnamed'));
            brief.songCount = n;
            brief.isActive = id === QUEUE_ID;
            brief.createdAt = createdAt;
            out.push(brief);
          }
          return out;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listQueues fail %{public}s', (e as Error).message);
      return [];
    }
  }

  // 以当前活动队列内容创建新队列(命名)
  async saveCurrentAs(title: string): Promise<boolean> {
    const db = Db.get();
    if (!db.ready() || this.list.length === 0) {
      return false;
    }
    const id = `q_${Date.now()}`;
    await db.saveQueue(id, title, this.list, this.currentOrderIndex, this.lastSavedPosMs,
      this.repeat, this.shuffled, this.originalList);
    this.bump();
    return true;
  }

  // 切换队列:持久化当前 → 载入目标(返回 songIds 供 PlayerController 接管播放)
  async switchTo(queueId: string): Promise<number[]> {
    this.persistNow();
    const db = Db.get();
    const snap = await db.loadQueueById(queueId);
    if (snap === null) {
      return [];
    }
    this.list = snap.songIds;
    this.originalList = snap.originalIds.length > 0 ? snap.originalIds.slice() : snap.songIds.slice();
    this.currentOrderIndex = Math.min(Math.max(0, snap.activeIndex), Math.max(0, this.list.length - 1));
    this.repeat = snap.repeat;
    this.shuffled = snap.shuffled;
    this.queueTitle = snap.title;
    this.restoredPosMs = Math.max(0, snap.posMs);
    this.lastSavedPosMs = this.restoredPosMs;
    this.bump();
    hilog.info(DOMAIN, TAG, 'switched to queue %{public}s n=%{public}d', queueId, this.list.length);
    return this.list;
  }

  async deleteQueue(queueId: string): Promise<void> {
    if (queueId === QUEUE_ID) {
      return;
    }
    await Db.get().deleteQueueById(queueId);
    this.bump();
  }

  bump(): void {
    AppStorage.setOrCreate('queueVer', (AppStorage.get<number>('queueVer') ?? 0) + 1);
  }

  currentSongId(): number {
    if (this.currentOrderIndex >= 0 && this.currentOrderIndex < this.list.length) {
      return this.list[this.currentOrderIndex];
    }
    return -1;
  }

  currentSong(): Song | null {
    const id = this.currentSongId();
    return id >= 0 ? LibraryStore.get().song(id) : null;
  }

  songAt(index: number): Song | null {
    if (index >= 0 && index < this.list.length) {
      return LibraryStore.get().song(this.list[index]);
    }
    return null;
  }

  // ===== 操作 =====

  setQueueNow(songs: Song[], startIndex: number, title: string): number {
    this.list = songs.map((s: Song): number => s.id);
    this.originalList = this.list.slice();
    this.shuffled = false;
    this.queueTitle = title;
    this.currentOrderIndex = Math.max(0, Math.min(startIndex, this.list.length - 1));
    this.scheduleSave();
    this.bump();
    return this.list[this.currentOrderIndex];
  }

  playNext(songId: number): void {
    if (this.list.length === 0) {
      this.list = [songId];
      this.originalList = this.list.slice();
      this.currentOrderIndex = 0;
    } else {
      const insertAt = this.currentOrderIndex + 1;
      this.list.splice(insertAt, 0, songId);
      if (this.shuffled) {
        const origIdx = this.originalList.indexOf(songId);
        if (origIdx < 0) {
          this.originalList.splice(this.currentOriginalIndex() + 1, 0, songId);
        }
      }
      // 若插在当前之前,当前索引不变;插在当前之后亦不变
    }
    this.scheduleSave();
    this.bump();
  }

  // 批量"下一首播放"(0.18.0 多选):按给定顺序依次插到当前曲之后,整体顺序保持
  playNextBatch(songIds: number[]): void {
    if (songIds.length === 0) {
      return;
    }
    let insertAt = this.list.length === 0 ? 0 : this.currentOrderIndex + 1;
    for (const id of songIds) {
      this.list.splice(insertAt, 0, id);
      if (this.shuffled && this.originalList.indexOf(id) < 0) {
        this.originalList.splice(this.currentOriginalIndex() + 1, 0, id);
      }
      insertAt++;
    }
    if (this.currentOrderIndex < 0 && this.list.length > 0) {
      this.currentOrderIndex = 0;
    }
    this.scheduleSave();
    this.bump();
    hilog.info(DOMAIN, TAG, 'playNextBatch n=%{public}d', songIds.length);
  }

  private currentOriginalIndex(): number {
    if (this.currentOrderIndex < 0 || this.currentOrderIndex >= this.list.length) {
      return -1;
    }
    return this.originalList.indexOf(this.list[this.currentOrderIndex]);
  }

  append(songIds: number[]): void {
    for (const id of songIds) {
      this.list.push(id);
      if (this.shuffled && this.originalList.indexOf(id) < 0) {
        this.originalList.push(id);
      }
    }
    if (this.currentOrderIndex < 0 && this.list.length > 0) {
      this.currentOrderIndex = 0;
    }
    this.scheduleSave();
    this.bump();
  }

  removeAt(orderIndex: number): boolean {
    if (orderIndex < 0 || orderIndex >= this.list.length) {
      return false;
    }
    const removedId = this.list[orderIndex];
    this.list.splice(orderIndex, 1);
    const origIdx = this.originalList.indexOf(removedId);
    if (origIdx >= 0) {
      this.originalList.splice(origIdx, 1);
    }
    if (orderIndex < this.currentOrderIndex) {
      this.currentOrderIndex--;
    } else if (orderIndex === this.currentOrderIndex) {
      if (this.currentOrderIndex >= this.list.length) {
        this.currentOrderIndex = this.list.length - 1;
      }
    }
    this.scheduleSave();
    this.bump();
    return true;
  }

  move(from: number, to: number): boolean {
    if (from < 0 || from >= this.list.length || to < 0 || to >= this.list.length || from === to) {
      return false;
    }
    const id = this.list[from];
    this.list.splice(from, 1);
    this.list.splice(to, 0, id);
    if (this.currentOrderIndex === from) {
      this.currentOrderIndex = to;
    } else if (from < this.currentOrderIndex && to >= this.currentOrderIndex) {
      this.currentOrderIndex--;
    } else if (from > this.currentOrderIndex && to <= this.currentOrderIndex) {
      this.currentOrderIndex++;
    }
    this.scheduleSave();
    this.bump();
    return true;
  }

  clear(): void {
    this.list = [];
    this.originalList = [];
    this.currentOrderIndex = -1;
    this.queueTitle = '';
    this.scheduleSave();
    this.bump();
  }

  locateCurrent(): number {
    return this.currentOrderIndex;
  }

  // ===== 播放顺序推进(由 PlayerController 调用) =====

  // 边界比较:下一曲与当前曲的 album/artist/folder 键是否一致
  private sameBoundary(a: Song | null, b: Song | null): boolean {
    if (a === null || b === null) {
      return false;
    }
    if (this.boundary === 'album') {
      return a.albumArtist + '\u0001' + a.displayAlbum() === b.albumArtist + '\u0001' + b.displayAlbum();
    }
    if (this.boundary === 'artist') {
      return a.displayArtist() === b.displayArtist();
    }
    if (this.boundary === 'folder') {
      return a.dirPath() === b.dirPath();
    }
    return true;
  }

  nextIndex(auto: boolean): number {
    if (this.list.length === 0) {
      return -1;
    }
    if (auto && this.repeat === RepeatMode.ONE) {
      return this.currentOrderIndex;
    }
    if (auto && this.stopAfterCurrent) {
      return -1; // 播完当前停止
    }
    // 随机模式(华为音乐/QQ音乐共识四态):next 随机跳且可循环;自然播完也随机续播。
    // 若用户设置了推进边界(album/artist/folder),自动推进只在同边界候选内随机,无候选则停止。
    if (this.shuffled && this.list.length > 1) {
      const curSong = this.songAt(this.currentOrderIndex);
      const pool: number[] = [];
      for (let i = 0; i < this.list.length; i++) {
        if (i === this.currentOrderIndex) {
          continue;
        }
        if (auto && this.boundary !== 'none' && !this.sameBoundary(curSong, this.songAt(i))) {
          continue;
        }
        pool.push(i);
      }
      if (pool.length === 0) {
        return -1;
      }
      // 智能随机(0.21.0):优先在"未近播"曲目中随机(排除当前曲);候选空则回落池内全随机
      if (SettingsService.get().smartShuffle) {
        this.refreshRecentAsync();
        if (this.recentIds.size > 0 && this.recentIds.size < this.list.length) {
          const cands: number[] = [];
          for (const idx of pool) {
            if (!this.recentIds.has(this.list[idx])) {
              cands.push(idx);
            }
          }
          if (cands.length > 0) {
            return cands[Math.floor(Math.random() * cands.length)];
          }
        }
      }
      return pool[Math.floor(Math.random() * pool.length)];
    }
    let next = -1;
    if (this.currentOrderIndex + 1 < this.list.length) {
      next = this.currentOrderIndex + 1;
    } else if (this.repeat === RepeatMode.ALL) {
      next = 0;
    }
    if (next >= 0 && this.boundary !== 'none' && auto) {
      // 跨出推进边界 → 停止(列表自然播尽时才判;手动切曲不受限)
      if (!this.sameBoundary(this.songAt(this.currentOrderIndex), this.songAt(next))) {
        return -1;
      }
    }
    return next;
  }

  setBoundary(b: string): void {
    const v = b === 'album' || b === 'artist' || b === 'folder' ? b : 'none';
    this.boundary = v;
    this.stopAfterCurrent = false; // 互斥:选边界推进即取消播完停止
    this.persistLoopExt();
    this.bump();
    hilog.info(DOMAIN, TAG, 'loop boundary -> %{public}s', v);
  }

  setStopAfterCurrent(on: boolean): void {
    this.stopAfterCurrent = on;
    if (on) {
      this.boundary = 'none';
    }
    this.persistLoopExt();
    this.bump();
    hilog.info(DOMAIN, TAG, 'stop after current -> %{public}s', String(on));
  }

  // 循环扩展持久化(app_settings;队列表结构不变)
  private persistLoopExt(): void {
    Db.get().setSetting('loopBoundary', this.boundary);
    Db.get().setSetting('stopAfterCurrent', this.stopAfterCurrent ? '1' : '0');
  }

  async restoreLoopExt(): Promise<void> {
    this.boundary = await Db.get().getSetting('loopBoundary', 'none');
    this.stopAfterCurrent = (await Db.get().getSetting('stopAfterCurrent', '0')) === '1';
  }

  prevIndex(): number {
    if (this.list.length === 0) {
      return -1;
    }
    if (this.currentOrderIndex - 1 >= 0) {
      return this.currentOrderIndex - 1;
    }
    if (this.repeat === RepeatMode.ALL) {
      return this.list.length - 1;
    }
    return 0;
  }

  setRepeat(mode: RepeatMode): void {
    this.repeat = mode;
    this.scheduleSave();
    this.bump();
  }

  // 统一播放模式读取(由 repeat + shuffled 推导)
  playMode(): PlayMode {
    if (this.shuffled) {
      return 'shuffle';
    }
    if (this.repeat === RepeatMode.ONE) {
      return 'one';
    }
    if (this.repeat === RepeatMode.ALL) {
      return 'loop';
    }
    return 'order';
  }

  setPlayMode(m: PlayMode): void {
    this.shuffled = m === 'shuffle';
    if (m === 'loop') {
      this.repeat = RepeatMode.ALL;
    } else if (m === 'one') {
      this.repeat = RepeatMode.ONE;
    } else {
      this.repeat = RepeatMode.OFF;
    }
    if (this.shuffled) {
      // 进入随机模式即预载近播集合(0.23.0 修复:此前首次 nextIndex 时异步缓存未落地,
      // 首选必走全随机回落,智能随机形同虚设)
      this.recentLoadedAt = 0;
      this.refreshRecentAsync();
    }
    this.scheduleSave();
    this.bump();
  }

  // 循环切换下一模式:顺序 → 列表循环 → 单曲 → 随机 → 顺序
  cyclePlayMode(): PlayMode {
    const cur = this.playMode();
    const next: PlayMode = cur === 'order' ? 'loop'
      : cur === 'loop' ? 'one' : cur === 'one' ? 'shuffle' : 'order';
    this.setPlayMode(next);
    return next;
  }

  cycleRepeat(): RepeatMode {
    const next = this.repeat === RepeatMode.OFF ? RepeatMode.ALL
      : this.repeat === RepeatMode.ALL ? RepeatMode.ONE : RepeatMode.OFF;
    this.setRepeat(next);
    return next;
  }

  toggleShuffle(): boolean {
    if (this.shuffled) {
      // 还原原序
      const curId = this.currentSongId();
      this.list = this.originalList.slice();
      this.shuffled = false;
      this.currentOrderIndex = curId >= 0 ? this.list.indexOf(curId) : this.currentOrderIndex;
    } else {
      if (this.originalList.length === 0) {
        this.originalList = this.list.slice();
      }
      const curId = this.currentSongId();
      const rest = this.list.slice();
      if (SettingsService.get().smartShuffle) {
        // 智能随机(0.21.0):近期已播曲目排到洗牌序列末段(首段全"新鲜"曲目),不重复一洗就抽到刚听过的
        this.refreshRecentAsync();
        const fresh: number[] = [];
        const recent: number[] = [];
        for (const id of rest) {
          if (this.recentIds.has(id)) {
            recent.push(id);
          } else {
            fresh.push(id);
          }
        }
        this.fisherYates(fresh);
        this.fisherYates(recent);
        this.list = fresh.concat(recent);
      } else {
        // Fisher-Yates
        this.fisherYates(rest);
        this.list = rest;
      }
      this.shuffled = true;
      this.currentOrderIndex = curId >= 0 ? this.list.indexOf(curId) : 0;
    }
    this.scheduleSave();
    this.bump();
    return this.shuffled;
  }

  jumpTo(orderIndex: number): number {
    if (orderIndex >= 0 && orderIndex < this.list.length) {
      this.currentOrderIndex = orderIndex;
      this.lastSavedPosMs = 0;
      this.scheduleSave();
      this.bump();
      return this.list[orderIndex];
    }
    return -1;
  }

  // ===== 持久化(防抖) =====

  private scheduleSave(): void {
    if (this.saveTimer >= 0) {
      clearTimeout(this.saveTimer);
    }
    this.saveTimer = setTimeout((): void => {
      this.saveTimer = -1;
      this.persistNow();
    }, 800) as number;
  }

  persistNow(activePosMs?: number): void {
    if (!Db.get().ready()) {
      return;
    }
    if (activePosMs !== undefined && Number.isFinite(activePosMs) && activePosMs >= 0) {
      this.lastSavedPosMs = Math.round(activePosMs);
    }
    Db.get().saveQueue(QUEUE_ID, this.queueTitle, this.list, this.currentOrderIndex,
      this.lastSavedPosMs, this.repeat, this.shuffled, this.originalList).then((): void => {
      hilog.debug(DOMAIN, TAG, 'queue persisted n=%{public}d idx=%{public}d pos=%{public}d',
        this.list.length, this.currentOrderIndex, this.lastSavedPosMs);
    });
  }

  async restore(): Promise<boolean> {
    const saved = await Db.get().loadLastQueue();
    if (saved === null) {
      return false;
    }
    this.list = saved.songIds;
    this.originalList = saved.originalIds.length > 0 ? saved.originalIds.slice() : saved.songIds.slice();
    this.currentOrderIndex = Math.min(Math.max(0, saved.activeIndex), this.list.length - 1);
    this.repeat = saved.repeat;
    this.shuffled = saved.shuffled;
    this.queueTitle = saved.title;
    this.restoredPosMs = Math.max(0, saved.posMs);
    this.lastSavedPosMs = this.restoredPosMs;
    this.bump();
    hilog.info(DOMAIN, TAG, 'queue restored n=%{public}d idx=%{public}d pos=%{public}d',
      this.list.length, this.currentOrderIndex, this.restoredPosMs);
    return true;
  }
}

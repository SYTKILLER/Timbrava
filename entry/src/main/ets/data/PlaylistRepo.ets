// 歌单仓库:共享 Db.ets 单一 RdbStore 连接(避免双连接 SQLITE_BUSY 与列映射漂移)。
// 变更后通过 AppStorage 'libVer' 广播刷新(歌单页 @StorageProp('libVer') 订阅)。
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Song } from './Model';
import { Db } from './Db';

const TAG = '[Timbrava][PlaylistRepo]';
const DOMAIN = 0x0001;

export class PlaylistInfo {
  id: number = 0;
  name: string = '';
  songCount: number = 0;
  createdAt: number = 0;
}

// ============ 规则式智能歌单(0.18.0) ============

// 规则字段:文本包含类 artist/album/genre/codec(value);
// 条件类 fav(收藏)/played(播放次数≥num)/addedDays(最近 num 天入库)/
// minRate(采样率≥num Hz)/minBits(位深≥num)/minYear/maxYear(年份区间)/minDur(时长≥num 秒)
export class SmartRule {
  field: string = 'genre';
  value: string = '';
  num: number = 0;

  static of(field: string): SmartRule {
    const r = new SmartRule();
    r.field = field;
    if (field === 'played') {
      r.num = 1;
    } else if (field === 'addedDays') {
      r.num = 30;
    } else if (field === 'minRate') {
      r.num = 96000;
    } else if (field === 'minBits') {
      r.num = 24;
    } else if (field === 'minYear') {
      r.num = 1980;
    } else if (field === 'maxYear') {
      r.num = 2030;
    } else if (field === 'minDur') {
      r.num = 180;
    } else if (field === 'codec') {
      r.value = 'flac';
    }
    return r;
  }
}

// 列表行(歌单页)
export class SmartPlInfo {
  id: number = 0;
  name: string = '';
  ruleCount: number = 0;
  sortBy: string = 'added';
  limitN: number = 0;
  createdAt: number = 0;
}

// 编辑页完整行
export class SmartPlFull {
  id: number = 0;
  name: string = '';
  rules: SmartRule[] = [];
  sortBy: string = 'added';
  limitN: number = 0;
}

// 规则 → SQL 片段(全部参数化,无拼接注入面)
class SmartQueryParts {
  from: string = 'FROM songs s';
  where: string = '';
  args: Array<string | number> = [];
  orderBy: string = 'ORDER BY s.date_added DESC';
  limitSql: string = '';
}

// 规则 JSON 序列化/反序列化(ArkTS 严格类型:逐字段手工映射)
export function smartRulesToJson(rules: SmartRule[]): string {
  const arr: Array<Record<string, Object>> = [];
  for (const r of rules) {
    arr.push({ 'f': r.field, 'v': r.value, 'n': r.num } as Record<string, Object>);
  }
  return JSON.stringify(arr);
}

export function smartRulesFromJson(json: string): SmartRule[] {
  const out: SmartRule[] = [];
  try {
    const arr = JSON.parse(json) as Array<Record<string, Object>>;
    for (const o of arr) {
      const r = new SmartRule();
      r.field = String(o['f'] ?? 'genre');
      r.value = String(o['v'] ?? '');
      r.num = Number(o['n'] ?? 0);
      out.push(r);
    }
  } catch (e) {
    return out;
  }
  return out;
}

export class PlaylistRepo {
  private static instance: PlaylistRepo | null = null;

  static get(): PlaylistRepo {
    if (PlaylistRepo.instance === null) {
      PlaylistRepo.instance = new PlaylistRepo();
    }
    return PlaylistRepo.instance;
  }

  // 共享 Db 单一连接;幂等
  async init(context: common.Context): Promise<void> {
    if (!Db.get().ready()) {
      await Db.get().init(context);
    }
    hilog.info(DOMAIN, TAG, 'init ok (shared Db store)');
  }

  private storeOrThrow(): relationalStore.RdbStore {
    return Db.get().storeOrThrow();
  }

  // 变更广播:复用 libVer 作为统一刷新信号
  private bump(): void {
    AppStorage.setOrCreate('libVer', (AppStorage.get<number>('libVer') ?? 0) + 1);
  }

  // ============ 歌单 CRUD ============

  async listPlaylists(): Promise<PlaylistInfo[]> {
    try {
      return await Db.get().withResultSet(
        `SELECT p.id, p.name, p.created_at,
          (SELECT COUNT(*) FROM playlist_songs ps WHERE ps.playlist_id = p.id) AS song_count
         FROM playlists p ORDER BY p.sort ASC, p.id ASC`,
        [],
        (rs: relationalStore.ResultSet): PlaylistInfo[] => {
          const out: PlaylistInfo[] = [];
          while (rs.goToNextRow()) {
            const info = new PlaylistInfo();
            info.id = rs.getLong(rs.getColumnIndex('id'));
            info.name = rs.getString(rs.getColumnIndex('name'));
            info.createdAt = rs.getLong(rs.getColumnIndex('created_at'));
            info.songCount = rs.getLong(rs.getColumnIndex('song_count'));
            out.push(info);
          }
          return out;
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'listPlaylists fail %{public}s', (e as Error).message);
      return [];
    }
  }

  async findPlaylistIdByName(name: string): Promise<number> {
    const trimmed = name.trim();
    if (trimmed.length === 0) {
      return -1;
    }
    try {
      return await Db.get().withResultSet('SELECT id FROM playlists WHERE name = ? LIMIT 1', [trimmed],
        (rs: relationalStore.ResultSet): number => rs.goToFirstRow() ? rs.getLong(0) : -1);
    } catch (e) {
      return -1;
    }
  }

  // 事务内创建或查找重名歌单(供 BackupService.restore 在外层事务内安全复用)
  async createPlaylistCore(st: relationalStore.RdbStore, name: string): Promise<number> {
    const trimmed = name.trim();
    if (trimmed.length === 0) {
      return -1;
    }
    const existing = await Db.get().withResultSet('SELECT id FROM playlists WHERE name = ? LIMIT 1', [trimmed],
      (rs: relationalStore.ResultSet): number => rs.goToFirstRow() ? rs.getLong(0) : -1);
    if (existing > 0) {
      return -1;
    }
    const maxSort = await Db.get().withResultSet('SELECT COALESCE(MAX(sort), 0) AS ms FROM playlists', [],
      (rs: relationalStore.ResultSet): number => rs.goToFirstRow() ? rs.getLong(rs.getColumnIndex('ms')) : 0);
    const bucket: relationalStore.ValuesBucket = {
      'name': trimmed, 'created_at': Date.now(), 'sort': maxSort + 1
    };
    return st.insert('playlists', bucket);
  }

  // 重名(或空名)返回 -1
  async createPlaylist(name: string): Promise<number> {
    const trimmed = name.trim();
    if (trimmed.length === 0) {
      return -1;
    }
    try {
      const rowId = await Db.get().runInTransaction(async (st: relationalStore.RdbStore): Promise<number> => {
        return this.createPlaylistCore(st, trimmed);
      });
      if (rowId > 0) {
        this.bump();
        hilog.info(DOMAIN, TAG, 'created %{public}s id=%{public}d', trimmed, rowId);
      }
      return rowId;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'createPlaylist fail %{public}s', (e as Error).message);
      return -1;
    }
  }

  // 级联删除 playlist_songs(事务保护)
  async deletePlaylist(id: number): Promise<void> {
    try {
      await Db.get().runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
        await st.executeSql('DELETE FROM playlist_songs WHERE playlist_id = ?', [id]);
        await st.executeSql('DELETE FROM playlists WHERE id = ?', [id]);
      });
      this.bump();
      hilog.info(DOMAIN, TAG, 'deleted playlist %{public}d', id);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'deletePlaylist fail %{public}s', (e as Error).message);
    }
  }

  // 新名重复/为空返回 false
  async renamePlaylist(id: number, newName: string): Promise<boolean> {
    const trimmed = newName.trim();
    if (trimmed.length === 0) {
      return false;
    }
    try {
      const exists = await Db.get().withResultSet('SELECT id FROM playlists WHERE name = ? AND id != ?', [trimmed, id],
        (rs: relationalStore.ResultSet): boolean => rs.goToFirstRow());
      if (exists) {
        return false;
      }
      const st = this.storeOrThrow();
      const pred = new relationalStore.RdbPredicates('playlists');
      pred.equalTo('id', id);
      const bucket: relationalStore.ValuesBucket = { 'name': trimmed };
      const n = await st.update(bucket, pred);
      if (n > 0) {
        this.bump();
      }
      return n > 0;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'renamePlaylist fail %{public}s', (e as Error).message);
      return false;
    }
  }

  // ============ 歌单内歌曲 ============

  async addSongsCore(st: relationalStore.RdbStore, playlistId: number, songIds: number[], dedup: boolean = false): Promise<void> {
    if (playlistId <= 0 || songIds.length === 0) {
      return;
    }
    const maxPos = await Db.get().withResultSet(
      'SELECT COALESCE(MAX(position), -1) AS mp FROM playlist_songs WHERE playlist_id = ?', [playlistId],
      (rs: relationalStore.ResultSet): number => rs.goToFirstRow() ? rs.getLong(rs.getColumnIndex('mp')) : -1);
    const existingIds = dedup ? await Db.get().withResultSet(
      'SELECT song_id FROM playlist_songs WHERE playlist_id = ?', [playlistId],
      (rs: relationalStore.ResultSet): Set<number> => {
        const s = new Set<number>();
        while (rs.goToNextRow()) {
          s.add(rs.getLong(0));
        }
        return s;
      }) : new Set<number>();
    let pos = maxPos;
    for (const sid of songIds) {
      if (dedup && existingIds.has(sid)) {
        continue;
      }
      pos += 1;
      const bucket: relationalStore.ValuesBucket = {
        'playlist_id': playlistId, 'song_id': sid, 'position': pos
      };
      await st.insert('playlist_songs', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
      if (dedup) {
        existingIds.add(sid);
      }
    }
  }

  // 追加到尾部(position = max + 1..;拦截 playlistId <= 0 + 事务保护)
  async addSongs(playlistId: number, songIds: number[]): Promise<void> {
    if (playlistId <= 0 || songIds.length === 0) {
      return;
    }
    try {
      await Db.get().runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
        await this.addSongsCore(st, playlistId, songIds, false);
      });
      this.bump();
      hilog.info(DOMAIN, TAG, 'addSongs pl=%{public}d n=%{public}d', playlistId, songIds.length);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'addSongs fail %{public}s', (e as Error).message);
    }
  }

  // 移除指定位置,后续 position 前移(事务 + 负偏置两段更新,避免 SQLite 行访问序触发 UNIQUE 冲突)
  async removeSongAt(playlistId: number, position: number): Promise<void> {
    try {
      await Db.get().runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
        await st.executeSql('DELETE FROM playlist_songs WHERE playlist_id = ? AND position = ?', [playlistId, position]);
        await st.executeSql(
          'UPDATE playlist_songs SET position = -(position + 1000000) WHERE playlist_id = ? AND position > ?',
          [playlistId, position]);
        await st.executeSql(
          'UPDATE playlist_songs SET position = (-position) - 1000001 WHERE playlist_id = ? AND position < 0',
          [playlistId]);
      });
      this.bump();
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'removeSongAt fail %{public}s', (e as Error).message);
    }
  }

  // JOIN songs 表按 position 排序
  async getPlaylistSongs(playlistId: number): Promise<Song[]> {
    try {
      return await Db.get().withResultSet(
        'SELECT s.* FROM playlist_songs ps JOIN songs s ON s.id = ps.song_id WHERE ps.playlist_id = ? ORDER BY ps.position ASC',
        [playlistId],
        (rs: relationalStore.ResultSet): Song[] => {
          const out: Song[] = [];
          while (rs.goToNextRow()) {
            out.push(Db.rowToSong(rs));
          }
          return out;
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getPlaylistSongs fail %{public}s', (e as Error).message);
      return [];
    }
  }

  // ============ 规则式智能歌单(0.18.0) ============

  async listSmartPls(): Promise<SmartPlInfo[]> {
    try {
      return await Db.get().withResultSet(
        'SELECT id, name, rules, sort_by, limit_n, created_at FROM smart_playlists ORDER BY created_at ASC', [],
        (rs: relationalStore.ResultSet): SmartPlInfo[] => {
          const out: SmartPlInfo[] = [];
          while (rs.goToNextRow()) {
            const info = new SmartPlInfo();
            info.id = rs.getLong(rs.getColumnIndex('id'));
            info.name = rs.getString(rs.getColumnIndex('name'));
            info.ruleCount = smartRulesFromJson(rs.getString(rs.getColumnIndex('rules'))).length;
            info.sortBy = rs.getString(rs.getColumnIndex('sort_by'));
            info.limitN = rs.getLong(rs.getColumnIndex('limit_n'));
            info.createdAt = rs.getLong(rs.getColumnIndex('created_at'));
            out.push(info);
          }
          return out;
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'listSmartPls fail %{public}s', (e as Error).message);
      return [];
    }
  }

  async getSmartPl(id: number): Promise<SmartPlFull | null> {
    try {
      return await Db.get().withResultSet(
        'SELECT id, name, rules, sort_by, limit_n FROM smart_playlists WHERE id = ?', [id],
        (rs: relationalStore.ResultSet): SmartPlFull | null => {
          if (!rs.goToFirstRow()) {
            return null;
          }
          const full = new SmartPlFull();
          full.id = rs.getLong(rs.getColumnIndex('id'));
          full.name = rs.getString(rs.getColumnIndex('name'));
          full.rules = smartRulesFromJson(rs.getString(rs.getColumnIndex('rules')));
          full.sortBy = rs.getString(rs.getColumnIndex('sort_by'));
          full.limitN = rs.getLong(rs.getColumnIndex('limit_n'));
          return full;
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getSmartPl %{public}d fail %{public}s', id, (e as Error).message);
      return null;
    }
  }

  // 重名/空名/无规则返回 -1
  async createSmartPl(name: string, rules: SmartRule[], sortBy: string, limitN: number): Promise<number> {
    const trimmed = name.trim();
    if (trimmed.length === 0 || rules.length === 0) {
      return -1;
    }
    try {
      const exists = await Db.get().withResultSet('SELECT id FROM smart_playlists WHERE name = ?', [trimmed],
        (rs: relationalStore.ResultSet): boolean => rs.goToFirstRow());
      if (exists) {
        return -1;
      }
      const st = this.storeOrThrow();
      const bucket: relationalStore.ValuesBucket = {
        'name': trimmed, 'rules': smartRulesToJson(rules), 'sort_by': sortBy,
        'limit_n': Number.isFinite(limitN) ? Math.max(0, Math.round(limitN)) : 0, 'created_at': Date.now()
      };
      const rowId = await st.insert('smart_playlists', bucket);
      this.bump();
      hilog.info(DOMAIN, TAG, 'smart pl created %{public}s rules=%{public}d', trimmed, rules.length);
      return rowId;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'createSmartPl fail %{public}s', (e as Error).message);
      return -1;
    }
  }

  async updateSmartPl(id: number, name: string, rules: SmartRule[], sortBy: string, limitN: number): Promise<boolean> {
    const trimmed = name.trim();
    if (trimmed.length === 0 || rules.length === 0) {
      return false;
    }
    try {
      const exists = await Db.get().withResultSet('SELECT id FROM smart_playlists WHERE name = ? AND id != ?', [trimmed, id],
        (rs: relationalStore.ResultSet): boolean => rs.goToFirstRow());
      if (exists) {
        return false;
      }
      const st = this.storeOrThrow();
      const pred = new relationalStore.RdbPredicates('smart_playlists');
      pred.equalTo('id', id);
      const bucket: relationalStore.ValuesBucket = {
        'name': trimmed, 'rules': smartRulesToJson(rules), 'sort_by': sortBy,
        'limit_n': Number.isFinite(limitN) ? Math.max(0, Math.round(limitN)) : 0
      };
      const n = await st.update(bucket, pred);
      if (n > 0) {
        this.bump();
      }
      return n > 0;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'updateSmartPl fail %{public}s', (e as Error).message);
      return false;
    }
  }

  async deleteSmartPl(id: number): Promise<void> {
    try {
      const st = this.storeOrThrow();
      const pred = new relationalStore.RdbPredicates('smart_playlists');
      pred.equalTo('id', id);
      await st.delete(pred);
      this.bump();
      hilog.info(DOMAIN, TAG, 'smart pl deleted %{public}d', id);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'deleteSmartPl fail %{public}s', (e as Error).message);
    }
  }

  // 规则 → SQL 片段(全部参数化;文本包含 LIKE,数值/存在类为精确条件,多规则 AND 连接)
  private buildSmartQuery(rules: SmartRule[], sortBy: string, limitN: number): SmartQueryParts {
    const p = new SmartQueryParts();
    const conds: string[] = [];
    const args: Array<string | number> = [];
    for (const r of rules) {
      const v = r.value.trim();
      if ((r.field === 'artist' || r.field === 'album' || r.field === 'genre' || r.field === 'codec')
        && v.length === 0) {
        continue; // 空文本条件跳过(不构成过滤)
      }
      if (r.field === 'artist') {
        const esc = `%${Db.escapeLike(v)}%`;
        conds.push("(s.artist LIKE ? ESCAPE '\\' OR s.album_artist LIKE ? ESCAPE '\\')");
        args.push(esc, esc);
      } else if (r.field === 'album') {
        conds.push("s.album LIKE ? ESCAPE '\\'");
        args.push(`%${Db.escapeLike(v)}%`);
      } else if (r.field === 'genre') {
        conds.push("s.genre LIKE ? ESCAPE '\\'");
        args.push(`%${Db.escapeLike(v)}%`);
      } else if (r.field === 'codec') {
        conds.push('s.codec = ?');
        args.push(v.toLowerCase());
      } else if (r.field === 'fav') {
        conds.push('EXISTS(SELECT 1 FROM favorites f WHERE f.song_id = s.id)');
      } else if (r.field === 'played') {
        if (r.num <= 0) {
          continue;
        }
        conds.push('EXISTS(SELECT 1 FROM play_count pc2 WHERE pc2.song_id = s.id AND pc2.count >= ?)');
        args.push(Math.round(r.num));
      } else if (r.field === 'addedDays') {
        if (r.num <= 0) {
          continue;
        }
        conds.push('s.date_added >= ?');
        args.push(Date.now() - Math.round(r.num) * 86400000);
      } else if (r.field === 'minRate') {
        if (r.num <= 0) {
          continue;
        }
        conds.push('s.sample_rate >= ?');
        args.push(Math.round(r.num));
      } else if (r.field === 'minBits') {
        if (r.num <= 0) {
          continue;
        }
        conds.push('s.bit_depth >= ?');
        args.push(Math.round(r.num));
      } else if (r.field === 'minYear') {
        if (r.num <= 0) {
          continue;
        }
        conds.push('s.year >= ?');
        args.push(Math.round(r.num));
      } else if (r.field === 'maxYear') {
        if (r.num <= 0) {
          continue;
        }
        conds.push('(s.year > 0 AND s.year <= ?)');
        args.push(Math.round(r.num));
      } else if (r.field === 'minDur') {
        if (r.num <= 0) {
          continue;
        }
        conds.push('s.duration_ms >= ?');
        args.push(Math.round(r.num) * 1000);
      }
    }
    if (conds.length > 0) {
      p.where = ' WHERE ' + conds.join(' AND ');
    }
    p.args = args;
    // 排序:播放次数排序需要 JOIN
    if (sortBy === 'plays') {
      p.from = 'FROM songs s LEFT JOIN play_count pc ON pc.song_id = s.id';
      p.orderBy = 'ORDER BY pc.count DESC, s.title COLLATE NOCASE ASC';
    } else {
      p.from = 'FROM songs s';
      if (sortBy === 'title') {
        p.orderBy = 'ORDER BY s.title COLLATE NOCASE ASC';
      } else if (sortBy === 'artist') {
        p.orderBy = 'ORDER BY s.artist COLLATE NOCASE ASC, s.title COLLATE NOCASE ASC';
      } else if (sortBy === 'album') {
        p.orderBy = 'ORDER BY s.album COLLATE NOCASE ASC, s.disc_no ASC, s.track_no ASC';
      } else if (sortBy === 'duration') {
        p.orderBy = 'ORDER BY s.duration_ms DESC';
      } else {
        p.orderBy = 'ORDER BY s.date_added DESC'; // 默认最近添加
      }
    }
    if (Number.isFinite(limitN) && limitN > 0) {
      p.limitSql = ' LIMIT ?';
      p.args.push(Math.round(limitN));
    }
    return p;
  }

  // 智能歌单动态取曲:规则永远随曲库实时求值(无物化,无需刷新时机)
  async getSmartPlSongs(id: number): Promise<Song[]> {
    try {
      const full = await this.getSmartPl(id);
      if (full === null || full.rules.length === 0) {
        return [];
      }
      const q = this.buildSmartQuery(full.rules, full.sortBy, full.limitN);
      return await Db.get().withResultSet(`SELECT s.* ${q.from} ${q.where} ${q.orderBy} ${q.limitSql}`, q.args,
        (rs: relationalStore.ResultSet): Song[] => {
          const out: Song[] = [];
          while (rs.goToNextRow()) {
            out.push(Db.rowToSong(rs));
          }
          return out;
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getSmartPlSongs %{public}d fail %{public}s', id, (e as Error).message);
      return [];
    }
  }

  // 智能列表:recent = history 最近 20 首去重;added = date_added DESC 50;most = play_count count DESC 50
  async getSmartSongs(kind: string): Promise<Song[]> {
    let sql = '';
    if (kind === 'recent') {
      sql = 'SELECT s.* FROM songs s JOIN ' +
        '(SELECT song_id, MAX(played_at) AS latest FROM history GROUP BY song_id) h ON h.song_id = s.id ' +
        'ORDER BY h.latest DESC LIMIT 20';
    } else if (kind === 'added') {
      sql = 'SELECT s.* FROM songs s WHERE s.date_added > 0 ORDER BY s.date_added DESC LIMIT 50';
    } else if (kind === 'most') {
      sql = 'SELECT s.* FROM songs s JOIN play_count pc ON pc.song_id = s.id ORDER BY pc.count DESC LIMIT 50';
    } else {
      return [];
    }
    try {
      return await Db.get().withResultSet(sql, [],
        (rs: relationalStore.ResultSet): Song[] => {
          const out: Song[] = [];
          while (rs.goToNextRow()) {
            out.push(Db.rowToSong(rs));
          }
          return out;
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getSmartSongs %{public}s fail %{public}s', kind, (e as Error).message);
      return [];
    }
  }

  // 播放历史占位:统计已由 PlayerController → Db.recordPlay 落库,勿在此重复记录
  async recordPlayHistory(songId: number, msPlayed: number): Promise<void> {
    // TODO(P1): 当前经 Db.recordPlay(songId, msPlayed) 统一写 history + play_count。
    // 若后续要把统计入口迁到本仓库,再在此实现并移除 PlayerController 的直写。
    hilog.debug(DOMAIN, TAG, 'recordPlayHistory noop song=%{public}d ms=%{public}d', songId, msPlayed);
  }
}

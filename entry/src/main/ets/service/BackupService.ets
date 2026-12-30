// 备份恢复(#50):设置/歌单/智能歌单/收藏/队列/EQ 预设与作用域/播放统计与历史/每曲进度/歌词缓存/黑名单 → JSON。
// 导出经 DocumentViewPicker.save、导入经 select(零权限模式);歌曲本体不备份(重扫恢复),
// 关联曲目按 path 映射,失配时按 fp → hash 重挂;全流程事务保护、过滤内部迁移键与设备键。
import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from '../data/Db';
import { Song, RepeatMode } from '../data/Model';
import { LibraryStore } from '../data/LibraryStore';
import { PlaylistRepo } from '../data/PlaylistRepo';
import { QueueService } from './QueueService';
import { SettingsService, PlayerBridge } from './SettingsService';
import { ScanService } from '../data/ScanService';

const TAG = '[Timbrava][Backup]';
const DOMAIN = 0x0001;
const BACKUP_VERSION = 2;
const MAX_IMPORT_BYTES = 20 * 1024 * 1024; // 20MB 导入上限防 OOM
const MAX_HISTORY_EXPORT = 2000;

// 内部迁移标志与设备绑定键:不导出也不覆盖导入
const SKIP_SETTING_KEYS: Set<string> = new Set<string>([
  'dbSongsUnique2',
  'dbSongsHash1',
  'dbSongsFp1',
  'dateAddedBackfill1',
  'cardFormIds'
]);

class PlRow {
  id: number = 0;
  name: string = '';
}

class QRow {
  id: string = '';
  title: string = '';
  activeIndex: number = 0;
  repeatMode: number = 0;
  shuffled: boolean = false;
}

export class BackupService {
  static async exportAll(): Promise<boolean> {
    const ctx = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (ctx === null || ctx === undefined) {
      return false;
    }
    let f: fs.File | null = null;
    try {
      const data = await BackupService.collect();
      const opts = new picker.DocumentSaveOptions();
      opts.newFileNames = [`timbrava_backup_${new Date().toISOString().substring(0, 10)}.json`];
      const docPicker = new picker.DocumentViewPicker(ctx as common.UIAbilityContext);
      const uris = await docPicker.save(opts);
      if (uris === undefined || uris.length === 0) {
        return false;
      }
      const enc = new util.TextEncoder();
      const bytes = enc.encodeInto(data);
      f = fs.openSync(uris[0], fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      fs.writeSync(f.fd, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
      hilog.info(DOMAIN, TAG, 'exported %{public}d bytes', bytes.length);
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'export fail %{public}s', (e as Error).message);
      return false;
    } finally {
      if (f !== null) {
        try {
          fs.closeSync(f);
        } catch (e2) {
        }
      }
    }
  }

  private static async collect(): Promise<string> {
    const db = Db.get();
    if (!db.ready()) {
      throw new Error('db not ready');
    }
    const backup: Record<string, Object> = {};
    backup['kind'] = 'timbrava-backup';
    backup['version'] = BACKUP_VERSION;

    // app_settings(过滤内部迁移键与设备卡片 id)
    const settings: Array<Array<string>> = await db.withResultSet('SELECT key, value FROM app_settings', [],
      (rs: relationalStore.ResultSet): Array<Array<string>> => {
        const out: Array<Array<string>> = [];
        while (rs.goToNextRow()) {
          const k = rs.getString(0);
          if (!SKIP_SETTING_KEYS.has(k)) {
            out.push([k, rs.getString(1)]);
          }
        }
        return out;
      });
    backup['settings'] = settings;

    // 歌单(先收父行再查子行,消除嵌套游标)
    const plRows = await db.withResultSet('SELECT id, name FROM playlists ORDER BY id', [],
      (rs: relationalStore.ResultSet): PlRow[] => {
        const list: PlRow[] = [];
        while (rs.goToNextRow()) {
          const r = new PlRow();
          r.id = rs.getLong(0);
          r.name = rs.getString(1);
          list.push(r);
        }
        return list;
      });
    const playlists: Array<Record<string, Object>> = [];
    for (const pr of plRows) {
      const items = await db.withResultSet(
        'SELECT s.path FROM playlist_songs ps JOIN songs s ON s.id = ps.song_id ' +
        'WHERE ps.playlist_id = ? ORDER BY ps.position', [pr.id],
        (rs: relationalStore.ResultSet): string[] => {
          const arr: string[] = [];
          while (rs.goToNextRow()) {
            arr.push(rs.getString(0));
          }
          return arr;
        });
      const pl: Record<string, Object> = {};
      pl['name'] = pr.name;
      pl['songs'] = items;
      playlists.push(pl);
    }
    backup['playlists'] = playlists;

    // 规则式智能歌单
    const smartPlaylists = await db.withResultSet(
      'SELECT name, rules, sort_by, limit_n, created_at FROM smart_playlists ORDER BY id', [],
      (rs: relationalStore.ResultSet): Array<Record<string, Object>> => {
        const list: Array<Record<string, Object>> = [];
        while (rs.goToNextRow()) {
          const sp: Record<string, Object> = {};
          sp['name'] = rs.getString(0);
          sp['rules'] = rs.getString(1);
          sp['sortBy'] = rs.getString(2);
          sp['limitN'] = rs.getLong(3);
          sp['createdAt'] = rs.getLong(4);
          list.push(sp);
        }
        return list;
      });
    backup['smartPlaylists'] = smartPlaylists;

    // 收藏
    const favs = await db.withResultSet(
      'SELECT s.path FROM favorites f JOIN songs s ON s.id = f.song_id ORDER BY f.created_at DESC', [],
      (rs: relationalStore.ResultSet): string[] => {
        const list: string[] = [];
        while (rs.goToNextRow()) {
          list.push(rs.getString(0));
        }
        return list;
      });
    backup['favorites'] = favs;

    // 队列(先收父行再查子行)
    const qRows = await db.withResultSet('SELECT id, title, active_index, repeat_mode, shuffle_order FROM queues', [],
      (rs: relationalStore.ResultSet): QRow[] => {
        const list: QRow[] = [];
        while (rs.goToNextRow()) {
          const r = new QRow();
          r.id = rs.getString(0);
          r.title = rs.getString(1);
          r.activeIndex = rs.getLong(2);
          r.repeatMode = rs.getLong(3);
          r.shuffled = rs.getString(4).length > 0;
          list.push(r);
        }
        return list;
      });
    const queues: Array<Record<string, Object>> = [];
    for (const qr of qRows) {
      const paths = await db.withResultSet(
        'SELECT s.path FROM queue_items qi JOIN songs s ON s.id = qi.song_id WHERE qi.queue_id = ? ORDER BY qi.position',
        [qr.id],
        (rs: relationalStore.ResultSet): string[] => {
          const arr: string[] = [];
          while (rs.goToNextRow()) {
            arr.push(rs.getString(0));
          }
          return arr;
        });
      const q: Record<string, Object> = {};
      q['id'] = qr.id;
      q['title'] = qr.title;
      q['activeIndex'] = qr.activeIndex;
      q['repeatMode'] = qr.repeatMode;
      q['shuffled'] = qr.shuffled;
      q['songPaths'] = paths;
      queues.push(q);
    }
    backup['queues'] = queues;

    // EQ 预设
    const eqPresets = await db.withResultSet('SELECT name, bands FROM eq_presets', [],
      (rs: relationalStore.ResultSet): Array<Record<string, Object>> => {
        const list: Array<Record<string, Object>> = [];
        while (rs.goToNextRow()) {
          const e: Record<string, Object> = {};
          e['name'] = rs.getString(0);
          e['bands'] = rs.getString(1);
          list.push(e);
        }
        return list;
      });
    backup['eqPresets'] = eqPresets;

    // EQ 作用域覆盖(song:{id} 转 path 便于跨库重挂,album:* 原样保留)
    const idToPath: Map<number, string> = await db.withResultSet('SELECT id, path FROM songs', [],
      (rs: relationalStore.ResultSet): Map<number, string> => {
        const m = new Map<number, string>();
        while (rs.goToNextRow()) {
          m.set(rs.getLong(0), rs.getString(1));
        }
        return m;
      });
    const eqAssigns = await db.withResultSet('SELECT target, bands FROM eq_assign', [],
      (rs: relationalStore.ResultSet): Array<Record<string, Object>> => {
        const list: Array<Record<string, Object>> = [];
        while (rs.goToNextRow()) {
          const target = rs.getString(0);
          const bands = rs.getString(1);
          const rec: Record<string, Object> = {};
          if (target.startsWith('song:')) {
            const sid = parseInt(target.substring(5), 10);
            const sp = Number.isFinite(sid) ? idToPath.get(sid) : undefined;
            if (sp === undefined) {
              continue;
            }
            rec['songPath'] = sp;
          } else {
            rec['target'] = target;
          }
          rec['bands'] = bands;
          list.push(rec);
        }
        return list;
      });
    backup['eqAssigns'] = eqAssigns;

    // 每曲进度记忆
    const trackPos = await db.withResultSet(
      'SELECT s.path, tp.pos_ms, tp.updated_at FROM track_pos tp JOIN songs s ON s.id = tp.song_id WHERE tp.pos_ms > 0', [],
      (rs: relationalStore.ResultSet): Array<Record<string, Object>> => {
        const list: Array<Record<string, Object>> = [];
        while (rs.goToNextRow()) {
          const rec: Record<string, Object> = {};
          rec['path'] = rs.getString(0);
          rec['posMs'] = rs.getLong(1);
          rec['updatedAt'] = rs.getLong(2);
          list.push(rec);
        }
        return list;
      });
    backup['trackPos'] = trackPos;

    // 播放计数
    const playCounts = await db.withResultSet(
      'SELECT s.path, pc.count, pc.total_ms, pc.last_played FROM play_count pc JOIN songs s ON s.id = pc.song_id', [],
      (rs: relationalStore.ResultSet): Array<Record<string, Object>> => {
        const list: Array<Record<string, Object>> = [];
        while (rs.goToNextRow()) {
          const rec: Record<string, Object> = {};
          rec['path'] = rs.getString(0);
          rec['count'] = rs.getLong(1);
          rec['totalMs'] = rs.getLong(2);
          rec['lastPlayed'] = rs.getLong(3);
          list.push(rec);
        }
        return list;
      });
    backup['playCounts'] = playCounts;

    // 近期播放历史(上限 2000 条控制体积)
    const history = await db.withResultSet(
      'SELECT s.path, h.played_at, h.ms_played FROM history h JOIN songs s ON s.id = h.song_id ORDER BY h.played_at DESC LIMIT ?',
      [MAX_HISTORY_EXPORT],
      (rs: relationalStore.ResultSet): Array<Record<string, Object>> => {
        const list: Array<Record<string, Object>> = [];
        while (rs.goToNextRow()) {
          const rec: Record<string, Object> = {};
          rec['path'] = rs.getString(0);
          rec['playedAt'] = rs.getLong(1);
          rec['msPlayed'] = rs.getLong(2);
          list.push(rec);
        }
        return list;
      });
    backup['history'] = history;

    // 歌词缓存(含用户手工打轴/编辑保存的歌词)
    const lyricsCache = await db.withResultSet(
      "SELECT s.path, lc.lrc, lc.source, lc.offset_ms FROM lyrics_cache lc JOIN songs s ON s.id = lc.song_id WHERE lc.lrc != ''",
      [],
      (rs: relationalStore.ResultSet): Array<Record<string, Object>> => {
        const list: Array<Record<string, Object>> = [];
        while (rs.goToNextRow()) {
          const rec: Record<string, Object> = {};
          rec['path'] = rs.getString(0);
          rec['lrc'] = rs.getString(1);
          rec['source'] = rs.getLong(2);
          rec['offsetMs'] = rs.getLong(3);
          list.push(rec);
        }
        return list;
      });
    backup['lyricsCache'] = lyricsCache;

    // 黑名单
    const blacklist = await db.withResultSet('SELECT path FROM incl_excl WHERE type = 1', [],
      (rs: relationalStore.ResultSet): string[] => {
        const list: string[] = [];
        while (rs.goToNextRow()) {
          list.push(rs.getString(0));
        }
        return list;
      });
    backup['blacklist'] = blacklist;

    // 内容身份映射(0.12.0 hash / 0.13.0 fp)
    const fpByPath = await db.withResultSet("SELECT path, fp FROM songs WHERE fp != ''", [],
      (rs: relationalStore.ResultSet): Record<string, string> => {
        const m: Record<string, string> = {};
        while (rs.goToNextRow()) {
          m[rs.getString(0)] = rs.getString(1);
        }
        return m;
      });
    backup['fpByPath'] = fpByPath;
    const hashByPath = await db.withResultSet("SELECT path, hash FROM songs WHERE hash != ''", [],
      (rs: relationalStore.ResultSet): Record<string, string> => {
        const m: Record<string, string> = {};
        while (rs.goToNextRow()) {
          m[rs.getString(0)] = rs.getString(1);
        }
        return m;
      });
    backup['hashByPath'] = hashByPath;

    return JSON.stringify(backup);
  }

  static async importAll(): Promise<boolean> {
    const ctx = AppStorage.get<common.UIAbilityContext>('uiAbilityContext');
    if (ctx === null || ctx === undefined) {
      return false;
    }
    let f: fs.File | null = null;
    try {
      const opts = new picker.DocumentSelectOptions();
      const docPicker = new picker.DocumentViewPicker(ctx as common.UIAbilityContext);
      const uris = await docPicker.select(opts);
      if (uris === undefined || uris.length === 0) {
        return false;
      }
      f = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
      const size = fs.statSync(f.fd).size;
      if (size <= 0 || size > MAX_IMPORT_BYTES) {
        hilog.warn(DOMAIN, TAG, 'import rejected: invalid size=%{public}d', size);
        return false;
      }
      const buf = new ArrayBuffer(size);
      const n = fs.readSync(f.fd, buf);
      const dec = new util.TextDecoder('utf-8');
      const text = dec.decodeToString(new Uint8Array(buf, 0, n));
      await BackupService.restore(text);
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'import fail %{public}s', (e as Error).message);
      return false;
    } finally {
      if (f !== null) {
        try {
          fs.closeSync(f);
        } catch (e2) {
        }
      }
    }
  }

  // 恢复重挂(0.13.0):path 命中优先;失配时按 fpByPath(操作身份)→ hashByPath(权威,旧备份兼容)重挂
  private static async resolveSong(p: string, fpByPath: Record<string, string>,
    hashByPath: Record<string, string>, wholeTrackOnly: boolean): Promise<Song[]> {
    const rows = wholeTrackOnly
      ? await Db.get().querySongs('path = ? AND cue_start_ms = 0', [p], '', 1, 0)
      : await Db.get().querySongs('path = ?', [p], '', 1, 0);
    if (rows.length > 0) {
      return rows;
    }
    const f = fpByPath[p];
    if (f !== undefined && f.length > 0) {
      return wholeTrackOnly
        ? await Db.get().querySongs('fp = ? AND cue_start_ms = 0', [f], '', 1, 0)
        : await Db.get().querySongs('fp = ?', [f], '', 1, 0);
    }
    const h = hashByPath[p];
    if (h !== undefined && h.length > 0) {
      return wholeTrackOnly
        ? await Db.get().querySongs('hash = ? AND cue_start_ms = 0', [h], '', 1, 0)
        : await Db.get().querySongs('hash = ?', [h], '', 1, 0);
    }
    return [];
  }

  static async restore(jsonText: string): Promise<void> {
    const obj = JSON.parse(jsonText) as Record<string, Object>;
    const kind = String(obj['kind'] ?? '');
    if (kind !== 'timbrava-backup') {
      throw new Error('not a timbrava backup');
    }
    const db = Db.get();
    if (!db.ready()) {
      throw new Error('db not ready');
    }
    const hashByPath: Record<string, string> = obj['hashByPath'] as Record<string, string> ?? {};
    const fpByPath: Record<string, string> = obj['fpByPath'] as Record<string, string> ?? {};

    // 整批恢复在单一事务内原子落地,任一写入异常全部回滚
    await db.runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
      // settings(过滤内部迁移与设备键)
      const settings = obj['settings'] as Array<Array<string>>;
      if (settings !== undefined && settings !== null) {
        for (const kv of settings) {
          if (kv.length >= 2 && !SKIP_SETTING_KEYS.has(kv[0])) {
            const bucket: relationalStore.ValuesBucket = { 'key': kv[0], 'value': kv[1] };
            await st.insert('app_settings', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
          }
        }
      }
      // 歌单(重名时查已有 id 合并去重,严禁写入 playlist_id <= 0)
      const playlists = obj['playlists'] as Array<Record<string, Object>>;
      if (playlists !== undefined && playlists !== null) {
        for (const pl of playlists) {
          const name = String(pl['name'] ?? '').trim();
          const paths = pl['songs'] as Array<string>;
          if (name.length === 0 || paths === undefined) {
            continue;
          }
          let plId = await PlaylistRepo.get().createPlaylistCore(st, name);
          let merging = false;
          if (plId <= 0) {
            plId = await PlaylistRepo.get().findPlaylistIdByName(name);
            merging = true;
          }
          if (plId <= 0) {
            continue;
          }
          const ids: number[] = [];
          for (const p of paths) {
            const rows = await BackupService.resolveSong(p, fpByPath, hashByPath, true);
            if (rows.length > 0) {
              ids.push(rows[0].id);
            }
          }
          if (ids.length > 0) {
            await PlaylistRepo.get().addSongsCore(st, plId, ids, merging);
          }
        }
      }
      // 智能歌单
      const smartPlaylists = obj['smartPlaylists'] as Array<Record<string, Object>>;
      if (smartPlaylists !== undefined && smartPlaylists !== null) {
        for (const sp of smartPlaylists) {
          const name = String(sp['name'] ?? '').trim();
          const rules = String(sp['rules'] ?? '[]');
          if (name.length === 0) {
            continue;
          }
          const bucket: relationalStore.ValuesBucket = {
            'name': name,
            'rules': rules,
            'sort_by': String(sp['sortBy'] ?? 'added'),
            'limit_n': Number(sp['limitN'] ?? 0),
            'created_at': Number(sp['createdAt'] ?? Date.now())
          };
          await st.insert('smart_playlists', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
        }
      }
      // 收藏
      const favs = obj['favorites'] as Array<string>;
      if (favs !== undefined && favs !== null) {
        for (const p of favs) {
          const rows = await BackupService.resolveSong(p, fpByPath, hashByPath, false);
          if (rows.length > 0) {
            const bucket: relationalStore.ValuesBucket = { 'song_id': rows[0].id, 'created_at': Date.now() };
            await st.insert('favorites', bucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE);
          }
        }
      }
      // 队列
      const queues = obj['queues'] as Array<Record<string, Object>>;
      if (queues !== undefined && queues !== null) {
        for (const q of queues) {
          const qId = String(q['id'] ?? '');
          if (qId.length === 0 || qId === 'main') {
            continue;
          }
          const paths = q['songPaths'] as Array<string>;
          const ids: number[] = [];
          if (paths !== undefined) {
            for (const p of paths) {
              const rows = await BackupService.resolveSong(p, fpByPath, hashByPath, false);
              if (rows.length > 0) {
                ids.push(rows[0].id);
              }
            }
          }
          if (ids.length > 0) {
            const activeIndex = Number(q['activeIndex'] ?? 0);
            const repeat = Number(q['repeatMode'] ?? 0) as RepeatMode;
            const shuffled = Boolean(q['shuffled'] ?? false);
            await db.saveQueueCore(st, qId, String(q['title'] ?? ''), ids, activeIndex, 0, repeat, shuffled);
          }
        }
      }
      // EQ 预设
      const eqPresets = obj['eqPresets'] as Array<Record<string, Object>>;
      if (eqPresets !== undefined && eqPresets !== null) {
        for (const e of eqPresets) {
          const name = String(e['name'] ?? '').trim();
          const bands = String(e['bands'] ?? '[]');
          if (name.length > 0) {
            const bucket: relationalStore.ValuesBucket = { 'name': name, 'bands': bands };
            await st.insert('eq_presets', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
          }
        }
      }
      // EQ 作用域覆盖
      const eqAssigns = obj['eqAssigns'] as Array<Record<string, Object>>;
      if (eqAssigns !== undefined && eqAssigns !== null) {
        for (const ea of eqAssigns) {
          const bands = String(ea['bands'] ?? '[]');
          const songPath = String(ea['songPath'] ?? '');
          let target = String(ea['target'] ?? '');
          if (songPath.length > 0) {
            const rows = await BackupService.resolveSong(songPath, fpByPath, hashByPath, false);
            if (rows.length > 0) {
              target = `song:${rows[0].id}`;
            }
          }
          if (target.length > 0) {
            const bucket: relationalStore.ValuesBucket = { 'target': target, 'bands': bands };
            await st.insert('eq_assign', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
          }
        }
      }
      // 每曲进度记忆
      const trackPos = obj['trackPos'] as Array<Record<string, Object>>;
      if (trackPos !== undefined && trackPos !== null) {
        for (const tp of trackPos) {
          const p = String(tp['path'] ?? '');
          const posMs = Number(tp['posMs'] ?? 0);
          if (p.length === 0 || posMs <= 0) {
            continue;
          }
          const rows = await BackupService.resolveSong(p, fpByPath, hashByPath, false);
          if (rows.length > 0) {
            const bucket: relationalStore.ValuesBucket = {
              'song_id': rows[0].id,
              'pos_ms': Math.round(posMs),
              'updated_at': Number(tp['updatedAt'] ?? Date.now())
            };
            await st.insert('track_pos', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
          }
        }
      }
      // 播放计数
      const playCounts = obj['playCounts'] as Array<Record<string, Object>>;
      if (playCounts !== undefined && playCounts !== null) {
        for (const pc of playCounts) {
          const p = String(pc['path'] ?? '');
          if (p.length === 0) {
            continue;
          }
          const rows = await BackupService.resolveSong(p, fpByPath, hashByPath, false);
          if (rows.length > 0) {
            const bucket: relationalStore.ValuesBucket = {
              'song_id': rows[0].id,
              'count': Math.max(0, Math.round(Number(pc['count'] ?? 0))),
              'total_ms': Math.max(0, Math.round(Number(pc['totalMs'] ?? 0))),
              'last_played': Math.max(0, Math.round(Number(pc['lastPlayed'] ?? 0)))
            };
            await st.insert('play_count', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
          }
        }
      }
      // 播放历史
      const history = obj['history'] as Array<Record<string, Object>>;
      if (history !== undefined && history !== null) {
        for (const h of history) {
          const p = String(h['path'] ?? '');
          if (p.length === 0) {
            continue;
          }
          const rows = await BackupService.resolveSong(p, fpByPath, hashByPath, false);
          if (rows.length > 0) {
            await st.executeSql('INSERT INTO history(song_id, played_at, ms_played) VALUES (?, ?, ?)',
              [rows[0].id, Math.round(Number(h['playedAt'] ?? 0)), Math.round(Number(h['msPlayed'] ?? 0))]);
          }
        }
      }
      // 歌词缓存
      const lyricsCache = obj['lyricsCache'] as Array<Record<string, Object>>;
      if (lyricsCache !== undefined && lyricsCache !== null) {
        for (const lc of lyricsCache) {
          const p = String(lc['path'] ?? '');
          const lrc = String(lc['lrc'] ?? '');
          if (p.length === 0 || lrc.length === 0) {
            continue;
          }
          const rows = await BackupService.resolveSong(p, fpByPath, hashByPath, false);
          if (rows.length > 0) {
            const bucket: relationalStore.ValuesBucket = {
              'song_id': rows[0].id,
              'lrc': lrc,
              'source': Math.round(Number(lc['source'] ?? 0)),
              'offset_ms': Math.round(Number(lc['offsetMs'] ?? 0))
            };
            await st.insert('lyrics_cache', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
          }
        }
      }
      // 黑名单
      const blacklist = obj['blacklist'] as Array<string>;
      if (blacklist !== undefined && blacklist !== null) {
        for (const p of blacklist) {
          const bucket: relationalStore.ValuesBucket = { 'type': 1, 'path': p };
          await st.insert('incl_excl', bucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE);
        }
      }
    });

    // 全量强制重载设置与运行时状态,立即生效无需重启
    await SettingsService.get().load(true);
    PlayerBridge.notifyDspChanged();
    await LibraryStore.get().reload();
    await QueueService.get().restore();
    await QueueService.get().restoreLoopExt();
    await ScanService.get().rescan();
    AppStorage.setOrCreate('libVer', (AppStorage.get<number>('libVer') ?? 0) + 1);
    AppStorage.setOrCreate('queueVer', (AppStorage.get<number>('queueVer') ?? 0) + 1);
    AppStorage.setOrCreate('statsVer', (AppStorage.get<number>('statsVer') ?? 0) + 1);
    hilog.info(DOMAIN, TAG, 'restore done');
  }
}

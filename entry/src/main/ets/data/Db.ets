// relationalStore 数据层:建表 + 歌曲/歌单/队列/收藏/设置 CRUD。
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Song, RepeatMode, RootFolder } from './Model';

const TAG = '[Timbrava][Db]';
const DOMAIN = 0x0001;

const SQL_CREATE: string[] = [
  `CREATE TABLE IF NOT EXISTS songs(
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    path TEXT NOT NULL,
    fp TEXT NOT NULL DEFAULT '',
    hash TEXT NOT NULL DEFAULT '',
    pcm_md5 TEXT NOT NULL DEFAULT '',
    file_size INTEGER DEFAULT 0, mtime INTEGER DEFAULT 0,
    title TEXT NOT NULL DEFAULT '', artist TEXT DEFAULT '', album TEXT DEFAULT '', album_artist TEXT DEFAULT '',
    genre TEXT DEFAULT '', year INTEGER DEFAULT 0, track_no INTEGER DEFAULT 0, disc_no INTEGER DEFAULT 0,
    duration_ms INTEGER DEFAULT 0,
    sample_rate INTEGER DEFAULT 0, bit_depth INTEGER DEFAULT 0, channels INTEGER DEFAULT 0,
    bitrate_kbps INTEGER DEFAULT 0, codec TEXT DEFAULT '',
    cue_start_ms INTEGER DEFAULT 0, cue_end_ms INTEGER DEFAULT -1,
    art_path TEXT DEFAULT '',
    rg_track_gain REAL DEFAULT 0, rg_track_peak REAL DEFAULT 0,
    rg_album_gain REAL DEFAULT 0, rg_album_peak REAL DEFAULT 0,
    date_added INTEGER DEFAULT 0, last_played INTEGER DEFAULT 0,
    UNIQUE(path, cue_start_ms)
  )`,
  `CREATE INDEX IF NOT EXISTS idx_songs_album ON songs(album_artist, album, disc_no, track_no)`,
  `CREATE INDEX IF NOT EXISTS idx_songs_artist ON songs(artist)`,
  `CREATE INDEX IF NOT EXISTS idx_songs_path ON songs(path)`,
  // idx_songs_hash 不在此处建:升级路径上须先走 migrateSongsHash 的 ALTER 挂列(见该方法注释)
  `CREATE TABLE IF NOT EXISTS playlists(
    id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE NOT NULL,
    created_at INTEGER DEFAULT 0, sort INTEGER DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS playlist_songs(
    playlist_id INTEGER NOT NULL, song_id INTEGER NOT NULL, position INTEGER NOT NULL,
    UNIQUE(playlist_id, position))`,
  // 规则式智能歌单(0.18.0):rules 为 SmartRule JSON 数组,查询时动态生成 WHERE,内容永远随库更新
  `CREATE TABLE IF NOT EXISTS smart_playlists(
    id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE NOT NULL,
    rules TEXT NOT NULL DEFAULT '[]', sort_by TEXT DEFAULT 'added',
    limit_n INTEGER DEFAULT 0, created_at INTEGER DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS queues(
    id TEXT PRIMARY KEY, title TEXT DEFAULT '', created_at INTEGER DEFAULT 0, last_active_at INTEGER DEFAULT 0,
    is_pinned INTEGER DEFAULT 0, is_original INTEGER DEFAULT 1,
    active_index INTEGER DEFAULT 0, active_pos_ms INTEGER DEFAULT 0,
    repeat_mode INTEGER DEFAULT 0, shuffle_order TEXT DEFAULT '', expiry_at INTEGER DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS queue_items(
    queue_id TEXT NOT NULL, position INTEGER NOT NULL, song_id INTEGER NOT NULL,
    UNIQUE(queue_id, position))`,
  `CREATE TABLE IF NOT EXISTS history(
    id INTEGER PRIMARY KEY AUTOINCREMENT, song_id INTEGER NOT NULL, played_at INTEGER NOT NULL, ms_played INTEGER DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS play_count(
    song_id INTEGER PRIMARY KEY, count INTEGER DEFAULT 0, total_ms INTEGER DEFAULT 0, last_played INTEGER DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS favorites(
    song_id INTEGER PRIMARY KEY, created_at INTEGER DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS incl_excl(
    id INTEGER PRIMARY KEY AUTOINCREMENT, type INTEGER NOT NULL, path TEXT UNIQUE NOT NULL)`,
  `CREATE TABLE IF NOT EXISTS lyrics_cache(
    song_id INTEGER PRIMARY KEY, lrc TEXT DEFAULT '', source INTEGER DEFAULT 0, offset_ms INTEGER DEFAULT 0)`,
  `CREATE TABLE IF NOT EXISTS eq_presets(
    id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT UNIQUE NOT NULL, bands TEXT DEFAULT '[]')`,
  // EQ 作用域覆盖(M3 批次):target = 'song:{id}' | 'album:{albumArtist}\u0001{album}'(与 LibraryStore 分组键一致)
  `CREATE TABLE IF NOT EXISTS eq_assign(
    target TEXT PRIMARY KEY, bands TEXT NOT NULL DEFAULT '[]')`,
  // 每曲进度记忆(0.19.0,有声书/播客场景;resumePerTrack 开关启用)
  `CREATE TABLE IF NOT EXISTS track_pos(
    song_id INTEGER PRIMARY KEY, pos_ms INTEGER DEFAULT 0, updated_at INTEGER DEFAULT 0)`,
  // 波形包络缓存(0.19.0 波形进度条;native 解码整曲取峰值桶,BLOB = Float32Array 字节)
  `CREATE TABLE IF NOT EXISTS waveform_cache(
    song_id INTEGER PRIMARY KEY, buckets INTEGER DEFAULT 0, data BLOB)`,
  `CREATE TABLE IF NOT EXISTS app_settings(key TEXT PRIMARY KEY, value TEXT NOT NULL)`
];

export class QueueSnapshot {
  songIds: number[] = [];
  originalIds: number[] = [];
  activeIndex: number = 0;
  posMs: number = 0;
  repeat: RepeatMode = RepeatMode.OFF;
  shuffled: boolean = false;
  title: string = '';
}

export class EqPresetRow {
  id: number = 0;
  name: string = '';
  bands: number[] = [];
}

// 播放统计行(M6 统计回顾)
export class HistoryRow {
  id: number = 0;        // history 行 id(滑动删除用)
  playedAt: number = 0;
  msPlayed: number = 0;
  song: Song = new Song();
}

export class MostRow {
  song: Song = new Song();
  count: number = 0;
  totalMs: number = 0;
  lastPlayed: number = 0;
}

// 按日播放聚合(0.19.0 统计图表;day = epoch 整日序号)
export class DayAgg {
  day: number = 0;
  ms: number = 0;
  plays: number = 0;
}

// 艺人榜聚合(0.21.0 统计图表增强;按播放次数聚合,含时长)
export class ArtistAgg {
  artist: string = '';
  plays: number = 0;
  ms: number = 0;
}

export class Db {
  private static instance: Db | null = null;
  private store: relationalStore.RdbStore | null = null;
  private txChain: Promise<void> = Promise.resolve();

  static get(): Db {
    if (Db.instance === null) {
      Db.instance = new Db();
    }
    return Db.instance;
  }

  static escapeLike(s: string): string {
    return s.replace(/\\/g, '\\\\').replace(/%/g, '\\%').replace(/_/g, '\\_');
  }

  async init(context: common.Context): Promise<void> {
    if (this.store !== null) {
      return;
    }
    const cfg: relationalStore.StoreConfig = {
      name: 'timbrava.db',
      securityLevel: relationalStore.SecurityLevel.S1
    };
    try {
      // 24-4:同步建库,消除首页首帧与 RDB 初始化的异步竞态
      this.store = relationalStore.getRdbStoreSync(context, cfg);
      // 先建全量基础表(含 app_settings),再执行各版本幂等迁移
      for (const sql of SQL_CREATE) {
        await this.store.executeSql(sql);
      }
      await this.migrateSongsUnique();
      await this.migrateSongsHash();
      await this.migrateSongsFp();
      await this.migrateDateAddedBackfill();
      // 清理历史上因重名歌单恢复写下的 playlist_id <= 0 孤儿脏行
      try {
        await this.store.executeSql('DELETE FROM playlist_songs WHERE playlist_id <= 0');
      } catch (ce) {
        hilog.warn(DOMAIN, TAG, 'clean invalid playlist_songs fail %{public}s', (ce as Error).message);
      }
      hilog.info(DOMAIN, TAG, 'init ok, tables=%{public}d', SQL_CREATE.length);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'init fail %{public}s', (e as Error).message);
      throw e as Error;
    }
  }

  // 迁移(0.14.0):date_added 存量回填——此前 upsertSong 从不写入该列(恒 0),
  // "最近添加"区/排序全空;以 mtime(秒→毫秒)兜底一次,幂等由 app_settings 标记保证。
  private async migrateDateAddedBackfill(): Promise<void> {
    const st = this.store;
    if (st === null) {
      return;
    }
    const mark = await this.getSetting('dateAddedBackfill1', '0');
    if (mark === '1') {
      return;
    }
    try {
      await st.executeSql('UPDATE songs SET date_added = mtime * 1000 WHERE date_added = 0 AND mtime > 0');
      await this.setSetting('dateAddedBackfill1', '1');
      hilog.info(DOMAIN, TAG, 'date_added backfill done');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'date_added backfill fail %{public}s', (e as Error).message);
    }
  }

  // 迁移:songs 唯一键 path -> (path, cue_start_ms)(CUE 分轨同 path 多行的前提;
  // 旧库在事务内按公共显式列名重建表保数据并重建索引,幂等由 app_settings 标记保证)
  private async migrateSongsUnique(): Promise<void> {
    const st = this.store;
    if (st === null) {
      return;
    }
    const mark = await this.getSetting('dbSongsUnique2', '0');
    if (mark === '1') {
      return;
    }
    let inTx = false;
    try {
      let ddl = '';
      const rs = await st.querySql(
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='songs'");
      try {
        if (rs.goToFirstRow()) {
          ddl = rs.getString(0);
        }
      } finally {
        rs.close();
      }
      if (ddl.length > 0 && ddl.indexOf('UNIQUE(path, cue_start_ms)') < 0) {
        const canonicalCols: string[] = [
          'id', 'path', 'fp', 'hash', 'pcm_md5', 'file_size', 'mtime',
          'title', 'artist', 'album', 'album_artist', 'genre', 'year',
          'track_no', 'disc_no', 'duration_ms', 'sample_rate', 'bit_depth',
          'channels', 'bitrate_kbps', 'codec', 'cue_start_ms', 'cue_end_ms',
          'art_path', 'rg_track_gain', 'rg_track_peak', 'rg_album_gain',
          'rg_album_peak', 'date_added', 'last_played'
        ];
        const existingCols = new Set<string>();
        const prs = await st.querySql('PRAGMA table_info(songs)');
        try {
          while (prs.goToNextRow()) {
            const nameIdx = prs.getColumnIndex('name');
            if (nameIdx >= 0) {
              existingCols.add(prs.getString(nameIdx));
            }
          }
        } finally {
          prs.close();
        }
        const commonCols: string[] = canonicalCols.filter((c: string): boolean => existingCols.has(c));
        const colList = commonCols.join(', ');
        st.beginTransaction();
        inTx = true;
        await st.executeSql('ALTER TABLE songs RENAME TO songs_old');
        await st.executeSql(SQL_CREATE[0].replace('CREATE TABLE IF NOT EXISTS songs', 'CREATE TABLE songs'));
        if (colList.length > 0) {
          await st.executeSql(`INSERT INTO songs(${colList}) SELECT ${colList} FROM songs_old`);
        }
        await st.executeSql('DROP TABLE songs_old');
        await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_album ON songs(album_artist, album, disc_no, track_no)');
        await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_artist ON songs(artist)');
        await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_path ON songs(path)');
        await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_hash ON songs(hash)');
        await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_fp ON songs(fp)');
        await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_pcm_md5 ON songs(pcm_md5)');
        st.commit();
        inTx = false;
        hilog.info(DOMAIN, TAG, 'songs unique migrated to (path,cue_start_ms) cols=%{public}d', commonCols.length);
      }
      await this.setSetting('dbSongsUnique2', '1');
    } catch (e) {
      if (inTx) {
        try {
          st.rollBack();
        } catch (re) {
          hilog.warn(DOMAIN, TAG, 'migrateSongsUnique rollback fail %{public}s', (re as Error).message);
        }
      }
      hilog.warn(DOMAIN, TAG, 'migrateSongsUnique fail %{public}s', (e as Error).message);
    }
  }

  ready(): boolean {
    return this.store !== null;
  }

  // 迁移(0.12.0):songs 增加 hash 内容身份列 + 索引(幂等,app_settings 标记)。
  // 必须在 SQL_CREATE 之后执行:老库先 ALTER 挂列再建 idx_songs_hash(索引放 SQL_CREATE 会因列未挂而失败);
  // 新装直建已含 hash,此处自动跳过 ALTER 只补索引。两条路径都收敛到本方法。
  private async migrateSongsHash(): Promise<void> {
    const st = this.store;
    if (st === null) {
      return;
    }
    const mark = await this.getSetting('dbSongsHash1', '0');
    if (mark === '1') {
      return;
    }
    try {
      const ddl = await this.withResultSet(
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='songs'", [],
        (rs: relationalStore.ResultSet): string => rs.goToFirstRow() ? rs.getString(0) : '');
      if (ddl.length > 0 && ddl.indexOf('hash') < 0) {
        await st.executeSql("ALTER TABLE songs ADD COLUMN hash TEXT NOT NULL DEFAULT ''");
        hilog.info(DOMAIN, TAG, 'songs hash column added');
      }
      await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_hash ON songs(hash)');
      await this.setSetting('dbSongsHash1', '1');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'migrateSongsHash fail %{public}s', (e as Error).message);
    }
  }

  // 迁移(0.13.0):songs 增加 fp 快速指纹列与 pcm_md5 音频身份列 + 索引(幂等,app_settings 标记)。
  // 与 migrateSongsHash 同规:必须在 SQL_CREATE 之后执行,索引只在本方法内建(升级路径列未挂时
  // SQL_CREATE 建索引会 no such column 并断掉整个 init)。
  private async migrateSongsFp(): Promise<void> {
    const st = this.store;
    if (st === null) {
      return;
    }
    const mark = await this.getSetting('dbSongsFp1', '0');
    if (mark === '1') {
      return;
    }
    try {
      const ddl = await this.withResultSet(
        "SELECT sql FROM sqlite_master WHERE type='table' AND name='songs'", [],
        (rs: relationalStore.ResultSet): string => rs.goToFirstRow() ? rs.getString(0) : '');
      if (ddl.length > 0 && ddl.indexOf('pcm_md5') < 0) {
        await st.executeSql("ALTER TABLE songs ADD COLUMN fp TEXT NOT NULL DEFAULT ''");
        await st.executeSql("ALTER TABLE songs ADD COLUMN pcm_md5 TEXT NOT NULL DEFAULT ''");
        hilog.info(DOMAIN, TAG, 'songs fp/pcm_md5 columns added');
      }
      await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_fp ON songs(fp)');
      await st.executeSql('CREATE INDEX IF NOT EXISTS idx_songs_pcm_md5 ON songs(pcm_md5)');
      await this.setSetting('dbSongsFp1', '1');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'migrateSongsFp fail %{public}s', (e as Error).message);
    }
  }

  storeOrNull(): relationalStore.RdbStore | null {
    return this.store;
  }

  storeOrThrow(): relationalStore.RdbStore {
    if (this.store === null) {
      throw new Error('Db not initialized');
    }
    return this.store;
  }

  // 统一安全游标封装:无论回调是否抛异常均确保 ResultSet.close(),杜绝游标泄漏
  async withResultSet<T>(sql: string, args: Array<relationalStore.ValueType>,
    fn: (rs: relationalStore.ResultSet) => T): Promise<T> {
    const st = this.storeOrThrow();
    const rs = args.length > 0 ? await st.querySql(sql, args) : await st.querySql(sql);
    try {
      return fn(rs);
    } finally {
      rs.close();
    }
  }

  // 串行化数据库事务:单连接上排队执行,避免异步并发事务交错或嵌套;异常必回滚并上抛
  async runInTransaction<T>(fn: (st: relationalStore.RdbStore) => Promise<T>): Promise<T> {
    const st = this.storeOrThrow();
    let releaseLock: () => void = () => {};
    const prev = this.txChain;
    this.txChain = new Promise<void>((resolve: () => void): void => {
      releaseLock = resolve;
    });
    await prev;
    let inTx = false;
    try {
      st.beginTransaction();
      inTx = true;
      const result = await fn(st);
      st.commit();
      inTx = false;
      return result;
    } catch (e) {
      if (inTx) {
        try {
          st.rollBack();
        } catch (re) {
          hilog.warn(DOMAIN, TAG, 'tx rollback fail %{public}s', (re as Error).message);
        }
      }
      throw e as Error;
    } finally {
      releaseLock();
    }
  }

  // ============ app_settings KV ============

  async getSetting(key: string, defVal: string): Promise<string> {
    try {
      return await this.withResultSet('SELECT value FROM app_settings WHERE key = ?', [key],
        (rs: relationalStore.ResultSet): string => {
          if (rs.goToFirstRow()) {
            return rs.getString(rs.getColumnIndex('value'));
          }
          return defVal;
        });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'getSetting %{public}s fail %{public}s', key, (e as Error).message);
      return defVal;
    }
  }

  async setSetting(key: string, value: string): Promise<void> {
    const st = this.storeOrThrow();
    try {
      const bucket: relationalStore.ValuesBucket = { 'key': key, 'value': value };
      await st.insert('app_settings', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'setSetting %{public}s fail %{public}s', key, (e as Error).message);
    }
  }

  // ============ songs ============

  private static readonly SONG_COLS = 'id, path, fp, hash, pcm_md5, file_size, mtime, title, artist, album, album_artist, genre, year, ' +
    'track_no, disc_no, duration_ms, sample_rate, bit_depth, channels, bitrate_kbps, codec, ' +
    'cue_start_ms, cue_end_ms, art_path, rg_track_gain, rg_track_peak, rg_album_gain, rg_album_peak, ' +
    'date_added';

  static rowToSong(rs: relationalStore.ResultSet): Song {
    const o: Record<string, Object | null> = {};
    const cols = Db.SONG_COLS.split(', ');
    for (const c of cols) {
      const idx = rs.getColumnIndex(c);
      if (idx < 0) {
        continue;
      }
      const type = rs.getColumnTypeSync(idx);
      if (type === relationalStore.ColumnType.TEXT) {
        o[c] = rs.getString(idx);
      } else if (type === relationalStore.ColumnType.REAL) {
        o[c] = rs.getDouble(idx);
      } else if (type === relationalStore.ColumnType.NULL) {
        o[c] = null;
      } else {
        o[c] = rs.getLong(idx);
      }
    }
    return Song.fromJson(o);
  }

  async upsertSong(s: Song, isReplace: boolean): Promise<number> {
    const st = this.storeOrThrow();
    const bucket: relationalStore.ValuesBucket = {
      'path': s.path,
      'fp': s.fp,
      'hash': s.hash,
      'pcm_md5': s.pcmMd5,
      'file_size': s.fileSize,
      'mtime': s.mtime,
      'title': s.title,
      'artist': s.artist,
      'album': s.album,
      'album_artist': s.albumArtist,
      'genre': s.genre,
      'year': s.year,
      'track_no': s.trackNo,
      'disc_no': s.discNo,
      'duration_ms': s.durationMs,
      'sample_rate': s.sampleRate,
      'bit_depth': s.bitDepth,
      'channels': s.channels,
      'bitrate_kbps': s.bitrateKbps,
      'codec': s.codec,
      'cue_start_ms': s.cueStartMs,
      'cue_end_ms': s.cueEndMs,
      'art_path': s.artPath,
      'rg_track_gain': s.rgTrackGain,
      'rg_track_peak': s.rgTrackPeak,
      'rg_album_gain': s.rgAlbumGain,
      'rg_album_peak': s.rgAlbumPeak,
      // 入库时间(最近添加/排序用;0.14.0 修复:此前从不写入,恒 0 致"最近添加"恒空)
      'date_added': s.dateAdded > 0 ? s.dateAdded : Math.floor(Date.now())
    };
    if (isReplace) {
      return st.insert('songs', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
    }
    return st.insert('songs', bucket);
  }

  async updateSongFields(id: number, bucket: relationalStore.ValuesBucket): Promise<void> {
    const st = this.storeOrThrow();
    const pred = new relationalStore.RdbPredicates('songs');
    pred.equalTo('id', id);
    await st.update(bucket, pred);
  }

  // ReplayGain 扫描结果写回
  async updateSongRg(id: number, trackGain: number, trackPeak: number, albumGain: number, albumPeak: number): Promise<void> {
    const bucket: relationalStore.ValuesBucket = {
      'rg_track_gain': trackGain,
      'rg_track_peak': trackPeak,
      'rg_album_gain': albumGain,
      'rg_album_peak': albumPeak
    };
    await this.updateSongFields(id, bucket);
  }

  async getSongsByPathPrefix(prefix: string): Promise<string[]> {
    const clean = prefix.endsWith('/') ? prefix.substring(0, prefix.length - 1) : prefix;
    const dirLike = `${Db.escapeLike(clean)}/%`;
    return this.withResultSet(
      "SELECT path FROM songs WHERE path = ? OR path LIKE ? ESCAPE '\\'",
      [prefix, dirLike],
      (rs: relationalStore.ResultSet): string[] => {
        const out: string[] = [];
        while (rs.goToNextRow()) {
          out.push(rs.getString(0));
        }
        return out;
      });
  }

  // 身份收敛查询(0.13.0,convergeIdentities 用):均按物理文件去重
  async getPathsNeedingFp(limit: number): Promise<string[]> {
    return this.withResultSet("SELECT DISTINCT path FROM songs WHERE fp = '' LIMIT ?", [limit],
      (rs: relationalStore.ResultSet): string[] => {
        const out: string[] = [];
        while (rs.goToNextRow()) {
          out.push(rs.getString(0));
        }
        return out;
      });
  }

  async getPathsNeedingPcmMd5(limit: number): Promise<string[]> {
    return this.withResultSet("SELECT DISTINCT path FROM songs WHERE pcm_md5 = '' AND codec = 'flac' LIMIT ?", [limit],
      (rs: relationalStore.ResultSet): string[] => {
        const out: string[] = [];
        while (rs.goToNextRow()) {
          out.push(rs.getString(0));
        }
        return out;
      });
  }

  async getPathsNeedingHash(limit: number): Promise<string[]> {
    return this.withResultSet("SELECT DISTINCT path FROM songs WHERE hash = '' LIMIT ?", [limit],
      (rs: relationalStore.ResultSet): string[] => {
        const out: string[] = [];
        while (rs.goToNextRow()) {
          out.push(rs.getString(0));
        }
        return out;
      });
  }

  // fp 碰撞审计(Stage C):同 fp 的全部物理文件路径
  async getPathsByFp(fp: string): Promise<string[]> {
    return this.withResultSet('SELECT DISTINCT path FROM songs WHERE fp = ?', [fp],
      (rs: relationalStore.ResultSet): string[] => {
        const out: string[] = [];
        while (rs.goToNextRow()) {
          out.push(rs.getString(0));
        }
        return out;
      });
  }

  // fp 碰撞候选(Stage C 检测):采样指纹相同但权威 hash 不同的 fp
  async getCollidingFps(limit: number): Promise<string[]> {
    return this.withResultSet(
      "SELECT fp FROM songs WHERE fp != '' AND hash != '' GROUP BY fp HAVING COUNT(DISTINCT hash) > 1 LIMIT ?",
      [limit],
      (rs: relationalStore.ResultSet): string[] => {
        const out: string[] = [];
        while (rs.goToNextRow()) {
          out.push(rs.getString(0));
        }
        return out;
      });
  }

  // hash 回填写回:同物理文件所有行(整轨+CUE 分轨)统一身份
  async updateSongsHashByPath(path: string, hash: string): Promise<void> {
    const st = this.storeOrThrow();
    await st.executeSql('UPDATE songs SET hash = ? WHERE path = ?', [hash, path]);
  }

  async updateSongsFpByPath(path: string, fp: string): Promise<void> {
    const st = this.storeOrThrow();
    await st.executeSql('UPDATE songs SET fp = ? WHERE path = ?', [fp, path]);
  }

  async updateSongsPcmMd5ByPath(path: string, md5: string): Promise<void> {
    const st = this.storeOrThrow();
    await st.executeSql('UPDATE songs SET pcm_md5 = ? WHERE path = ?', [md5, path]);
  }

  private async removeSongCompletelyCore(st: relationalStore.RdbStore, songId: number): Promise<void> {
    const pred = new relationalStore.RdbPredicates('songs');
    pred.equalTo('id', songId);
    await st.delete(pred);
    const pred2 = new relationalStore.RdbPredicates('favorites');
    pred2.equalTo('song_id', songId);
    await st.delete(pred2);
  }

  // 从库完全移除单曲(songs + favorites;事务保护)
  async removeSongCompletely(songId: number): Promise<void> {
    await this.runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
      await this.removeSongCompletelyCore(st, songId);
    });
  }

  async deleteSongsByPaths(paths: string[]): Promise<void> {
    if (paths.length === 0) {
      return;
    }
    await this.runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
      for (const p of paths) {
        const pred = new relationalStore.RdbPredicates('songs');
        pred.equalTo('path', p);
        await st.delete(pred);
      }
    });
  }

  // 事务内核心合并逻辑(异常直接上抛,由外层事务回滚,绝不静默吞错)
  private async mergeSongsCore(st: relationalStore.RdbStore, srcId: number, dstId: number): Promise<void> {
    if (srcId === dstId) {
      return;
    }
    let favSrc = false;
    let favDst = false;
    await this.withResultSet('SELECT song_id FROM favorites WHERE song_id IN (?, ?)', [srcId, dstId],
      (fav: relationalStore.ResultSet): void => {
        while (fav.goToNextRow()) {
          const sid = fav.getLong(fav.getColumnIndex('song_id'));
          if (sid === srcId) {
            favSrc = true;
          }
          if (sid === dstId) {
            favDst = true;
          }
        }
      });
    if (favSrc) {
      if (favDst) {
        await st.executeSql('DELETE FROM favorites WHERE song_id = ?', [srcId]);
      } else {
        await st.executeSql('UPDATE favorites SET song_id = ? WHERE song_id = ?', [dstId, srcId]);
      }
    }
    await st.executeSql('UPDATE history SET song_id = ? WHERE song_id = ?', [dstId, srcId]);
    const rows = await this.withResultSet(
      'SELECT song_id, count, total_ms, last_played FROM play_count WHERE song_id IN (?, ?)', [srcId, dstId],
      (pc: relationalStore.ResultSet): number[][] => {
        const list: number[][] = [];
        while (pc.goToNextRow()) {
          list.push([pc.getLong(pc.getColumnIndex('song_id')), pc.getLong(pc.getColumnIndex('count')),
            pc.getLong(pc.getColumnIndex('total_ms')), pc.getLong(pc.getColumnIndex('last_played'))]);
        }
        return list;
      });
    const srcPc = rows.find((r: number[]): boolean => r[0] === srcId);
    const dstPc = rows.find((r: number[]): boolean => r[0] === dstId);
    if (srcPc !== undefined) {
      if (dstPc !== undefined) {
        await st.executeSql('UPDATE play_count SET count = ?, total_ms = ?, last_played = ? WHERE song_id = ?',
          [dstPc[1] + srcPc[1], dstPc[2] + srcPc[2], Math.max(dstPc[3], srcPc[3]), dstId]);
        await st.executeSql('DELETE FROM play_count WHERE song_id = ?', [srcId]);
      } else {
        await st.executeSql('UPDATE play_count SET song_id = ? WHERE song_id = ?', [dstId, srcId]);
      }
    }
    const psRows = await this.withResultSet(
      'SELECT playlist_id, position FROM playlist_songs WHERE song_id = ?', [srcId],
      (ps: relationalStore.ResultSet): number[][] => {
        const list: number[][] = [];
        while (ps.goToNextRow()) {
          list.push([ps.getLong(ps.getColumnIndex('playlist_id')), ps.getLong(ps.getColumnIndex('position'))]);
        }
        return list;
      });
    for (const r of psRows) {
      const hasDup = await this.withResultSet(
        'SELECT 1 FROM playlist_songs WHERE playlist_id = ? AND song_id = ? LIMIT 1', [r[0], dstId],
        (dup: relationalStore.ResultSet): boolean => dup.goToFirstRow());
      if (hasDup) {
        await st.executeSql('DELETE FROM playlist_songs WHERE playlist_id = ? AND song_id = ?', [r[0], srcId]);
      } else {
        await st.executeSql('UPDATE playlist_songs SET song_id = ? WHERE playlist_id = ? AND song_id = ?',
          [dstId, r[0], srcId]);
      }
    }
    let lcSrc = false;
    let lcDst = false;
    await this.withResultSet('SELECT song_id FROM lyrics_cache WHERE song_id IN (?, ?)', [srcId, dstId],
      (lc: relationalStore.ResultSet): void => {
        while (lc.goToNextRow()) {
          const sid = lc.getLong(lc.getColumnIndex('song_id'));
          if (sid === srcId) {
            lcSrc = true;
          }
          if (sid === dstId) {
            lcDst = true;
          }
        }
      });
    if (lcSrc) {
      if (lcDst) {
        await st.executeSql('DELETE FROM lyrics_cache WHERE song_id = ?', [srcId]);
      } else {
        await st.executeSql('UPDATE lyrics_cache SET song_id = ? WHERE song_id = ?', [dstId, srcId]);
      }
    }
    await st.executeSql('DELETE FROM queue_items WHERE song_id = ?', [srcId]);
    hilog.info(DOMAIN, TAG, 'songs merged src=%{public}d dst=%{public}d', srcId, dstId);
  }

  // 内容身份合并(0.12.0):事务保护,异常回滚并上抛
  async mergeSongs(srcId: number, dstId: number): Promise<void> {
    if (srcId === dstId) {
      return;
    }
    await this.runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
      await this.mergeSongsCore(st, srcId, dstId);
    });
  }

  // 内容身份感知的路径退役(0.12.0,rescan 清理段用):整批事务原子提交,合并失败则整批回滚不误删
  async retireSongsByPaths(paths: string[]): Promise<number> {
    if (paths.length === 0) {
      return 0;
    }
    return this.runInTransaction(async (st: relationalStore.RdbStore): Promise<number> => {
      let retired = 0;
      const victims: Song[] = [];
      for (const p of paths) {
        const rows = await this.querySongs('path = ?', [p], '', 1000, 0);
        for (const r of rows) {
          victims.push(r);
        }
      }
      if (victims.length === 0) {
        return 0;
      }
      const victimIds = new Set<number>();
      for (const v of victims) {
        victimIds.add(v.id);
      }
      for (const v of victims) {
        let survivorId = 0;
        if (v.fp.length > 0) {
          const cands = await this.querySongs('fp = ? AND cue_start_ms = ? AND id != ?',
            [v.fp, v.cueStartMs, v.id], 'date_added DESC', 1, 0);
          if (cands.length > 0 && !victimIds.has(cands[0].id)) {
            survivorId = cands[0].id;
          }
        }
        if (survivorId === 0 && v.hash.length > 0) {
          const cands = await this.querySongs('hash = ? AND cue_start_ms = ? AND id != ?',
            [v.hash, v.cueStartMs, v.id], 'date_added DESC', 1, 0);
          if (cands.length > 0 && !victimIds.has(cands[0].id)) {
            survivorId = cands[0].id;
          }
        }
        if (survivorId > 0) {
          await this.mergeSongsCore(st, v.id, survivorId);
          const pred = new relationalStore.RdbPredicates('songs');
          pred.equalTo('id', v.id);
          await st.delete(pred);
          hilog.info(DOMAIN, TAG, 'retired path=%{public}s id=%{public}d -> merged into %{public}d', v.path, v.id, survivorId);
        } else {
          await this.removeSongCompletelyCore(st, v.id);
          hilog.info(DOMAIN, TAG, 'retired path=%{public}s id=%{public}d (no survivor)', v.path, v.id);
        }
        retired++;
      }
      return retired;
    });
  }

  private static sanitizeOrderBy(orderBy: string): string {
    const trimmed = orderBy.trim();
    if (trimmed.length === 0) {
      return '';
    }
    if (/^[a-zA-Z0-9_.,\s]+$/.test(trimmed)) {
      return trimmed;
    }
    hilog.warn(DOMAIN, TAG, 'rejected unsafe orderBy: %{public}s', trimmed);
    return '';
  }

  async querySongs(where: string, args: Array<string | number>, orderBy: string, limit: number, offset: number): Promise<Song[]> {
    let sql = `SELECT ${Db.SONG_COLS} FROM songs`;
    if (where.length > 0) {
      sql += ` WHERE ${where}`;
    }
    const safeOrder = Db.sanitizeOrderBy(orderBy);
    if (safeOrder.length > 0) {
      sql += ` ORDER BY ${safeOrder}`;
    }
    const safeLimit = Math.max(0, Math.floor(Number.isFinite(limit) ? limit : 0));
    const safeOffset = Math.max(0, Math.floor(Number.isFinite(offset) ? offset : 0));
    sql += ' LIMIT ? OFFSET ?';
    const bindArgs: Array<relationalStore.ValueType> = [];
    for (const a of args) {
      bindArgs.push(a);
    }
    bindArgs.push(safeLimit, safeOffset);
    return this.withResultSet(sql, bindArgs, (rs: relationalStore.ResultSet): Song[] => {
      const out: Song[] = [];
      while (rs.goToNextRow()) {
        out.push(Db.rowToSong(rs));
      }
      return out;
    });
  }

  async countSongs(): Promise<number> {
    return this.withResultSet('SELECT COUNT(*) FROM songs', [],
      (rs: relationalStore.ResultSet): number => rs.goToFirstRow() ? rs.getLong(0) : 0);
  }

  // ============ favorites ============

  async isFavorite(songId: number): Promise<boolean> {
    return this.withResultSet('SELECT song_id FROM favorites WHERE song_id = ?', [songId],
      (rs: relationalStore.ResultSet): boolean => rs.goToFirstRow());
  }

  async getFavoriteIds(): Promise<Set<number>> {
    return this.withResultSet('SELECT song_id FROM favorites ORDER BY created_at DESC', [],
      (rs: relationalStore.ResultSet): Set<number> => {
        const out = new Set<number>();
        while (rs.goToNextRow()) {
          out.add(rs.getLong(0));
        }
        return out;
      });
  }

  async setFavorite(songId: number, fav: boolean): Promise<void> {
    const st = this.storeOrThrow();
    if (fav) {
      const bucket: relationalStore.ValuesBucket = { 'song_id': songId, 'created_at': Date.now() };
      await st.insert('favorites', bucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE);
    } else {
      const pred = new relationalStore.RdbPredicates('favorites');
      pred.equalTo('song_id', songId);
      await st.delete(pred);
    }
  }

  async dumpArtPaths(): Promise<void> {
    await this.withResultSet('SELECT title, art_path FROM songs LIMIT 12', [],
      (rs: relationalStore.ResultSet): void => {
        while (rs.goToNextRow()) {
          hilog.info(DOMAIN, TAG, 'art[%{public}s] = %{public}s', rs.getString(0), rs.getString(1));
        }
      });
  }

  // 迁移:存量 art_path 补 file:// 前缀
  async migrateArtUri(): Promise<void> {
    const st = this.storeOrThrow();
    try {
      await st.executeSql(
        "UPDATE songs SET art_path = 'file://' || art_path WHERE art_path != '' AND art_path NOT LIKE 'file://%'");
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'migrateArtUri fail %{public}s', (e as Error).message);
    }
  }

  // ============ 队列持久化(双写:内存为权威,事务保护) ============

  private parseShuffleOrder(raw: string): number[] {
    if (raw.length === 0 || raw === '1') {
      return [];
    }
    try {
      const parsed: Object = JSON.parse(raw) as Object;
      if (Array.isArray(parsed)) {
        const arr: Object[] = parsed as Object[];
        const out: number[] = [];
        for (let i = 0; i < arr.length; i++) {
          const n = Number(arr[i]);
          if (Number.isFinite(n) && n >= 0) {
            out.push(Math.round(n));
          }
        }
        return out;
      }
    } catch (e) {
    }
    return [];
  }

  async saveQueueCore(st: relationalStore.RdbStore, queueId: string, title: string, songIds: number[],
    activeIndex: number, activePosMs: number, repeat: RepeatMode, shuffled: boolean,
    originalIds: number[] = []): Promise<void> {
    const now = Date.now();
    const shuffleText = shuffled
      ? (originalIds.length > 0 ? JSON.stringify(originalIds) : '1')
      : '';
    const qBucket: relationalStore.ValuesBucket = {
      'id': queueId,
      'title': title,
      'created_at': now,
      'last_active_at': now,
      'active_index': activeIndex,
      'active_pos_ms': activePosMs,
      'repeat_mode': repeat,
      'shuffle_order': shuffleText
    };
    await st.insert('queues', qBucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
    const delPred = new relationalStore.RdbPredicates('queue_items');
    delPred.equalTo('queue_id', queueId);
    await st.delete(delPred);
    for (let i = 0; i < songIds.length; i++) {
      const b: relationalStore.ValuesBucket = {
        'queue_id': queueId, 'position': i, 'song_id': songIds[i]
      };
      await st.insert('queue_items', b);
    }
  }

  async saveQueue(queueId: string, title: string, songIds: number[], activeIndex: number, activePosMs: number,
    repeat: RepeatMode, shuffled: boolean, originalIds: number[] = []): Promise<void> {
    try {
      await this.runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
        await this.saveQueueCore(st, queueId, title, songIds, activeIndex, activePosMs, repeat, shuffled, originalIds);
      });
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'saveQueue fail %{public}s', (e as Error).message);
    }
  }

  async loadLastQueue(): Promise<QueueSnapshot | null> {
    try {
      let id = '';
      const snap = await this.withResultSet(
        'SELECT id, title, active_index, active_pos_ms, repeat_mode, shuffle_order FROM queues ORDER BY last_active_at DESC LIMIT 1',
        [],
        (rs: relationalStore.ResultSet): QueueSnapshot | null => {
          if (!rs.goToFirstRow()) {
            return null;
          }
          id = rs.getString(rs.getColumnIndex('id'));
          const s = new QueueSnapshot();
          s.title = rs.getString(rs.getColumnIndex('title'));
          s.activeIndex = rs.getLong(rs.getColumnIndex('active_index'));
          s.posMs = rs.getLong(rs.getColumnIndex('active_pos_ms'));
          s.repeat = rs.getLong(rs.getColumnIndex('repeat_mode')) as RepeatMode;
          const rawShuffle = rs.getString(rs.getColumnIndex('shuffle_order'));
          s.shuffled = rawShuffle.length > 0;
          s.originalIds = this.parseShuffleOrder(rawShuffle);
          return s;
        });
      if (snap === null) {
        return null;
      }
      snap.songIds = await this.withResultSet('SELECT song_id FROM queue_items WHERE queue_id = ? ORDER BY position', [id],
        (rs2: relationalStore.ResultSet): number[] => {
          const songIds: number[] = [];
          while (rs2.goToNextRow()) {
            songIds.push(rs2.getLong(0));
          }
          return songIds;
        });
      return snap.songIds.length > 0 ? snap : null;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'loadLastQueue fail %{public}s', (e as Error).message);
      return null;
    }
  }

  // ============ 歌词缓存 ============

  async getLyricsCache(songId: number): Promise<string> {
    return this.withResultSet('SELECT lrc FROM lyrics_cache WHERE song_id = ?', [songId],
      (rs: relationalStore.ResultSet): string => rs.goToFirstRow() ? rs.getString(0) : '');
  }

  async putLyricsCache(songId: number, lrc: string): Promise<void> {
    const st = this.storeOrThrow();
    const bucket: relationalStore.ValuesBucket = { 'song_id': songId, 'lrc': lrc, 'source': 0, 'offset_ms': 0 };
    await st.insert('lyrics_cache', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  // ============ 黑名单(incl_excl type=1) ============

  async getBlacklist(): Promise<string[]> {
    return this.withResultSet('SELECT path FROM incl_excl WHERE type = 1 ORDER BY path', [],
      (rs: relationalStore.ResultSet): string[] => {
        const out: string[] = [];
        while (rs.goToNextRow()) {
          out.push(rs.getString(0));
        }
        return out;
      });
  }

  async addBlacklist(path: string): Promise<void> {
    const st = this.storeOrThrow();
    const bucket: relationalStore.ValuesBucket = { 'type': 1, 'path': path };
    await st.insert('incl_excl', bucket, relationalStore.ConflictResolution.ON_CONFLICT_IGNORE);
  }

  async removeBlacklist(path: string): Promise<void> {
    const st = this.storeOrThrow();
    const pred = new relationalStore.RdbPredicates('incl_excl');
    pred.equalTo('path', path).and().equalTo('type', 1);
    await st.delete(pred);
  }

  async loadQueueById(queueId: string): Promise<QueueSnapshot | null> {
    try {
      const snap = await this.withResultSet(
        'SELECT id, title, active_index, active_pos_ms, repeat_mode, shuffle_order FROM queues WHERE id = ?',
        [queueId],
        (rs: relationalStore.ResultSet): QueueSnapshot | null => {
          if (!rs.goToFirstRow()) {
            return null;
          }
          const s = new QueueSnapshot();
          s.title = rs.getString(rs.getColumnIndex('title'));
          s.activeIndex = rs.getLong(rs.getColumnIndex('active_index'));
          s.posMs = rs.getLong(rs.getColumnIndex('active_pos_ms'));
          s.repeat = rs.getLong(rs.getColumnIndex('repeat_mode')) as RepeatMode;
          const rawShuffle = rs.getString(rs.getColumnIndex('shuffle_order'));
          s.shuffled = rawShuffle.length > 0;
          s.originalIds = this.parseShuffleOrder(rawShuffle);
          return s;
        });
      if (snap === null) {
        return null;
      }
      snap.songIds = await this.withResultSet('SELECT song_id FROM queue_items WHERE queue_id = ? ORDER BY position', [queueId],
        (rs2: relationalStore.ResultSet): number[] => {
          const songIds: number[] = [];
          while (rs2.goToNextRow()) {
            songIds.push(rs2.getLong(0));
          }
          return songIds;
        });
      return snap;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'loadQueueById fail %{public}s', (e as Error).message);
      return null;
    }
  }

  async deleteQueueById(queueId: string): Promise<void> {
    try {
      await this.runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
        const pred = new relationalStore.RdbPredicates('queues');
        pred.equalTo('id', queueId);
        await st.delete(pred);
        const pred2 = new relationalStore.RdbPredicates('queue_items');
        pred2.equalTo('queue_id', queueId);
        await st.delete(pred2);
      });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'deleteQueueById fail %{public}s', (e as Error).message);
    }
  }

  // ============ 播放统计 ============

  async recordPlay(songId: number, msPlayed: number): Promise<void> {
    try {
      const now = Date.now();
      await this.runInTransaction(async (st: relationalStore.RdbStore): Promise<void> => {
        await st.executeSql('INSERT INTO history(song_id, played_at, ms_played) VALUES (?, ?, ?)', [songId, now, msPlayed]);
        await st.executeSql(
          `INSERT INTO play_count(song_id, count, total_ms, last_played) VALUES (?, 1, ?, ?)
           ON CONFLICT(song_id) DO UPDATE SET count = count + 1, total_ms = total_ms + ?, last_played = ?`,
          [songId, msPlayed, now, msPlayed, now]);
        await st.executeSql('UPDATE songs SET last_played = ? WHERE id = ?', [now, songId]);
      });
      // 统计变化广播:我的页统计卡经 @StorageProp('statsVer') 即时刷新
      AppStorage.setOrCreate('statsVer', (AppStorage.get<number>('statsVer') ?? 0) + 1);
      hilog.info(DOMAIN, TAG, 'recordPlay song=%{public}d ms=%{public}d', songId, msPlayed);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'recordPlay fail %{public}s', (e as Error).message);
    }
  }

  async getPlayStatsTotal(): Promise<number> {
    try {
      return await this.withResultSet('SELECT COALESCE(SUM(total_ms), 0) AS total FROM play_count', [],
        (rs: relationalStore.ResultSet): number => {
          let v = 0;
          if (rs.goToFirstRow()) {
            const idx = rs.getColumnIndex('total');
            const t = rs.getColumnTypeSync(idx);
            if (t === relationalStore.ColumnType.REAL) {
              v = Math.round(rs.getDouble(idx));
            } else if (t !== relationalStore.ColumnType.NULL) {
              v = rs.getLong(idx);
            }
            hilog.info(DOMAIN, TAG, 'statsTotal raw=%{public}d colType=%{public}d', v, t as number);
          }
          return v;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getPlayStatsTotal fail %{public}s', (e as Error).message);
      return 0;
    }
  }

  // ============ 播放统计(M6 统计回顾) ============

  async listRecentHistory(limit: number): Promise<HistoryRow[]> {
    const safeLimit = Math.max(0, Math.floor(Number.isFinite(limit) ? limit : 0));
    try {
      return await this.withResultSet(
        `SELECT h.id AS hist_id, h.played_at, h.ms_played, s.* FROM history h
         JOIN songs s ON s.id = h.song_id ORDER BY h.played_at DESC LIMIT ?`,
        [safeLimit],
        (rs: relationalStore.ResultSet): HistoryRow[] => {
          const out: HistoryRow[] = [];
          while (rs.goToNextRow()) {
            const row = new HistoryRow();
            row.id = rs.getLong(rs.getColumnIndex('hist_id'));
            row.playedAt = rs.getLong(rs.getColumnIndex('played_at'));
            row.msPlayed = rs.getLong(rs.getColumnIndex('ms_played'));
            row.song = Db.rowToSong(rs);
            out.push(row);
          }
          return out;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listRecentHistory fail %{public}s', (e as Error).message);
      return [];
    }
  }

  async listMostPlayed(limit: number): Promise<MostRow[]> {
    const safeLimit = Math.max(0, Math.floor(Number.isFinite(limit) ? limit : 0));
    try {
      return await this.withResultSet(
        `SELECT p.count AS pc_count, p.total_ms AS pc_total, p.last_played AS pc_last, s.*
         FROM play_count p JOIN songs s ON s.id = p.song_id
         ORDER BY p.count DESC, p.last_played DESC LIMIT ?`,
        [safeLimit],
        (rs: relationalStore.ResultSet): MostRow[] => {
          const out: MostRow[] = [];
          while (rs.goToNextRow()) {
            const row = new MostRow();
            row.count = rs.getLong(rs.getColumnIndex('pc_count'));
            row.totalMs = rs.getLong(rs.getColumnIndex('pc_total'));
            row.lastPlayed = rs.getLong(rs.getColumnIndex('pc_last'));
            row.song = Db.rowToSong(rs);
            out.push(row);
          }
          return out;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listMostPlayed fail %{public}s', (e as Error).message);
      return [];
    }
  }

  async deleteHistoryRow(id: number): Promise<void> {
    const st = this.storeOrThrow();
    const pred = new relationalStore.RdbPredicates('history');
    pred.equalTo('id', id);
    await st.delete(pred);
  }

  async deletePlayCountRow(songId: number): Promise<void> {
    const st = this.storeOrThrow();
    const pred = new relationalStore.RdbPredicates('play_count');
    pred.equalTo('song_id', songId);
    await st.delete(pred);
  }

  async listPlayAggByDay(days: number): Promise<DayAgg[]> {
    try {
      const since = Date.now() - days * 86400000;
      return await this.withResultSet(
        'SELECT played_at/86400000 AS day, SUM(ms_played) AS ms, COUNT(*) AS n FROM history ' +
        'WHERE played_at >= ? GROUP BY day ORDER BY day', [since],
        (rs: relationalStore.ResultSet): DayAgg[] => {
          const out: DayAgg[] = [];
          while (rs.goToNextRow()) {
            const row = new DayAgg();
            row.day = rs.getLong(rs.getColumnIndex('day'));
            const msIdx = rs.getColumnIndex('ms');
            if (rs.getColumnTypeSync(msIdx) === relationalStore.ColumnType.REAL) {
              row.ms = Math.round(rs.getDouble(msIdx));
            } else if (rs.getColumnTypeSync(msIdx) !== relationalStore.ColumnType.NULL) {
              row.ms = rs.getLong(msIdx);
            }
            row.plays = rs.getLong(rs.getColumnIndex('n'));
            out.push(row);
          }
          return out;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listPlayAggByDay fail %{public}s', (e as Error).message);
      return [];
    }
  }

  async listTopArtists(days: number, limit: number): Promise<ArtistAgg[]> {
    const safeLimit = Math.max(0, Math.floor(Number.isFinite(limit) ? limit : 0));
    try {
      const since = Date.now() - days * 86400000;
      return await this.withResultSet(
        'SELECT s.artist AS artist, COUNT(*) AS n, SUM(h.ms_played) AS ms FROM history h ' +
        'JOIN songs s ON h.song_id = s.id WHERE h.played_at >= ? AND s.artist != \'\'' +
        ' GROUP BY s.artist ORDER BY n DESC LIMIT ?', [since, safeLimit],
        (rs: relationalStore.ResultSet): ArtistAgg[] => {
          const out: ArtistAgg[] = [];
          while (rs.goToNextRow()) {
            const row = new ArtistAgg();
            row.artist = rs.getString(rs.getColumnIndex('artist'));
            row.plays = rs.getLong(rs.getColumnIndex('n'));
            const msIdx = rs.getColumnIndex('ms');
            if (rs.getColumnTypeSync(msIdx) === relationalStore.ColumnType.REAL) {
              row.ms = Math.round(rs.getDouble(msIdx));
            } else if (rs.getColumnTypeSync(msIdx) !== relationalStore.ColumnType.NULL) {
              row.ms = rs.getLong(msIdx);
            }
            out.push(row);
          }
          return out;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listTopArtists fail %{public}s', (e as Error).message);
      return [];
    }
  }

  async listRecentPlayedIds(days: number): Promise<number[]> {
    try {
      const since = Date.now() - days * 86400000;
      return await this.withResultSet(
        'SELECT DISTINCT song_id FROM history WHERE played_at >= ?', [since],
        (rs: relationalStore.ResultSet): number[] => {
          const out: number[] = [];
          while (rs.goToNextRow()) {
            out.push(rs.getLong(rs.getColumnIndex('song_id')));
          }
          return out;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listRecentPlayedIds fail %{public}s', (e as Error).message);
      return [];
    }
  }

  // ============ 每曲进度记忆(0.19.0) ============

  async getTrackPos(songId: number): Promise<number> {
    try {
      return await this.withResultSet('SELECT pos_ms FROM track_pos WHERE song_id = ?', [songId],
        (rs: relationalStore.ResultSet): number => rs.goToFirstRow() ? rs.getLong(0) : 0);
    } catch (e) {
      return 0;
    }
  }

  async saveTrackPos(songId: number, posMs: number): Promise<void> {
    const st = this.storeOrThrow();
    const bucket: relationalStore.ValuesBucket = {
      'song_id': songId, 'pos_ms': Math.round(posMs), 'updated_at': Date.now()
    };
    await st.insert('track_pos', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  async clearTrackPos(songId: number): Promise<void> {
    const st = this.storeOrThrow();
    const pred = new relationalStore.RdbPredicates('track_pos');
    pred.equalTo('song_id', songId);
    await st.delete(pred);
  }

  // ============ 波形包络缓存(0.19.0) ============

  async getWaveform(songId: number, buckets: number): Promise<Float32Array | null> {
    try {
      return await this.withResultSet('SELECT buckets, data FROM waveform_cache WHERE song_id = ?', [songId],
        (rs: relationalStore.ResultSet): Float32Array | null => {
          if (rs.goToFirstRow() && rs.getLong(rs.getColumnIndex('buckets')) === buckets) {
            const blob = rs.getBlob(rs.getColumnIndex('data'));
            if (blob !== undefined && blob !== null && blob.byteLength >= 4) {
              return new Float32Array(blob.buffer.slice(blob.byteOffset, blob.byteOffset + blob.byteLength));
            }
          }
          return null;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getWaveform fail %{public}s', (e as Error).message);
      return null;
    }
  }

  async putWaveform(songId: number, buckets: number, data: Float32Array): Promise<void> {
    const st = this.storeOrThrow();
    try {
      const slice = data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength);
      const bucket: relationalStore.ValuesBucket = {
        'song_id': songId, 'buckets': buckets, 'data': new Uint8Array(slice)
      };
      await st.insert('waveform_cache', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'putWaveform fail %{public}s', (e as Error).message);
    }
  }

  // ============ EQ 作用域覆盖(song:/album: target) ============

  async getEqAssign(target: string): Promise<number[] | null> {
    try {
      return await this.withResultSet('SELECT bands FROM eq_assign WHERE target = ?', [target],
        (rs: relationalStore.ResultSet): number[] | null => {
          if (rs.goToFirstRow()) {
            const bands = Db.parseBands(rs.getString(0));
            return bands.length === 31 ? bands : null;
          }
          return null;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getEqAssign fail %{public}s', (e as Error).message);
      return null;
    }
  }

  async setEqAssign(target: string, bands: number[]): Promise<void> {
    const st = this.storeOrThrow();
    const bucket: relationalStore.ValuesBucket = { 'target': target, 'bands': Db.stringifyBands(bands) };
    await st.insert('eq_assign', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  async deleteEqAssign(target: string): Promise<void> {
    const st = this.storeOrThrow();
    const pred = new relationalStore.RdbPredicates('eq_assign');
    pred.equalTo('target', target);
    await st.delete(pred);
  }

  // ============ EQ 预设 / 频段 JSON 编解码 ============

  // bands JSON → 31 段增益数组(不足补 0,超出截断)
  static parseBands(json: string): number[] {
    const out: number[] = [];
    if (json.length === 0) {
      return out;
    }
    try {
      const arr = JSON.parse(json) as Array<number>;
      for (let i = 0; i < 31 && i < arr.length; i++) {
        const v = Number(arr[i]);
        out.push(Number.isFinite(v) ? Math.min(15, Math.max(-15, v)) : 0);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'parseBands fail %{public}s', (e as Error).message);
    }
    return out;
  }

  static stringifyBands(bands: number[]): string {
    const arr: number[] = [];
    for (let i = 0; i < 31; i++) {
      const v = i < bands.length ? bands[i] : 0;
      const r = Math.round(v * 10) / 10;
      arr.push(Number.isFinite(r) ? r : 0);
    }
    return JSON.stringify(arr);
  }

  async listEqPresets(): Promise<Array<EqPresetRow>> {
    try {
      return await this.withResultSet('SELECT id, name, bands FROM eq_presets ORDER BY id', [],
        (rs: relationalStore.ResultSet): Array<EqPresetRow> => {
          const out: Array<EqPresetRow> = [];
          while (rs.goToNextRow()) {
            const row = new EqPresetRow();
            row.id = rs.getLong(0);
            row.name = rs.getString(1);
            row.bands = Db.parseBands(rs.getString(2));
            out.push(row);
          }
          return out;
        });
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listEqPresets fail %{public}s', (e as Error).message);
      return [];
    }
  }

  async saveEqPreset(name: string, bands: number[]): Promise<number> {
    const st = this.storeOrThrow();
    const bucket: relationalStore.ValuesBucket = {
      'name': name, 'bands': Db.stringifyBands(bands)
    };
    return st.insert('eq_presets', bucket, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE);
  }

  async deleteEqPreset(id: number): Promise<void> {
    const st = this.storeOrThrow();
    const pred = new relationalStore.RdbPredicates('eq_presets');
    pred.equalTo('id', id);
    await st.delete(pred);
  }

  // ============ 根目录 ============
  // 存储编码:type\u0001value\n...(路径安全、免 JSON 解析的 ArkTS 类型问题)

  async getRootFolders(): Promise<RootFolder[]> {
    const raw = await this.getSetting('scanRoots', '');
    const out: RootFolder[] = [];
    const lines = raw.split('\n');
    for (const line of lines) {
      if (line.length === 0) {
        continue;
      }
      const sep = line.indexOf('\u0001');
      if (sep <= 0) {
        continue;
      }
      const type = line.substring(0, sep);
      const value = line.substring(sep + 1);
      const rf = RootFolder.fromJson({ 'type': type, 'value': value } as Record<string, Object | null>);
      if (rf !== null) {
        out.push(rf);
      }
    }
    return out;
  }

  async setRootFolders(roots: RootFolder[]): Promise<void> {
    const lines: string[] = [];
    for (const r of roots) {
      lines.push(`${r.type}\u0001${r.value}`);
    }
    await this.setSetting('scanRoots', lines.join('\n'));
  }
}

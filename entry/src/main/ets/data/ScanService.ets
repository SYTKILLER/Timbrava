// 媒体库扫描:根目录(路径/URI)递归遍历 → 扩展名过滤 → 标签解析 → 差分入库(mtime/size 差分 + 内容 hash 身份) → 封面缓存。
// 内容身份(0.12.0):曲目身份 = (文件 SHA-256, cueStartMs);导入自动查重/移动认领/退役合并,详见 parseAndStore。
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { relationalStore } from '@kit.ArkData';
import { fileShare } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { Db } from './Db';
import { LibraryStore } from './LibraryStore';
import { Song, ScanProgress, RootFolder } from './Model';
import { isAudioExt, parseAudioMeta, SongMeta } from './tag/MetaParse';
import { parseCue, looksLikeCue, CueSheet, CueTrack } from './cue/CueParser';
import { ReadAt } from './tag/MetaParse';
import timbravaCore from 'libtimbrava_core.so';
import { fnv1a } from './tag/Bytes';
import { L } from '../common/Lang';
import { openTargetOf } from '../common/PathUtil';
import { LrcLibClient } from '../service/LrcLibClient';
import { SettingsService } from '../service/SettingsService';
import BuildProfile from 'BuildProfile';

const TAG = '[Timbrava][Scan]';

class ManifestEntry {
  name: string = '';
  size: number = 0;
}
const DOMAIN = 0x0001;

// libtimbrava_core 身份原语(native 异步工作;fd 保持打开至 Promise 完成,失败 resolve '')
interface NativeHashModule {
  hashFd(fd: number): Promise<string>;
  fingerprintFd(fd: number, full: boolean): Promise<string>;
  chmodPath?: (path: string, mode: number) => boolean;
}

export class ScanService {
  private static instance: ScanService | null = null;
  static get(): ScanService {
    if (ScanService.instance === null) {
      ScanService.instance = new ScanService();
    }
    return ScanService.instance;
  }

  private progress: ScanProgress = new ScanProgress();
  private scanning: boolean = false;
  private converging: boolean = false;
  private context: common.Context | null = null;

  init(context: common.Context): void {
    this.context = context;
  }

  getProgress(): ScanProgress {
    return this.progress;
  }

  isScanning(): boolean {
    return this.scanning;
  }

  isConverging(): boolean {
    return this.converging;
  }

  private bump(): void {
    AppStorage.setOrCreate('scanVer', (AppStorage.get<number>('scanVer') ?? 0) + 1);
  }

  // 身份收敛进度(逐路径):去重页「待分析」列表订阅刷新
  private bumpHash(): void {
    AppStorage.setOrCreate('hashVer', (AppStorage.get<number>('hashVer') ?? 0) + 1);
  }

  // ===== 导入歌曲(AudioViewPicker 即选即入库,无需扫描) =====

  // 应用启动时激活库内所有 URI 歌曲的持久化授权(重启后临时授权失效,否则无法访问文件)
  async activateImportedUriPermissions(): Promise<void> {
    if (this.context === null || !Db.get().ready()) {
      return;
    }
    try {
      const rows = await Db.get().querySongs("path LIKE 'uri:%'", [], '', 100000, 0);
      const uris: string[] = [];
      const seen = new Set<string>();
      for (const r of rows) {
        const u = openTargetOf(r.path);
        if (u.length > 0 && !seen.has(u)) {
          seen.add(u);
          uris.push(u);
        }
      }
      if (uris.length === 0) {
        return;
      }
      const policies: fileShare.PolicyInfo[] = uris.map((u: string): fileShare.PolicyInfo => {
        const p: fileShare.PolicyInfo = { 'uri': u, 'operationMode': fileShare.OperationMode.READ_MODE };
        return p;
      });
      await fileShare.activatePermission(policies);
      hilog.info(DOMAIN, TAG, 'imported uri perms activated n=%{public}d', policies.length);
    } catch (e) {
      hilog.info(DOMAIN, TAG, 'activateImportedUriPermissions skip %{public}s', (e as Error).message);
    }
  }

  // 选中的音频 URI 即时解析入库(自动差分去重;完成后刷新曲库),返回新增数
  async addPickedAudioUris(uris: string[]): Promise<number> {
    if (this.context === null) {
      return 0;
    }
    let added = 0;
    const addedMark = this.progress.added; // 新增计数在 parseAndStore 内部(dedup/relink 不计新增)
    for (const u of uris) {
      try {
        const policy: fileShare.PolicyInfo = { 'uri': u, 'operationMode': fileShare.OperationMode.READ_MODE };
        await fileShare.persistPermission([policy]);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'persist fail %{public}s', (e as Error).message);
      }
      const name = this.uriDisplayName(u);
      if (!isAudioExt(name)) {
        continue;
      }
      let fsize = 0;
      let mtime = Math.floor(Date.now());
      try {
        const st = await fs.stat(u);
        fsize = st.size;
        mtime = Math.floor(st.mtime);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'stat uri fail(按 0 处理) %{public}s', (e as Error).message);
      }
      const cand = new FileCandidate(name, `uri:${u}`, u);
      await this.parseAndStore(cand, mtime, fsize);
    }
    added = this.progress.added - addedMark;
    if (added > 0) {
      await LibraryStore.get().reload();
    }
    hilog.info(DOMAIN, TAG, 'picked import added=%{public}d/%{public}d deduped=%{public}d relinked=%{public}d',
      added, uris.length, this.progress.deduped, this.progress.relinked);
    // 导入后即触发身份收敛(fp/SHA-256)+ 联网歌词静默预取(0.15.0:不等下次启动;converging 门闩幂等)
    this.convergeIdentities();
    return added;
  }

  // 验证通道:沙箱 music 下音频以 file:// URI 走 addPickedAudioUris(模拟器无 AudioViewPicker UI)
  async debugImportSandboxUris(): Promise<number> {
    if (this.context === null) {
      return 0;
    }
    await this.ensureSandboxRoot();
    await this.seedRawfileCorpus();
    const dir = `${this.context.filesDir}/music`;
    let names: string[] = [];
    try {
      names = await fs.listFile(dir);
    } catch (e) {
      return 0;
    }
    const uris: string[] = names
      .filter((n: string): boolean => isAudioExt(n))
      .map((n: string): string => `file://${dir}/${n}`);
    return this.addPickedAudioUris(uris);
  }

  // 重扫前激活 URI 根的持久化授权(应用重启后临时授权失效,须先激活)
  private async activateRootPermissions(roots: RootFolder[]): Promise<void> {
    const uriRoots = roots.filter((r: RootFolder): boolean => r.type === 'uri' || r.type === 'file');
    if (uriRoots.length === 0) {
      return;
    }
    try {
      const policies: fileShare.PolicyInfo[] = uriRoots.map((r: RootFolder): fileShare.PolicyInfo => {
        const p: fileShare.PolicyInfo = { 'uri': r.value, 'operationMode': fileShare.OperationMode.READ_MODE };
        return p;
      });
      await fileShare.activatePermission(policies);
      hilog.info(DOMAIN, TAG, 'activatePermission ok n=%{public}d', policies.length);
    } catch (e) {
      // 未持久化(当次会话临时授权仍有效)或设备不支持: best-effort,交给 listFile 实测
      hilog.info(DOMAIN, TAG, 'activatePermission skip %{public}s', (e as Error).message);
    }
  }

  // 全量重扫:遍历全部根目录;增量(按 mtime/size 差分)
  async rescan(): Promise<void> {
    if (this.scanning) {
      hilog.warn(DOMAIN, TAG, '已在扫描中,忽略');
      return;
    }
    if (this.context === null || !Db.get().ready()) {
      hilog.error(DOMAIN, TAG, '未初始化,拒绝扫描');
      return;
    }
    this.scanning = true;
    this.progress = new ScanProgress();
    this.progress.state = 'scanning';
    this.bump();
    const started = Date.now();
    hilog.info(DOMAIN, TAG, 'scan start');
    try {
      const roots = await Db.get().getRootFolders();
      const blacklist = await Db.get().getBlacklist();
      const isBlocked = (p: string): boolean => {
        for (const b of blacklist) {
          if (b.length === 0) {
            continue;
          }
          const clean = b.endsWith('/') ? b.substring(0, b.length - 1) : b;
          if (p === clean || p.startsWith(`${clean}/`)) {
            return true;
          }
        }
        return false;
      };
      let removed = 0;
      const candidates: FileCandidate[] = [];
      await this.activateRootPermissions(roots);
      for (const root of roots) {
        const files: FileCandidate[] = await this.walkRoot(root);
        for (const f of files) {
          candidates.push(f);
        }
      }
      this.progress.total = candidates.length;
      this.bump();
      hilog.info(DOMAIN, TAG, 'candidates=%{public}d', candidates.length);

      // 差分:读库里同根目录已有记录(path→mtime/size)
      const seenPaths = new Set<string>();
      let idx = 0;
      for (const cand of candidates) {
        idx++;
        if (isBlocked(cand.path)) {
          continue;
        }
        seenPaths.add(cand.path);
        let st: fs.Stat | null = null;
        try {
          st = await fs.stat(cand.uriOrPath);
          if (st !== null && !isAudioExt(cand.name) && !cand.name.toLowerCase().endsWith('.cue')) {
            continue; // 非音频也非 CUE(修复:.cue 在此被误拦,从未进入 parseAndStore)
          }
          const mtime = st !== null ? Math.floor(st.mtime) : 0;
          const fsize = st !== null ? st.size : 0;
          if (cand.name.toLowerCase().endsWith('.cue')) {
            // CUE 双 stat 缓存(.cue 本身 + 关联音频文件均未变化且库内有分轨行才跳过重扫)
            const hit = await this.isCueCacheFresh(cand.path, mtime, fsize);
            if (!hit) {
              await this.parseAndStore(cand, mtime, fsize);
            }
          } else {
            // 差分基准只看整轨行(cue_start_ms=0);CUE 分轨行 path 与音频相同但不作基准
            const known = await Db.get().querySongs('path = ? AND cue_start_ms = 0 AND cue_end_ms = -1',
              [cand.path], '', 1, 0);
            if (known.length === 1 && known[0].mtime === mtime && known[0].fileSize === fsize) {
              // 未变化(内容 hash 已在库,零开销)
            } else {
              await this.parseAndStore(cand, mtime, fsize); // added/updated/deduped/relinked 计数在内部
            }
          }
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'stat/parse fail %{public}s %{public}s', cand.path, (e as Error).message);
        } finally {
          st = null;
        }
        this.progress.current = idx;
        if (idx % 5 === 0 || idx === candidates.length) {
          this.bump();
        }
      }

      // 清理:库中属于已扫根目录但本轮未见的记录(内容身份感知:同 hash 幸存行先继承关系)
      for (const root of roots) {
        const prefix = root.type === 'path' ? root.value : `uri:${root.value}`;
        const dbPaths = await Db.get().getSongsByPathPrefix(prefix);
        const gone: string[] = [];
        for (const p of dbPaths) {
          if (!seenPaths.has(p)) {
            gone.push(p);
          }
        }
        if (gone.length > 0) {
          removed += await Db.get().retireSongsByPaths(gone);
        }
      }
      this.progress.removed = removed;
      this.progress.state = 'done';
      let stats = L($r('app.string.scan_progress_stats'), this.progress.added, this.progress.updated, removed);
      if (this.progress.deduped > 0 || this.progress.relinked > 0) {
        stats += ' · ' + L($r('app.string.scan_progress_identity'), this.progress.deduped, this.progress.relinked);
      }
      this.progress.message = stats;
      hilog.info(DOMAIN, TAG, 'scan done in %{public}dms added=%{public}d updated=%{public}d removed=%{public}d deduped=%{public}d relinked=%{public}d',
        Date.now() - started, this.progress.added, this.progress.updated, removed,
        this.progress.deduped, this.progress.relinked);
    } catch (e) {
      this.progress.state = 'error';
      this.progress.message = (e as Error).message;
      hilog.error(DOMAIN, TAG, 'scan fail %{public}s', (e as Error).message);
    } finally {
      this.scanning = false;
      this.bump();
      await LibraryStore.get().reload();
      // 重扫完成后续跑身份收敛(导入新文件/内容变更行的 hash 回填 + 歌词预取)
      this.convergeIdentities();
    }
  }

  // 调试通道:确保沙箱语料根已注册(mkdir + chmod 宿主可写 + 登记)
  async ensureSandboxRoot(): Promise<void> {
    if (this.context === null) {
      return;
    }
    const dir = `${this.context.filesDir}/music`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
    } catch (e) {
      try {
        fs.mkdirSync(dir, true);
      } catch (e2) {
        return;
      }
    }
    // 宿主 shell 写入授权(仅 Debug 构建启用;Release 构建 native 不导出 chmodPath)
    if (BuildProfile.DEBUG) {
      try {
        const dbg = timbravaCore as NativeHashModule;
        if (dbg.chmodPath !== undefined) {
          dbg.chmodPath(this.context.filesDir, 0o775);
          dbg.chmodPath(`${this.context.filesDir}/..`, 0o775);
          dbg.chmodPath(`${this.context.filesDir}/../..`, 0o775);
          dbg.chmodPath(dir, 0o775);
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'chmod fail %{public}s', (e as Error).message);
      }
    }
    const roots = await Db.get().getRootFolders();
    const exists = roots.find((r: RootFolder): boolean => r.value === dir);
    if (exists === undefined) {
      roots.push(new RootFolder('path', dir));
      await Db.get().setRootFolders(roots);
      hilog.info(DOMAIN, TAG, 'sandbox root registered: %{public}s', dir);
    }
  }

  // 调试通道:rawfile 内置语料 → 沙箱 music(模拟器宿主推送通道全被 SELinux/NAT 拦死时的兜底)
  async seedRawfileCorpus(): Promise<void> {
    if (this.context === null) {
      return;
    }
    const dir = `${this.context.filesDir}/music`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
    } catch (e) {
      return;
    }
    const pairs: string[][] = [['test1.mp3', 'Test_Sine.mp3'], ['test2.flac', 'Test_Tone.flac']];
    for (let pi = 0; pi < pairs.length; pi++) {
      const raw = pairs[pi][0];
      const name = pairs[pi][1];
      const dest = `${dir}/${name}`;
      try {
        if (fs.accessSync(dest)) {
          continue;
        }
      } catch (e) {
        // not exists → proceed
      }
      try {
        const buf = await this.context.resourceManager.getRawFileContent(raw);
        const f = fs.openSync(dest, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
          fs.writeSync(f.fd, buf.buffer as ArrayBuffer, { length: buf.byteLength });
        } finally {
          fs.closeSync(f);
        }
        hilog.info(DOMAIN, TAG, 'seed rawfile %{public}s bytes=%{public}d', name, buf.byteLength);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'seed rawfile %{public}s fail %{public}s', name, (e as Error).message);
      }
    }
  }

  // 调试通道:把沙箱 music 下的每个音频登记为 file:// URI 根(走与 picker 授权文件相同的
  // 'file' 根/uri: 前缀/openTargetOf 剥离链路,模拟器上替代 AudioViewPicker 验证)。
  // 同时移除沙箱 path 根,避免同内容双根产生重复行。
  async registerSandboxFileUriRoots(): Promise<void> {
    if (this.context === null) {
      return;
    }
    const dir = `${this.context.filesDir}/music`;
    let names: string[] = [];
    try {
      names = await fs.listFile(dir);
    } catch (e) {
      return;
    }
    let roots = await Db.get().getRootFolders();
    const before = roots.length;
    roots = roots.filter((r: RootFolder): boolean => r.type !== 'path' || r.value !== dir);
    if (roots.length !== before) {
      hilog.info(DOMAIN, TAG, 'sandbox path root dropped for file-uri mode');
    }
    let added = 0;
    for (const n of names) {
      if (!isAudioExt(n)) {
        continue;
      }
      const uri = `file://${dir}/${n}`;
      const exists = roots.find((r: RootFolder): boolean => r.value === uri);
      if (exists !== undefined) {
        continue;
      }
      roots.push(new RootFolder('file', uri));
      added++;
    }
    await Db.get().setRootFolders(roots);
    hilog.info(DOMAIN, TAG, 'sandbox file-uri roots added=%{public}d', added);
  }

  // ============ 调试导入通道(宿主机 HTTP,经 hdc rport 反向隧道) ============

  private importing: boolean = false;

  async importFromHost(): Promise<void> {
    if (this.importing) {
      return;
    }
    this.importing = true;
    if (this.context === null) {
      this.importing = false;
      return;
    }
    const dir = `${this.context.filesDir}/music`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
    } catch (e) {
      this.importing = false;
      return;
    }
    // 调试通道:真机/hdc fport 走 127.0.0.1;模拟器依次尝试 QEMU 网关与宿主机网卡地址
    const bases: string[] = ['http://127.0.0.1:8100', 'http://10.0.2.2:8100', 'http://172.20.16.1:8100'];
    let base = bases[0];
    try {
      let manifestBuf: ArrayBuffer = new ArrayBuffer(0);
      for (const b of bases) {
        try {
          manifestBuf = await this.httpGetBuffer(`${b}/manifest.json`);
          base = b;
          hilog.info(DOMAIN, TAG, 'import host %{public}s ok', b);
          break;
        } catch (e) {
          hilog.info(DOMAIN, TAG, 'import host %{public}s unreachable', b);
        }
      }
      if (manifestBuf.byteLength === 0) {
        throw new Error('no host reachable');
      }
      const entries: ManifestEntry[] = JSON.parse(this.abToString(new Uint8Array(manifestBuf))) as ManifestEntry[];
      hilog.info(DOMAIN, TAG, 'import manifest n=%{public}d', entries.length);
      for (const ent of entries) {
        const dest = `${dir}/${ent.name}`;
        let existing = -1;
        try {
          if (fs.accessSync(dest)) {
            existing = fs.statSync(dest).size;
          }
        } catch (e) {
          existing = -1;
        }
        if (existing === ent.size) {
          hilog.info(DOMAIN, TAG, 'skip ok %{public}s size=%{public}d', ent.name, existing);
          continue;
        }
        hilog.info(DOMAIN, TAG, 'need %{public}s existing=%{public}d want=%{public}d', ent.name, existing, ent.size);
        let ok = false;
        for (let attempt = 0; attempt < 3 && !ok; attempt++) {
          try {
            await this.httpDownloadToFile(`${base}/${encodeURIComponent(ent.name)}`, dest, ent.size);
            ok = true;
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'attempt %{public}d fail %{public}s', attempt, (e as Error).message);
          }
        }
      }
      hilog.info(DOMAIN, TAG, 'import done');
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'importFromHost fail %{public}s', (e as Error).message);
    } finally {
      this.importing = false;
    }
  }

  private async httpGetBuffer(url: string): Promise<ArrayBuffer> {
    const req = http.createHttp();
    try {
      const resp = await req.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 5000,
        readTimeout: 10000
      });
      if (resp.responseCode >= 300) {
        throw new Error(`http ${resp.responseCode}`);
      }
      return resp.result as ArrayBuffer;
    } finally {
      req.destroy();
    }
  }

  // Range 分块下载:每 48KB 一条新连接(绕模拟器 rport 隧道 64KB 停摆问题)
  private async httpDownloadToFile(url: string, dest: string, wantSize: number): Promise<void> {
    const CHUNK = 48 * 1024;
    let file: fs.File | null = null;
    try {
      file = fs.openSync(dest, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      let pos = 0;
      while (pos < wantSize) {
        const end = Math.min(pos + CHUNK, wantSize) - 1;
        const buf = await this.httpGetRange(`${url}`, pos, end);
        if (buf.byteLength <= 0) {
          throw new Error(`empty chunk at ${pos}`);
        }
        const standalone: ArrayBuffer = buf.slice(0);
        fs.writeSync(file.fd, standalone, { offset: pos, length: buf.byteLength });
        pos += buf.byteLength;
      }
      hilog.info(DOMAIN, TAG, 'download done %{public}s bytes=%{public}d', dest, pos);
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (e2) {
        }
      }
    }
  }

  private async httpGetRange(url: string, from: number, to: number): Promise<ArrayBuffer> {
    let lastErr: Error = new Error('range fetch failed');
    for (let attempt = 0; attempt < 4; attempt++) {
      const req = http.createHttp();
      try {
        const resp = await req.request(url, {
          method: http.RequestMethod.GET,
          expectDataType: http.HttpDataType.ARRAY_BUFFER,
          connectTimeout: 4000,
          readTimeout: 12000,
          header: { 'Range': `bytes=${from}-${to}` }
        });
        if (resp.responseCode === 206 || resp.responseCode === 200) {
          return resp.result as ArrayBuffer;
        }
        lastErr = new Error(`http ${resp.responseCode}`);
      } catch (e) {
        lastErr = e as Error;
      } finally {
        req.destroy();
      }
    }
    throw lastErr;
  }

  private abToString(u8: Uint8Array): string {
    let out = '';
    for (let i = 0; i < u8.length; i++) {
      out += String.fromCharCode(u8[i]);
    }
    return out;
  }

  // ===== 两级身份(0.13.0):fp 快速指纹(前台决策) + SHA-256 权威收敛(后台) =====

  // 快速指纹(native 异步;full=true 整文件模式仅 fp 碰撞消歧用;失败返回 ''=无身份,该行退回 path 语义)
  private async fingerprintFileFd(fd: number, full: boolean): Promise<string> {
    try {
      const v = await (timbravaCore as NativeHashModule).fingerprintFd(fd, full);
      return typeof v === 'string' ? v : '';
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'fingerprintFd fail %{public}s', (e as Error).message);
      return '';
    }
  }

  // 内容摘要 SHA-256(native 异步工作;仅后台收敛 Stage B 使用,失败返回 ''=待重试)
  private async hashFileFd(fd: number): Promise<string> {
    try {
      const h = await (timbravaCore as NativeHashModule).hashFd(fd);
      return typeof h === 'string' ? h : '';
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'hashFd fail %{public}s', (e as Error).message);
      return '';
    }
  }

  // 库内路径的文件当前是否仍可达(picker URI / 沙箱路径 / 真实路径)
  private async fileAlive(libPath: string): Promise<boolean> {
    try {
      return await fs.access(openTargetOf(libPath));
    } catch (e) {
      return false;
    }
  }

  // 等待扫描结束(收敛任务让路后原地续跑,不放弃本轮)
  private async waitScanQuiet(): Promise<void> {
    while (this.scanning) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(resolve, 500);
      });
    }
  }

  // 异步仅读取 FLAC STREAMINFO 中的 16 字节 PCM MD5(不阻塞 UI 线程,不读取数 MB 封面/注释,无 TaskPool 重模块加载风险)
  private async readFlacPcmMd5Async(fd: number): Promise<string> {
    const st = await fs.stat(fd);
    const fsize = st.size;
    if (fsize < 42) {
      return '';
    }
    const fastBuf = new ArrayBuffer(42);
    const fastN = await fs.read(fd, fastBuf, { offset: 0, length: 42 });
    if (fastN < 42) {
      return '';
    }
    const head = new Uint8Array(fastBuf, 0, fastN);
    if (head[0] !== 0x66 || head[1] !== 0x4C || head[2] !== 0x61 || head[3] !== 0x43) {
      return '';
    }
    const hexOf16 = (u8: Uint8Array, off: number): string => {
      const kHex = '0123456789abcdef';
      let out = '';
      for (let i = 0; i < 16; i++) {
        const b = u8[off + i];
        out += kHex.charAt((b >> 4) & 0xF) + kHex.charAt(b & 0xF);
      }
      return out;
    };
    let last = (head[4] & 0x80) !== 0;
    let type = head[4] & 0x7f;
    let len = (head[5] << 16) | (head[6] << 8) | head[7];
    if (type === 0 && len >= 34) {
      return hexOf16(head, 26);
    }
    let p = 8 + len;
    const bhBuf = new ArrayBuffer(4);
    for (let guard = 0; guard < 127 && !last && p + 4 <= fsize; guard++) {
      const n = await fs.read(fd, bhBuf, { offset: p, length: 4 });
      if (n < 4) {
        break;
      }
      const bh = new Uint8Array(bhBuf, 0, 4);
      last = (bh[0] & 0x80) !== 0;
      type = bh[0] & 0x7f;
      len = (bh[1] << 16) | (bh[2] << 8) | bh[3];
      const bodyOff = p + 4;
      if (type === 0 && len >= 34 && bodyOff + 34 <= fsize) {
        const md5Buf = new ArrayBuffer(16);
        const mn = await fs.read(fd, md5Buf, { offset: bodyOff + 18, length: 16 });
        if (mn === 16) {
          return hexOf16(new Uint8Array(md5Buf, 0, 16), 0);
        }
        break;
      }
      p = bodyOff + len;
    }
    return '';
  }

  // 单路径开文件求值 → 按物理文件回写所有行;返回 false=文件失联/求值失败(留空自愈)
  private async convergePath(p: string, kind: 'fp' | 'pcm' | 'hash'): Promise<boolean> {
    try {
      const f = await fs.open(openTargetOf(p), fs.OpenMode.READ_ONLY);
      try {
        if (kind === 'fp') {
          const fp = await this.fingerprintFileFd(f.fd, false);
          if (fp.length === 0) {
            return false;
          }
          await Db.get().updateSongsFpByPath(p, fp);
          return true;
        }
        if (kind === 'pcm') {
          const pcmMd5 = await this.readFlacPcmMd5Async(f.fd);
          if (pcmMd5.length === 0) {
            return false;
          }
          await Db.get().updateSongsPcmMd5ByPath(p, pcmMd5);
          return true;
        }
        const hash = await this.hashFileFd(f.fd);
        if (hash.length === 0) {
          return false;
        }
        await Db.get().updateSongsHashByPath(p, hash);
        return true;
      } finally {
        await fs.close(f);
      }
    } catch (e) {
      return false; // 失联/无权限:留空,下次启动续算(行保持 path 语义)
    }
  }

  // 身份收敛(升级后/断点续算):静默串行,扫描让路,任意时刻终止均幂等续算。
  // Stage A(秒级):fp 快速指纹回填 + FLAC pcm_md5 回填(头读)——全库操作身份覆盖先于一切;
  // Stage B(后台):SHA-256 权威收敛(全文件,可中断);
  // Stage C:fp 碰撞审计——采样指纹相同但权威 hash 不同 → 该组升级整文件 fp 消歧。
  async convergeIdentities(): Promise<void> {
    if (this.converging || this.scanning || this.context === null || !Db.get().ready()) {
      return;
    }
    this.converging = true;
    try {
      const started = Date.now();
      const fpPaths = await Db.get().getPathsNeedingFp(4000);
      if (fpPaths.length > 0) {
        hilog.info(DOMAIN, TAG, 'converge stageA fp start n=%{public}d', fpPaths.length);
        let done = 0;
        let failed = 0;
        for (const p of fpPaths) {
          await this.waitScanQuiet();
          if (await this.convergePath(p, 'fp')) {
            done++;
          } else {
            failed++;
          }
        }
        hilog.info(DOMAIN, TAG, 'converge stageA fp done=%{public}d failed=%{public}d', done, failed);
      }
      const pcmPaths = await Db.get().getPathsNeedingPcmMd5(4000);
      if (pcmPaths.length > 0) {
        hilog.info(DOMAIN, TAG, 'converge stageA pcm start n=%{public}d', pcmPaths.length);
        let done = 0;
        let failed = 0;
        for (const p of pcmPaths) {
          await this.waitScanQuiet();
          if (await this.convergePath(p, 'pcm')) {
            done++;
          } else {
            failed++;
          }
        }
        hilog.info(DOMAIN, TAG, 'converge stageA pcm done=%{public}d failed=%{public}d', done, failed);
      }
      const hashPaths = await Db.get().getPathsNeedingHash(4000);
      const prefetchQueue: string[] = [];
      if (hashPaths.length > 0) {
        hilog.info(DOMAIN, TAG, 'converge stageB hash start n=%{public}d', hashPaths.length);
        let done = 0;
        let failed = 0;
        for (const p of hashPaths) {
          await this.waitScanQuiet();
          if (await this.convergePath(p, 'hash')) {
            done++;
            this.bumpHash();
            if (SettingsService.get().onlineLyrics) {
              prefetchQueue.push(p);
            }
          } else {
            failed++;
          }
        }
        hilog.info(DOMAIN, TAG, 'converge stageB hash done=%{public}d failed=%{public}d in %{public}dms',
          done, failed, Date.now() - started);
      }
      // 联网歌词预取与 SHA-256 哈希解耦:限速(800ms) + 429/503 退避 + 连续失败熔断
      if (prefetchQueue.length > 0 && SettingsService.get().onlineLyrics) {
        LrcLibClient.resetBackoff();
        for (const p of prefetchQueue) {
          if (!SettingsService.get().onlineLyrics || LrcLibClient.networkErrorCount() >= 5) {
            break;
          }
          await this.waitScanQuiet();
          await this.prefetchLyricsForPath(p);
        }
      }
      // Stage C:碰撞审计(重算后 fp 变化,集合自然收敛;整文件 128 位再撞概率 ~2^-128 可忽略)
      for (;;) {
        await this.waitScanQuiet();
        const fps = await Db.get().getCollidingFps(20);
        if (fps.length === 0) {
          break;
        }
        for (const fp of fps) {
          hilog.warn(DOMAIN, TAG, 'fp collision detected, upgrade to full-file fp %{public}s', fp);
          const paths = await Db.get().getPathsByFp(fp);
          for (const p of paths) {
            await this.waitScanQuiet();
            await this.convergeFullFp(p);
          }
        }
      }
      hilog.info(DOMAIN, TAG, 'converge all stages done in %{public}dms', Date.now() - started);
    } finally {
      this.converging = false;
      this.bumpHash(); // 终态通知(按钮态/计数复位)
    }
  }

  // 联网歌词静默预取(0.15.0):路径下全部行(整轨+CUE 分轨)缺缓存则 LRCLIB 限速拉取落缓存
  private async prefetchLyricsForPath(p: string): Promise<void> {
    try {
      const rows = await Db.get().querySongs('path = ?', [p], '', 100, 0);
      for (const s of rows) {
        if (!SettingsService.get().onlineLyrics || LrcLibClient.networkErrorCount() >= 5) {
          return;
        }
        const cached = await Db.get().getLyricsCache(s.id);
        if (cached.length > 0) {
          continue;
        }
        // 使用原始标签字段判空(displayArtist() 空时返回"未知艺人",会误查 LRCLIB)
        if (s.title.trim().length === 0 || s.artist.trim().length === 0) {
          continue;
        }
        if (LrcLibClient.isBackedOff()) {
          return;
        }
        const lrc = await LrcLibClient.fetch(s.artist.trim(), s.title.trim(), s.album.trim(), s.durationMs);
        if (lrc.length > 0) {
          await Db.get().putLyricsCache(s.id, lrc);
          hilog.info(DOMAIN, TAG, 'lyrics prefetched song=%{public}d len=%{public}d', s.id, lrc.length);
        }
        // 礼貌节流:每曲间隔 800ms 防触发 LRCLIB 429 限流
        await new Promise<void>((r: () => void): void => {
          setTimeout(r, 800);
        });
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'prefetchLyrics fail %{public}s %{public}s', p, (e as Error).message);
    }
  }

  // Stage C 消歧:整文件 xxHash3 重算单路径 fp(与采样指纹同构,mode 内可比)
  private async convergeFullFp(p: string): Promise<void> {
    try {
      const f = await fs.open(openTargetOf(p), fs.OpenMode.READ_ONLY);
      try {
        const fp = await this.fingerprintFileFd(f.fd, true);
        if (fp.length > 0) {
          await Db.get().updateSongsFpByPath(p, fp);
          hilog.info(DOMAIN, TAG, 'fp upgraded to full-file %{public}s', p);
        }
      } finally {
        fs.closeSync(f);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'fp upgrade fail %{public}s %{public}s', p, (e as Error).message);
    }
  }

  // 解析单文件并入库(含封面缓存)
  async parseAndStore(cand: FileCandidate, mtime: number, fsize: number): Promise<boolean> {
    if (this.context === null) {
      return false;
    }
    let file: fs.File | null = null;
    try {
      file = await fs.open(cand.uriOrPath, fs.OpenMode.READ_ONLY);
      const fd = file.fd;
      const readAt: ReadAt = (off: number, len: number): Uint8Array => {
        const buf = new ArrayBuffer(len);
        const n = fs.readSync(fd, buf, { offset: off, length: len });
        return new Uint8Array(buf, 0, n);
      };
      if (cand.name.toLowerCase().endsWith('.cue')) {
        return await this.parseCueFile(cand, fsize, mtime);
      }
      const meta: SongMeta = parseAudioMeta(cand.name, fsize, readAt, readAt);
      if (!meta.ok) {
        hilog.warn(DOMAIN, TAG, 'parse fail(跳过) %{public}s', cand.path);
        return false;
      }
      // 操作身份:三窗采样快速指纹(毫秒级;失败留空该行退回 path 语义)。SHA-256 交后台收敛
      const fp = await this.fingerprintFileFd(fd, false);
      // 同 path 已有 CUE 分轨行 → 不再落整轨行(两者共用 path UNIQUE,分轨为准)
      const cueRows = await Db.get().querySongs('path = ? AND cue_start_ms > 0', [cand.path], '', 1, 0);
      if (cueRows.length > 0) {
        hilog.info(DOMAIN, TAG, 'skip fulltrack (cue tracks exist) %{public}s', cand.name);
        return true;
      }
      const s = new Song();
      s.fp = fp;
      s.pcmMd5 = meta.pcmMd5; // 仅 FLAC 非空(MetaParse 从 STREAMINFO 提取)
      s.path = cand.path;
      s.fileSize = fsize;
      s.mtime = mtime;
      s.title = meta.title;
      s.artist = meta.artist;
      s.album = meta.album;
      s.albumArtist = meta.albumArtist.length > 0 ? meta.albumArtist : meta.artist;
      s.genre = meta.genre;
      s.year = meta.year;
      s.trackNo = meta.trackNo;
      s.discNo = meta.discNo;
      s.durationMs = meta.durationMs;
      s.sampleRate = meta.sampleRate;
      s.bitDepth = meta.bitDepth;
      s.channels = meta.channels;
      s.bitrateKbps = meta.bitrateKbps;
      s.codec = meta.codec;
      s.rgTrackGain = meta.rgTrackGain;
      s.rgTrackPeak = meta.rgTrackPeak;
      s.rgAlbumGain = meta.rgAlbumGain;
      s.rgAlbumPeak = meta.rgAlbumPeak;
      if (meta.coverData !== null && meta.coverData.length > 0) {
        s.artPath = await this.saveCover(meta.coverData, meta.coverMime, fsize, mtime);
      }
      const known = await Db.get().querySongs('path = ?', [cand.path], '', 1, 0);
      if (known.length > 0) {
        // 同路径:原位更新(内容已变,hash 置空待后台重收敛)
        s.id = known[0].id;
        const bucket: relationalStore.ValuesBucket = {
          'title': s.title, 'artist': s.artist, 'album': s.album, 'album_artist': s.albumArtist,
          'genre': s.genre, 'year': s.year, 'track_no': s.trackNo, 'disc_no': s.discNo,
          'duration_ms': s.durationMs, 'sample_rate': s.sampleRate, 'bit_depth': s.bitDepth,
          'channels': s.channels, 'bitrate_kbps': s.bitrateKbps, 'codec': s.codec,
          'file_size': s.fileSize, 'mtime': s.mtime, 'art_path': s.artPath,
          'hash': '', 'fp': s.fp, 'pcm_md5': s.pcmMd5,
          'rg_track_gain': s.rgTrackGain, 'rg_track_peak': s.rgTrackPeak,
          'rg_album_gain': s.rgAlbumGain, 'rg_album_peak': s.rgAlbumPeak
        };
        await Db.get().updateSongFields(s.id, bucket);
        this.progress.updated++;
      } else {
        // 跨路径身份判定 1:操作身份 fp(同一份文件)
        if (fp.length > 0) {
          const ident = await Db.get().querySongs('fp = ? AND cue_start_ms = 0', [fp], '', 1, 0);
          if (ident.length > 0) {
            if (await this.fileAlive(ident[0].path)) {
              // 无感知查重:同内容已在库且旧文件仍可达 → 跳过
              this.progress.deduped++;
              hilog.info(DOMAIN, TAG, 'dedup skip %{public}s (dup of %{public}s)', cand.name, ident[0].path);
              return true;
            }
            // 移动认领:fp 同 ⇒ 同内容,旧 hash 仍有效保留;id 与全部关系保留
            await Db.get().updateSongFields(ident[0].id,
              { 'path': cand.path, 'mtime': mtime, 'file_size': fsize, 'pcm_md5': s.pcmMd5 });
            this.progress.relinked++;
            hilog.info(DOMAIN, TAG, 'relink song=%{public}d -> %{public}s', ident[0].id, cand.path);
            return true;
          }
        }
        // 跨路径身份判定 2:音频身份 pcm_md5(FLAC 改标签后移动;仅认领,不做查重跳过——同音频不同文件是合法多版本)
        if (s.pcmMd5.length > 0) {
          const ident2 = await Db.get().querySongs('pcm_md5 = ? AND cue_start_ms = 0', [s.pcmMd5], '', 1, 0);
          if (ident2.length > 0 && !(await this.fileAlive(ident2[0].path))) {
            // 音频同但文件已不同(重标签):旧 hash 失效置空,fp/pcm 随新文件
            await Db.get().updateSongFields(ident2[0].id,
              { 'path': cand.path, 'fp': s.fp, 'pcm_md5': s.pcmMd5, 'hash': '', 'mtime': mtime, 'file_size': fsize });
            this.progress.relinked++;
            hilog.info(DOMAIN, TAG, 'relink(pcm) song=%{public}d -> %{public}s', ident2[0].id, cand.path);
            return true;
          }
        }
        s.id = await Db.get().upsertSong(s, false);
        this.progress.added++;
      }
      hilog.debug(DOMAIN, TAG, 'stored [%{public}s] %{public}s %{public}dms %{public}dbit/%{public}d',
        s.codec, s.title, s.durationMs, s.bitDepth, s.sampleRate);
      return true;
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'parseAndStore fail %{public}s %{public}s', cand.path, (e as Error).message);
      return false;
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (e) {
        }
      }
    }
  }

  // CUE 文本解码:先识别 BOM(UTF-8/UTF-16LE/BE),再严格 UTF-8 → GB18030 → Shift-JIS → Latin1 兜底
  private decodeCueBytes(bytes: Uint8Array): string {
    if (bytes.length >= 3 && bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF) {
      return util.TextDecoder.create('utf-8').decodeToString(bytes.subarray(3));
    }
    if (bytes.length >= 2 && bytes[0] === 0xFF && bytes[1] === 0xFE) {
      return util.TextDecoder.create('utf-16le').decodeToString(bytes.subarray(2));
    }
    if (bytes.length >= 2 && bytes[0] === 0xFE && bytes[1] === 0xFF) {
      return util.TextDecoder.create('utf-16be').decodeToString(bytes.subarray(2));
    }
    try {
      return util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(bytes);
    } catch (e) {
      // 非 UTF-8(常见中文 GBK/GB18030 或日文 Shift-JIS CUE)
    }
    try {
      return util.TextDecoder.create('gb18030', { fatal: true }).decodeToString(bytes);
    } catch (e2) {
    }
    try {
      return util.TextDecoder.create('shift_jis').decodeToString(bytes);
    } catch (e3) {
    }
    return this.abToString(bytes);
  }

  // 校验 CUE FILE 相对路径安全性:禁止 ../ 穿越、绝对路径、NUL 字符或盘符
  private safeCueRelativePath(raw: string): string {
    const norm = raw.trim().split('\\').join('/');
    if (norm.length === 0 || norm.indexOf('\0') >= 0 || norm.startsWith('/') || norm.indexOf(':') >= 0) {
      return '';
    }
    const segs = norm.split('/').filter((s: string): boolean => s.length > 0 && s !== '.');
    if (segs.length === 0) {
      return '';
    }
    for (const seg of segs) {
      if (seg === '..') {
        return '';
      }
    }
    return segs.join('/');
  }

  private cueCacheKey(cuePath: string): string {
    const enc = new util.TextEncoder();
    const bytes = enc.encodeInto(cuePath);
    return `cueCache_${fnv1a(bytes).toString(16)}`;
  }

  private async isCueCacheFresh(cuePath: string, cueMtime: number, cueSize: number): Promise<boolean> {
    const cached = await Db.get().getSetting(this.cueCacheKey(cuePath), '');
    if (cached.length === 0) {
      return false;
    }
    const parts = cached.split('\u0001');
    if (parts.length < 5) {
      return false;
    }
    if (Number(parts[0]) !== cueMtime || Number(parts[1]) !== cueSize) {
      return false;
    }
    const cachedAMtime = Number(parts[2]);
    const cachedASize = Number(parts[3]);
    const audioKey = parts[4];
    try {
      const ast = await fs.stat(openTargetOf(audioKey));
      if (Math.floor(ast.mtime) !== cachedAMtime || ast.size !== cachedASize) {
        return false;
      }
    } catch (e) {
      return false;
    }
    const rows = await Db.get().querySongs('path = ?', [audioKey], '', 1, 0);
    return rows.length > 0;
  }

  // CUE 分轨:cue 同目录音频文件 → 每轨一条记录(同 path 多行,cue_start_ms/cue_end_ms 裁剪)
  private async parseCueFile(cand: FileCandidate, fsize: number, mtime: number): Promise<boolean> {
    try {
      let cueFile: fs.File | null = null;
      let audioFile: fs.File | null = null;
      try {
        cueFile = await fs.open(cand.uriOrPath, fs.OpenMode.READ_ONLY);
        const cueFd = cueFile.fd;
        const readCue: ReadAt = (off: number, len: number): Uint8Array => {
          const buf = new ArrayBuffer(len);
          const n = fs.readSync(cueFd, buf, { offset: off, length: len });
          return new Uint8Array(buf, 0, n);
        };
        const text = this.decodeCueBytes(readCue(0, Math.min(fsize, 512 * 1024)));
        if (!looksLikeCue(text)) {
          return false;
        }
        const sheet: CueSheet = parseCue(text);
        if (!sheet.valid()) {
          return false;
        }
        const safeRel = this.safeCueRelativePath(sheet.audioFile);
        if (safeRel.length === 0) {
          hilog.warn(DOMAIN, TAG, 'cue rejected unsafe audioFile %{public}s', sheet.audioFile);
          return false;
        }
        const dir = cand.path.substring(0, cand.path.lastIndexOf('/') + 1);
        const audioKey = `${dir}${safeRel}`;
        const audioPath = openTargetOf(audioKey); // CUE 同目录音频:库键保前缀,fs 打开剥前缀
        // 先读取关联音频文件真实 stat(mtime/file_size 以音频本体为准,而非 .cue 文本文件)
        let aSize = 0;
        let aMtime = 0;
        try {
          const ast = await fs.stat(audioPath);
          aSize = ast.size;
          aMtime = Math.floor(ast.mtime);
        } catch (e) {
          aSize = 0;
          aMtime = 0;
        }
        // 音频头解析(时长/编码/位深/封面)
        let audioDurMs = 0;
        let audioArt = '';
        let codec = '';
        let sr = 0;
        let bd = 0;
        let audioFp = ''; // 音频文件操作身份(全部分轨共用)
        let audioPcm = ''; // 音频内容身份(仅 FLAC)
        // fp 复用:比对音频文件真实 mtime/fileSize(修复用 .cue stat 比对致音频替换后误复用旧 fp)
        const fpRow = await Db.get().querySongs("path = ? AND fp != ''", [audioKey], 'date_added DESC', 1, 0);
        if (fpRow.length > 0 && aSize > 0 && fpRow[0].mtime === aMtime && fpRow[0].fileSize === aSize) {
          audioFp = fpRow[0].fp;
          audioPcm = fpRow[0].pcmMd5;
        }
        // 整轨行 = cue_start=0 且 cue_end=-1(排除 CueA 这类 start=0 的分轨行,否则末轨时长算错)
        const known = await Db.get().querySongs('path = ? AND cue_start_ms = 0 AND cue_end_ms = -1',
          [audioKey], '', 1, 0);
        if (known.length > 0) {
          audioDurMs = known[0].durationMs;
          audioArt = known[0].artPath;
          codec = known[0].codec;
          sr = known[0].sampleRate;
          bd = known[0].bitDepth;
          if (audioPcm.length === 0) {
            audioPcm = known[0].pcmMd5;
          }
        } else {
          try {
            audioFile = await fs.open(audioPath, fs.OpenMode.READ_ONLY);
            const aFd = audioFile.fd;
            const readAudio: ReadAt = (off: number, len: number): Uint8Array => {
              const buf = new ArrayBuffer(len);
              const n = fs.readSync(aFd, buf, { offset: off, length: len });
              return new Uint8Array(buf, 0, n);
            };
            if (aSize === 0) {
              try {
                const ast2 = fs.statSync(aFd);
                aSize = ast2.size;
                aMtime = Math.floor(ast2.mtime);
              } catch (e) {
                aSize = 0;
              }
            }
            const meta = parseAudioMeta(sheet.audioFile, aSize, readAudio, readAudio);
            codec = meta.codec;
            sr = meta.sampleRate;
            bd = meta.bitDepth;
            audioDurMs = meta.durationMs;
            // 操作身份(仅未复用时求值,毫秒级;fd 打开期间完成);SHA-256 交后台收敛
            if (audioFp.length === 0) {
              audioFp = await this.fingerprintFileFd(aFd, false);
            }
            if (audioPcm.length === 0) {
              audioPcm = meta.pcmMd5;
            }
            if (meta.coverData !== null && meta.coverData.length > 0) {
              audioArt = await this.saveCover(meta.coverData, meta.coverMime, aSize, aMtime > 0 ? aMtime : mtime);
            }
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'cue audio probe fail %{public}s', (e as Error).message);
          }
        }
        // 兜底:仍无操作身份(元数据探针失败)→ 单独打开求值
        if (audioFp.length === 0 && audioFile === null) {
          try {
            audioFile = await fs.open(audioPath, fs.OpenMode.READ_ONLY);
            audioFp = await this.fingerprintFileFd(audioFile.fd, false);
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'cue audio fp fail %{public}s', (e as Error).message);
          }
        }
        // 清掉同 path 整轨行(先扫到音频后扫到 cue 的顺序),分轨为准(必须限定 cue_end_ms = -1,避免误删 CUE 首轨)
        const fullRow = await Db.get().querySongs('path = ? AND cue_start_ms = 0 AND cue_end_ms = -1', [audioKey], '', 1, 0);
        if (fullRow.length > 0) {
          await Db.get().removeSongCompletely(fullRow[0].id);
          hilog.info(DOMAIN, TAG, 'cue replaces fulltrack row %{public}s', audioKey);
        }
        let added = 0;
        const effectiveSize = aSize > 0 ? aSize : fsize;
        const effectiveMtime = aMtime > 0 ? aMtime : mtime;
        for (const t of sheet.tracks) {
          const song = new Song();
          song.fp = audioFp;
          song.pcmMd5 = audioPcm;
          song.path = audioKey;
          song.fileSize = effectiveSize;
          song.mtime = effectiveMtime;
          song.title = t.title.length > 0 ? t.title : `${sheet.albumTitle} Track ${t.index}`;
          song.artist = t.performer.length > 0 ? t.performer : sheet.albumPerformer;
          song.album = sheet.albumTitle;
          song.albumArtist = sheet.albumPerformer;
          song.trackNo = t.index;
          song.durationMs = t.endMs > t.startMs ? t.endMs - t.startMs : Math.max(0, audioDurMs - t.startMs);
          song.sampleRate = sr;
          song.bitDepth = bd;
          song.codec = codec;
          song.cueStartMs = t.startMs;
          // 末轨 end=-1(文件末尾):回填音频实际时长,播放侧区间终点/时长判断才有效
          // (-1 入库会让 playSong/ticker 的 cueEnd>cueStart 判断失效,durationMs 退化为整文件时长)
          song.cueEndMs = t.endMs > t.startMs ? t.endMs
            : (audioDurMs > t.startMs ? audioDurMs : -1);
          song.artPath = audioArt;
          const dup = await Db.get().querySongs('path = ? AND cue_start_ms = ?', [audioKey, t.startMs], '', 50, 0);
          if (dup.length > 1) {
            // 同键重复行(历史脏数据):仅留首行
            for (let d = 1; d < dup.length; d++) {
              await Db.get().removeSongCompletely(dup[d].id);
            }
          }
          if (dup.length > 0) {
            if (dup[0].mtime === effectiveMtime && dup[0].fileSize === effectiveSize && dup[0].title === song.title &&
              dup[0].durationMs === song.durationMs && dup[0].cueEndMs === song.cueEndMs) {
              continue;
            }
            song.id = dup[0].id;
            const bucket: relationalStore.ValuesBucket = {
              'title': song.title, 'artist': song.artist, 'album': song.album, 'album_artist': song.albumArtist,
              'track_no': song.trackNo, 'duration_ms': song.durationMs, 'mtime': song.mtime,
              'file_size': song.fileSize, 'sample_rate': song.sampleRate, 'bit_depth': song.bitDepth, 'codec': song.codec,
              'cue_start_ms': song.cueStartMs, 'cue_end_ms': song.cueEndMs, 'art_path': song.artPath,
              'hash': '', 'fp': audioFp, 'pcm_md5': audioPcm
            };
            await Db.get().updateSongFields(song.id, bucket);
            this.progress.updated++;
            added++;
          } else {
            // 跨路径身份判定 1:操作身份 (fp, cueStartMs) 相同 = 同一轨
            if (audioFp.length > 0) {
              const ident = await Db.get().querySongs('fp = ? AND cue_start_ms = ?', [audioFp, t.startMs], '', 1, 0);
              if (ident.length > 0) {
                if (await this.fileAlive(ident[0].path)) {
                  // 无感知查重:同内容分轨已在库且旧文件仍可达 → 跳过
                  this.progress.deduped++;
                  hilog.info(DOMAIN, TAG, 'cue dedup skip track=%{public}d (dup of %{public}s)',
                    t.index, ident[0].path);
                  continue;
                }
                // 移动认领:fp 同 ⇒ 同内容,旧 hash 保留
                await Db.get().updateSongFields(ident[0].id,
                  { 'path': audioKey, 'mtime': effectiveMtime, 'file_size': effectiveSize, 'pcm_md5': audioPcm });
                this.progress.relinked++;
                added++;
                hilog.info(DOMAIN, TAG, 'cue relink song=%{public}d track=%{public}d -> %{public}s',
                  ident[0].id, t.index, audioKey);
                continue;
              }
            }
            // 跨路径身份判定 2:音频身份 (pcm_md5, cueStartMs)(仅认领)
            if (audioPcm.length > 0) {
              const ident2 = await Db.get().querySongs('pcm_md5 = ? AND cue_start_ms = ?', [audioPcm, t.startMs], '', 1, 0);
              if (ident2.length > 0 && !(await this.fileAlive(ident2[0].path))) {
                await Db.get().updateSongFields(ident2[0].id,
                  { 'path': audioKey, 'fp': audioFp, 'pcm_md5': audioPcm, 'hash': '', 'mtime': effectiveMtime, 'file_size': effectiveSize });
                this.progress.relinked++;
                added++;
                hilog.info(DOMAIN, TAG, 'cue relink(pcm) song=%{public}d track=%{public}d -> %{public}s',
                  ident2[0].id, t.index, audioKey);
                continue;
              }
            }
            await Db.get().upsertSong(song, false);
            this.progress.added++;
            added++;
          }
        }
        // 清理本 cue 的过期分轨行(同 path 但起点不在本 sheet 轨道集合——cue 时间轴变更残留)
        const startList: number[] = sheet.tracks.map((t: CueTrack): number => t.startMs);
        const staleRows = await Db.get().querySongs('path = ? AND cue_start_ms > 0', [audioKey], '', 50, 0);
        for (const r of staleRows) {
          if (startList.indexOf(r.cueStartMs) < 0) {
            await Db.get().removeSongCompletely(r.id);
            hilog.info(DOMAIN, TAG, 'cue stale row removed %{public}s start=%{public}d', audioPath, r.cueStartMs);
          }
        }
        // 写入双 stat 缓存(.cue + 音频),后续重扫未变化时直接跳过解析
        if (aSize > 0) {
          await Db.get().setSetting(this.cueCacheKey(cand.path),
            `${mtime}\u0001${fsize}\u0001${aMtime}\u0001${aSize}\u0001${audioKey}`);
        }
        hilog.info(DOMAIN, TAG, 'cue stored %{public}s tracks=%{public}d added=%{public}d',
          cand.name, sheet.tracks.length, added);
        return added > 0;
      } finally {
        if (cueFile !== null) {
          try {
            fs.closeSync(cueFile);
          } catch (e) {
          }
        }
        if (audioFile !== null) {
          try {
            fs.closeSync(audioFile);
          } catch (e) {
          }
        }
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'parseCueFile fail %{public}s %{public}s', cand.path, (e as Error).message);
      return false;
    }
  }

  private async saveCover(data: Uint8Array, mime: string, fsize: number, mtime: number): Promise<string> {
    if (this.context === null) {
      return '';
    }
    const dir = `${this.context.filesDir}/art`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
    } catch (e) {
      try {
        fs.mkdirSync(dir, true);
      } catch (e2) {
        return '';
      }
    }
    const ext = mime.indexOf('png') >= 0 ? 'png' : 'jpg';
    const h1 = fnv1a(data.subarray(0, Math.min(data.length, 4096)));
    const name = `${h1.toString(16)}_${(fsize % 100000)}_${(mtime % 100000)}.${ext}`;
    const path = `${dir}/${name}`;
    try {
      if (fs.accessSync(path) && fs.statSync(path).size > 0) {
        return `file://${path}`;
      }
    } catch (e) {
      // 不存在或 stat 失败则重建
    }
    const tmp = `${path}.tmp_${Date.now()}`;
    let f: fs.File | null = null;
    try {
      f = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      const standalone: ArrayBuffer = data.slice().buffer as ArrayBuffer;
      fs.writeSync(f.fd, standalone);
      fs.closeSync(f);
      f = null;
      fs.renameSync(tmp, path);
      return `file://${path}`; // Image 组件需要 file:// URI;AVSession mediaImage 同样兼容
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'saveCover fail %{public}s', (e as Error).message);
      try {
        fs.unlinkSync(tmp);
      } catch (e2) {
      }
      return '';
    } finally {
      if (f !== null) {
        try {
          fs.closeSync(f);
        } catch (e3) {
        }
      }
    }
  }

  // 遍历一个根目录(path 类型 / uri 目录 / file 单文件)
  private async walkRoot(root: RootFolder): Promise<FileCandidate[]> {
    const out: FileCandidate[] = [];
    if (root.type === 'path') {
      try {
        const names = await fs.listFile(root.value, { recursion: true });
        for (const rel of names) {
          // rel 以 '/' 开头:相对根的路径
          const name = rel.substring(rel.lastIndexOf('/') + 1);
          const isCue = name.toLowerCase().endsWith('.cue');
          if (!isAudioExt(name) && !isCue) {
            continue;
          }
          const dirPath = root.value.endsWith('/') ? root.value : `${root.value}/`;
          const fullPath = `${dirPath}${rel.startsWith('/') ? rel.substring(1) : rel}`;
          out.push(new FileCandidate(name, fullPath, fullPath));
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'listFile fail %{public}s %{public}s', root.value, (e as Error).message);
      }
    } else if (root.type === 'file') {
      // AudioViewPicker 选中的单个音频文件 URI
      const name = this.uriDisplayName(root.value);
      if (isAudioExt(name)) {
        out.push(new FileCandidate(name, `uri:${root.value}`, root.value));
      }
    } else {
      // URI 目录根:fs.listFile 对 docs URI 的支持随版本/设备而异,失败仅告警
      try {
        const names = await fs.listFile(root.value, { recursion: true });
        hilog.info(DOMAIN, TAG, 'listFile(URI) ok n=%{public}d', names.length);
        for (const rel of names) {
          const name = rel.substring(rel.lastIndexOf('/') + 1);
          const isCue = name.toLowerCase().endsWith('.cue');
          if (!isAudioExt(name) && !isCue) {
            continue;
          }
          const childUri = `${root.value}${root.value.endsWith('/') ? '' : '/'}${rel.startsWith('/') ? rel.substring(1) : rel}`;
          out.push(new FileCandidate(name, `uri:${childUri}`, childUri));
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'listFile(URI) fail %{public}s %{public}s (建议改用「选择音频文件」入口)',
          root.value, (e as Error).message);
      }
    }
    return out;
  }

  // URI 末段文件名(容错解码)
  private uriDisplayName(uri: string): string {
    const tail = uri.substring(uri.lastIndexOf('/') + 1);
    try {
      return decodeURIComponent(tail);
    } catch (e) {
      return tail;
    }
  }
  // ===== 调试语料生成(SELinux 拦 shell 写沙箱时的验证通道) =====
  // 正弦波 PCM16/44.1 mono WAV + CUE 表;gapless/CUE 区间/统计验证用。
  async genDebugCorpus(): Promise<void> {
    if (this.context === null) {
      return;
    }
    const dir = `${this.context.filesDir}/music`;
    const sr = 44100;
    const mkWav = (name: string, freq: number, seconds: number): void => {
      const n = sr * seconds;
      const buf = new ArrayBuffer(44 + n * 2);
      const dv = new DataView(buf);
      const ws = (off: number, txt: string): void => {
        for (let i = 0; i < txt.length; i++) {
          dv.setUint8(off + i, txt.charCodeAt(i));
        }
      };
      ws(0, 'RIFF');
      dv.setUint32(4, 36 + n * 2, true);
      ws(8, 'WAVE');
      ws(12, 'fmt ');
      dv.setUint32(16, 16, true);
      dv.setUint16(20, 1, true);
      dv.setUint16(22, 1, true);
      dv.setUint32(24, sr, true);
      dv.setUint32(28, sr * 2, true);
      dv.setUint16(32, 2, true);
      dv.setUint16(34, 16, true);
      ws(36, 'data');
      dv.setUint32(40, n * 2, true);
      for (let i = 0; i < n; i++) {
        const v = Math.sin(2 * Math.PI * freq * i / sr);
        dv.setInt16(44 + i * 2, Math.round(v * 28000), true);
      }
      let f: fs.File | null = null;
      try {
        f = fs.openSync(`${dir}/${name}`,
          fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        fs.writeSync(f.fd, buf);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'gen wav %{public}s fail %{public}s', name, (e as Error).message);
      } finally {
        if (f !== null) {
          try {
            fs.closeSync(f);
          } catch (e2) {
          }
        }
      }
    };
    try {
      mkWav('dbg_a.wav', 440, 10);
      mkWav('dbg_b.wav', 660, 10);
      mkWav('dbg_cue.wav', 220, 28);
      const cueText = 'FILE "dbg_cue.wav" WAVE\n  TRACK 01 AUDIO\n    TITLE "CueA"\n    INDEX 01 00:00:00\n' +
        '  TRACK 02 AUDIO\n    TITLE "CueB"\n    INDEX 01 00:12:00\n';
      let cf: fs.File | null = null;
      try {
        cf = fs.openSync(`${dir}/dbg_cue.cue`,
          fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        fs.writeSync(cf.fd, cueText);
      } finally {
        if (cf !== null) {
          try {
            fs.closeSync(cf);
          } catch (e3) {
          }
        }
      }
      hilog.info(DOMAIN, TAG, 'debug corpus generated');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'genDebugCorpus fail %{public}s', (e as Error).message);
    }
  }
}

export class FileCandidate {
  name: string;
  path: string;       // 库中稳定键(path 或 uri:xxx)
  uriOrPath: string;  // fs 打开用(URI 或真实路径)

  constructor(name: string, path: string, uriOrPath: string) {
    this.name = name;
    this.path = path;
    this.uriOrPath = uriOrPath;
  }
}

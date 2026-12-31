import { describe, beforeAll, afterAll, it, expect } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import timbravaCore from 'libtimbrava_core.so';
import { parseAudioMeta, ReadAt } from '../../../main/ets/data/tag/MetaParse';
import { extractFlacLyrics } from '../../../main/ets/data/lyrics/LyricsExtractor';

const DOMAIN = 0x0001;
const TAG = '[TimbravaTest][Native]';

interface NativeTrackInfo {
  ok: boolean;
  msg: string;
  sampleRate: number;
  channels: number;
  bitDepth: number;
  dsdRate: number;
  totalFrames: number;
  codec: string;
}

interface NativeAnalyzeResult {
  ok: boolean;
  msg: string;
  rmsDb: number;
  peak: number;
  durationMs: number;
}

interface NativeEnvelopeResult {
  ok: boolean;
  msg: string;
  data: Float32Array;
}

interface NativeVizResult {
  ok: boolean;
  frameId: number;
  rmsDb: number;
  peak: number;
  bands: Float32Array;
}

interface NativeTagResult {
  ok: boolean;
  msg: string;
}

interface NativeTestModule {
  openFd(fd: number): NativeTrackInfo;
  openNextFd(fd: number): boolean;
  clearNextTrack(): void;
  play(): void;
  pause(): void;
  stop(): void;
  seek(ms: number): boolean;
  setVolume(v: number): void;
  getPosition(): number;
  getDuration(): number;
  pollEvents(): Array<string>;
  shutdown(): void;
  setPeqEnabled(on: boolean): void;
  setPeqBand(index: number, type: number, freq: number, gainDb: number, q: number): void;
  setReplayGain(trackGainDb: number, trackPeak: number, albumGainDb: number, albumPeak: number, mode: number): void;
  setSpeed(speed: number): void;
  setSkipSilence(on: boolean): void;
  setCrossfade(on: boolean, ms: number): void;
  setBalance(balance: number, mono: boolean): void;
  vizSetEnabled(on: boolean): void;
  vizPoll(): NativeVizResult;
  analyzeFd(fd: number): Promise<NativeAnalyzeResult>;
  envelopeFd(fd: number, buckets: number): Promise<NativeEnvelopeResult>;
  hashFd(fd: number): Promise<string>;
  fingerprintFd(fd: number, full: boolean): Promise<string>;
  writeFlacTags(srcPath: string, tmpPath: string, title: string, artist: string, album: string,
    albumArtist: string, genre: string, year: string, trackNo: string, discNo: string): Promise<NativeTagResult>;
}

// 515B 最小合法 FLAC(VORBIS_COMMENT 为 last=1 尾块、无 PADDING,含 REPLAYGAIN_TRACK_GAIN=-6.5 dB 与 LYRICS=KeepThisLyricLine)
const MINI_LAST_VC_FLAC_B64 =
  'ZkxhQwAAACIDcgNyAAFCAAFCCsRA8AAAA3IozNjC/kaP9y1kjQ5J6JPlhAAAkw0AAABMYXZmNjMuMTguMTAwBQAAAA8AAAB0aXRsZT1PcmlnVGl0bGURAAAAYXJ0aXN0PU9yaWdBcnRpc3QdAAAAUkVQTEFZR0FJTl9UUkFDS19HQUlOPS02LjUgZEIYAAAATFlSSUNTPUtlZXBUaGlzTHlyaWNMaW5lFQAAAGVuY29kZXI9TGF2ZjYzLjE4LjEwMP/4eQgAA3EOTAAAAQAB/wL9A/gE7gXg5ibHyhgK4Ai4Ht99wKBAChMmYQoZkkkyFChhSUJTAiFJYaZzQpTeUnM5OZTJQ8PJkkmTJQwoeHCcJQnJkyZMyhThZIhpTmlPmUJzM5kwoEQoFApMMkhQmTCESHJnMyU5QiGZnP5wiFDKZmTJQJOGhyFChmGTDwoWGZOBSEpKBTDhEKFoaYUyhEOaFQlnMNCkKTMnDMmHDIZMlJScNChQpKQiE8PC5oaGlJEJSknCUhQ8IgShhQKBSGSFJMMmQyZkkyYUwpmUIhlKb+czhwuUChKZyZhmQpJhmGcKHJhmFOGUCzOWFJZmyhSUPOc5QnCyZJQwpCkMhQyFDM5ChJM5QlM+UymZzodCJKFk8mFJhSShSEyZCUJkkkkwoSmHhQKZKFDykoecKFPKe4I=';

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, ms);
  });
}

function writeAscii(u8: Uint8Array, off: number, s: string): void {
  for (let i = 0; i < s.length; i++) {
    u8[off + i] = s.charCodeAt(i) & 0xFF;
  }
}

// 合成 16-bit 立体声 PCM WAV(可选奇数长度 JUNK chunk,同时验证奇数块 pad 对齐修复)
function buildWavFile(path: string, sampleRate: number, durationMs: number, freqHz: number,
  amp: number, withOddJunk: boolean): void {
  const channels = 2;
  const frames = Math.floor(sampleRate * durationMs / 1000);
  const dataBytes = frames * channels * 2;
  // JUNK chunk: 8B header + 5B payload + 1B pad = 14B
  const junkTotal = withOddJunk ? 14 : 0;
  const totalBytes = 12 + 24 + junkTotal + 8 + dataBytes;
  const ab = new ArrayBuffer(totalBytes);
  const u8 = new Uint8Array(ab);
  const dv = new DataView(ab);

  writeAscii(u8, 0, 'RIFF');
  dv.setUint32(4, totalBytes - 8, true);
  writeAscii(u8, 8, 'WAVE');

  let pos = 12;
  writeAscii(u8, pos, 'fmt ');
  dv.setUint32(pos + 4, 16, true);
  dv.setUint16(pos + 8, 1, true); // PCM
  dv.setUint16(pos + 10, channels, true);
  dv.setUint32(pos + 12, sampleRate, true);
  dv.setUint32(pos + 16, sampleRate * channels * 2, true);
  dv.setUint16(pos + 20, channels * 2, true);
  dv.setUint16(pos + 22, 16, true);
  pos += 24;

  if (withOddJunk) {
    writeAscii(u8, pos, 'JUNK');
    dv.setUint32(pos + 4, 5, true); // 奇数长度:规范要求后跟 1B pad
    u8[pos + 8] = 1;
    u8[pos + 9] = 2;
    u8[pos + 10] = 3;
    u8[pos + 11] = 4;
    u8[pos + 12] = 5;
    u8[pos + 13] = 0; // pad
    pos += 14;
  }

  writeAscii(u8, pos, 'data');
  dv.setUint32(pos + 4, dataBytes, true);
  pos += 8;

  const twoPiF = 2 * Math.PI * freqHz / sampleRate;
  for (let i = 0; i < frames; i++) {
    const sample = Math.round(amp * 32767 * Math.sin(twoPiF * i));
    const clamped = Math.max(-32768, Math.min(32767, sample));
    dv.setInt16(pos + i * 4, clamped, true);
    dv.setInt16(pos + i * 4 + 2, clamped, true);
  }

  const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, ab);
  } finally {
    fs.closeSync(f);
  }
}

// 合成小体积(<16MB,走 64KB 缓存路径)立体声 DSF 文件(支持 DSD64=2822400 / DSD256=11289600)
function buildDsfFile(path: string, dsdRate: number, durationMs: number): void {
  const channels = 2;
  const blockSize = 4096;
  const sampleCountPerCh = Math.floor(dsdRate * durationMs / 1000);
  const bytesPerCh = Math.ceil(sampleCountPerCh / 8);
  const blocks = Math.max(2, Math.ceil(bytesPerCh / blockSize));
  const dataPayloadBytes = blocks * channels * blockSize;
  const headerBytes = 28 + 52 + 12;
  const totalBytes = headerBytes + dataPayloadBytes;

  const ab = new ArrayBuffer(totalBytes);
  const u8 = new Uint8Array(ab);
  const dv = new DataView(ab);

  // 'DSD ' chunk (28B)
  writeAscii(u8, 0, 'DSD ');
  dv.setBigUint64(4, 28n, true);
  dv.setBigUint64(12, BigInt(totalBytes), true);
  dv.setBigUint64(20, 0n, true); // no metadata

  // 'fmt ' chunk (52B)
  const fmtOff = 28;
  writeAscii(u8, fmtOff, 'fmt ');
  dv.setBigUint64(fmtOff + 4, 52n, true);
  dv.setUint32(fmtOff + 12, 1, true); // version
  dv.setUint32(fmtOff + 16, 0, true); // DSD raw
  dv.setUint32(fmtOff + 20, 2, true); // stereo channel type
  dv.setUint32(fmtOff + 24, channels, true);
  dv.setUint32(fmtOff + 28, dsdRate, true);
  dv.setUint32(fmtOff + 32, 1, true); // 1 bit
  dv.setBigUint64(fmtOff + 36, BigInt(blocks * blockSize * 8), true);
  dv.setUint32(fmtOff + 44, blockSize, true);
  dv.setUint32(fmtOff + 48, 0, true);

  // 'data' chunk (12B header + payload)
  const dataOff = 80;
  writeAscii(u8, dataOff, 'data');
  dv.setBigUint64(dataOff + 4, BigInt(12 + dataPayloadBytes), true);
  // 填充无直流偏置的 0x69 / 0x96 交替数据
  const payloadStart = 92;
  for (let i = 0; i < dataPayloadBytes; i++) {
    u8[payloadStart + i] = ((i & 32) === 0) ? 0x96 : 0x69;
  }

  const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, ab);
  } finally {
    fs.closeSync(f);
  }
}

export default function nativeEngineTest() {
  let tmpDir = '';
  const createdFiles: string[] = [];
  const nativeMod = timbravaCore as NativeTestModule;

  const regFile = (name: string): string => {
    const p = `${tmpDir}/${name}`;
    createdFiles.push(p);
    return p;
  };

  describe('NativeEngineEmulatorSuite', () => {
    beforeAll(() => {
      const appCtx = abilityDelegatorRegistry.getAbilityDelegator().getAppContext();
      tmpDir = `${appCtx.cacheDir}/ohos_test_native`;
      try {
        if (!fs.accessSync(tmpDir)) {
          fs.mkdirSync(tmpDir, true);
        }
      } catch (e) {
        fs.mkdirSync(tmpDir, true);
      }
      nativeMod.stop();
      nativeMod.setVolume(0.05); // 测试期间低音量防刺耳
      nativeMod.setSpeed(1.0);
      nativeMod.setCrossfade(false, 0);
      nativeMod.setPeqEnabled(false);
      nativeMod.setSkipSilence(false);
      nativeMod.setBalance(0, false);
      nativeMod.vizSetEnabled(false);
    });

    afterAll(() => {
      nativeMod.stop();
      nativeMod.setSpeed(1.0);
      nativeMod.setCrossfade(false, 0);
      nativeMod.setPeqEnabled(false);
      nativeMod.vizSetEnabled(false);
      nativeMod.setVolume(1.0);
      for (const p of createdFiles) {
        try {
          fs.unlinkSync(p);
        } catch (e) {
        }
      }
    });

    it('wav_odd_junk_peq_double_biquad_speed_and_seek', 0, async () => {
      const p = regFile('test_peq_speed.wav');
      buildWavFile(p, 44100, 3000, 440, 0.5, true);
      const f = fs.openSync(p, fs.OpenMode.READ_ONLY);
      try {
        const info = nativeMod.openFd(f.fd);
        expect(info.ok).assertTrue();
        expect(info.codec).assertEqual('wav');
        expect(info.sampleRate).assertEqual(44100);
        expect(info.channels).assertEqual(2);
        expect(info.bitDepth).assertEqual(16);
      } finally {
        fs.closeSync(f);
      }

      // 开启 31 段 PEQ 并下发极端低频高 Q 参数(验证 double DF-II Transposed 不发散)
      nativeMod.setPeqBand(31, 0, 1000, 0, 4.318);
      nativeMod.setPeqBand(0, 0, 20.0, 12.0, 18.0);
      nativeMod.setPeqBand(1, 1, 60.0, 6.0, 1.0);
      nativeMod.setPeqBand(30, 2, 16000.0, -6.0, 1.0);
      nativeMod.setPeqEnabled(true);
      nativeMod.play();
      await sleep(350);
      const pos1 = nativeMod.getPosition();
      hilog.info(DOMAIN, TAG, 'peq play pos1=%{public}d', pos1);
      expect(pos1).assertLarger(50);

      // 切换倍速 1.5x -> 1.0x 并 seek
      nativeMod.setSpeed(1.5);
      await sleep(250);
      nativeMod.setSpeed(1.0);
      const seekOk = nativeMod.seek(1200);
      expect(seekOk).assertTrue();
      await sleep(350);
      const pos2 = nativeMod.getPosition();
      hilog.info(DOMAIN, TAG, 'after seek pos2=%{public}d', pos2);
      expect(pos2).assertLarger(900);

      nativeMod.setPeqEnabled(false);
      nativeMod.setPeqBand(31, 0, 1000, 0, 4.318);
      nativeMod.stop();
    });

    it('viz_poll_peak_and_rms_non_zero', 0, async () => {
      const p = regFile('test_viz.wav');
      buildWavFile(p, 44100, 2500, 1000, 0.5, false);
      nativeMod.vizSetEnabled(true);
      const f = fs.openSync(p, fs.OpenMode.READ_ONLY);
      try {
        const info = nativeMod.openFd(f.fd);
        expect(info.ok).assertTrue();
      } finally {
        fs.closeSync(f);
      }
      nativeMod.play();
      let gotValid = false;
      let peakVal = 0;
      let rmsVal = -120;
      let bandCount = 0;
      for (let i = 0; i < 30; i++) {
        await sleep(50);
        const snap = nativeMod.vizPoll();
        if (snap.ok && snap.frameId > 0 && snap.peak > 0.05) {
          gotValid = true;
          peakVal = snap.peak;
          rmsVal = snap.rmsDb;
          bandCount = snap.bands.length;
          break;
        }
      }
      hilog.info(DOMAIN, TAG, 'viz ok=%{public}s peak=%{public}f rms=%{public}f bands=%{public}d',
        String(gotValid), peakVal, rmsVal, bandCount);
      expect(gotValid).assertTrue();
      expect(bandCount).assertEqual(48);
      expect(peakVal > 0.1 && peakVal <= 1.05).assertTrue();
      expect(rmsVal > -30 && rmsVal < 0).assertTrue();
      nativeMod.vizSetEnabled(false);
      nativeMod.stop();
    });

    it('crossfade_zero_copy_handoff_e2e', 0, async () => {
      const pA = regFile('test_xf_a.wav');
      const pB = regFile('test_xf_b.wav');
      buildWavFile(pA, 44100, 2000, 440, 0.35, false);
      buildWavFile(pB, 44100, 1800, 880, 0.35, false);

      nativeMod.setCrossfade(true, 800);
      nativeMod.pollEvents(); // 清空历史事件

      const fA = fs.openSync(pA, fs.OpenMode.READ_ONLY);
      try {
        const info = nativeMod.openFd(fA.fd);
        expect(info.ok).assertTrue();
      } finally {
        fs.closeSync(fA);
      }

      const fB = fs.openSync(pB, fs.OpenMode.READ_ONLY);
      let nextOk = false;
      try {
        nextOk = nativeMod.openNextFd(fB.fd);
      } finally {
        fs.closeSync(fB);
      }
      expect(nextOk).assertTrue();

      nativeMod.play();
      let sawGaplessNext = false;
      let sawEnd = false;
      for (let i = 0; i < 65; i++) {
        await sleep(100);
        const evs = nativeMod.pollEvents();
        for (const raw of evs) {
          hilog.info(DOMAIN, TAG, 'xf ev: %{public}s', raw);
          if (raw.indexOf('"gaplessNext"') >= 0) {
            sawGaplessNext = true;
          }
          if (raw.indexOf('"end"') >= 0) {
            sawEnd = true;
          }
        }
        if (sawGaplessNext && sawEnd) {
          break;
        }
      }
      expect(sawGaplessNext).assertTrue();
      expect(sawEnd).assertTrue();
      nativeMod.setCrossfade(false, 0);
      nativeMod.stop();
    });

    it('gapless_lockfree_ring_e2e', 0, async () => {
      const pA = regFile('test_gl_a.wav');
      const pB = regFile('test_gl_b.wav');
      buildWavFile(pA, 44100, 1100, 523, 0.3, false);
      buildWavFile(pB, 44100, 1100, 659, 0.3, false);

      nativeMod.setCrossfade(false, 0);
      nativeMod.pollEvents();

      const fA = fs.openSync(pA, fs.OpenMode.READ_ONLY);
      try {
        expect(nativeMod.openFd(fA.fd).ok).assertTrue();
      } finally {
        fs.closeSync(fA);
      }
      const fB = fs.openSync(pB, fs.OpenMode.READ_ONLY);
      try {
        expect(nativeMod.openNextFd(fB.fd)).assertTrue();
      } finally {
        fs.closeSync(fB);
      }

      nativeMod.play();
      let sawGapless = false;
      let sawEnd = false;
      for (let i = 0; i < 50; i++) {
        await sleep(100);
        const evs = nativeMod.pollEvents();
        for (const raw of evs) {
          if (raw.indexOf('"gaplessNext"') >= 0) {
            sawGapless = true;
          }
          if (raw.indexOf('"end"') >= 0) {
            sawEnd = true;
          }
        }
        if (sawGapless && sawEnd) {
          break;
        }
      }
      expect(sawGapless).assertTrue();
      expect(sawEnd).assertTrue();
      nativeMod.stop();
    });

    it('dsd64_and_dsd256_small_file_cache_playback', 0, async () => {
      const p64 = regFile('test_dsd64.dsf');
      const p256 = regFile('test_dsd256.dsf');
      buildDsfFile(p64, 2822400, 800);
      buildDsfFile(p256, 11289600, 800);

      // DSD64
      const f64 = fs.openSync(p64, fs.OpenMode.READ_ONLY);
      try {
        const i64 = nativeMod.openFd(f64.fd);
        expect(i64.ok).assertTrue();
        expect(i64.codec).assertEqual('dsd');
        expect(i64.sampleRate).assertEqual(88200);
        expect(i64.dsdRate).assertEqual(2822400);
      } finally {
        fs.closeSync(f64);
      }
      nativeMod.stop();

      // DSD256 (11289600Hz 修复实证 + <16MB 64KB 块缓存解码播放)
      const f256 = fs.openSync(p256, fs.OpenMode.READ_ONLY);
      try {
        const i256 = nativeMod.openFd(f256.fd);
        expect(i256.ok).assertTrue();
        expect(i256.codec).assertEqual('dsd');
        expect(i256.sampleRate).assertEqual(88200);
        expect(i256.dsdRate).assertEqual(11289600);
      } finally {
        fs.closeSync(f256);
      }
      nativeMod.play();
      await sleep(250);
      expect(nativeMod.getPosition()).assertLarger(20);
      expect(nativeMod.seek(200)).assertTrue();
      await sleep(150);
      nativeMod.stop();
    });

    it('napi_async_analyze_envelope_hash_fp_concurrent', 0, async () => {
      const p = regFile('test_async_ops.wav');
      buildWavFile(p, 44100, 1500, 440, 0.5, false);
      const f1 = fs.openSync(p, fs.OpenMode.READ_ONLY);
      const f2 = fs.openSync(p, fs.OpenMode.READ_ONLY);
      const f3 = fs.openSync(p, fs.OpenMode.READ_ONLY);
      const f4 = fs.openSync(p, fs.OpenMode.READ_ONLY);
      try {
        const res = await Promise.all([
          nativeMod.analyzeFd(f1.fd),
          nativeMod.envelopeFd(f2.fd, 64),
          nativeMod.hashFd(f3.fd),
          nativeMod.fingerprintFd(f4.fd, false)
        ]);
        const ana = res[0] as NativeAnalyzeResult;
        const env = res[1] as NativeEnvelopeResult;
        const sha = res[2] as string;
        const fp = res[3] as string;

        expect(ana.ok).assertTrue();
        expect(ana.peak > 0.4 && ana.peak < 0.6).assertTrue();
        expect(ana.rmsDb > -15 && ana.rmsDb < -5).assertTrue();
        expect(env.ok).assertTrue();
        expect(env.data.length).assertEqual(64);
        expect(sha.length).assertEqual(64);
        expect(fp.length).assertLarger(8);
      } finally {
        fs.closeSync(f1);
        fs.closeSync(f2);
        fs.closeSync(f3);
        fs.closeSync(f4);
      }
    });

    it('malformed_and_invalid_fd_defense', 0, () => {
      expect(nativeMod.openFd(-1).ok).assertFalse();
      const emptyPath = regFile('empty.wav');
      const fe = fs.openSync(emptyPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        expect(nativeMod.openFd(fe.fd).ok).assertFalse();
      } finally {
        fs.closeSync(fe);
      }
      const badDsf = regFile('bad_rate.dsf');
      buildDsfFile(badDsf, 11353600, 500); // 旧错误拼写 DSD256 采样率应被拒绝
      const fb = fs.openSync(badDsf, fs.OpenMode.READ_ONLY);
      try {
        expect(nativeMod.openFd(fb.fd).ok).assertFalse();
      } finally {
        fs.closeSync(fb);
      }
    });

    it('flac_tag_writer_preserves_unknown_keys_and_last_block', 0, async () => {
      const flacPath = regFile('test_last_vc.flac');
      const tmpPath = regFile('.test_last_vc.tmp.flac');
      const b64 = new util.Base64Helper();
      const rawBytes = b64.decodeSync(MINI_LAST_VC_FLAC_B64);
      const fw = fs.openSync(flacPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(fw.fd, rawBytes.buffer.slice(rawBytes.byteOffset, rawBytes.byteOffset + rawBytes.byteLength));
      } finally {
        fs.closeSync(fw);
      }

      // 写回前校验原 LYRICS 与 ReplayGain
      expect(extractFlacLyrics(rawBytes)).assertEqual('KeepThisLyricLine');

      // 执行 native 原子标签写回(更新 8 个管理键)
      const wr = await nativeMod.writeFlacTags(
        flacPath, tmpPath,
        'UpdatedTitle', 'UpdatedArtist', 'NewAlbum', 'NewAlbumArtist',
        'Jazz', '2026', '3', '1'
      );
      hilog.info(DOMAIN, TAG, 'writeFlacTags ok=%{public}s msg=%{public}s', String(wr.ok), wr.msg);
      expect(wr.ok).assertTrue();

      // 写后读回字节:校验管理键已更新 + 未知键(REPLAYGAIN_TRACK_GAIN / LYRICS)完好保留
      const st = fs.statSync(flacPath);
      const fr = fs.openSync(flacPath, fs.OpenMode.READ_ONLY);
      try {
        const ab = new ArrayBuffer(st.size);
        fs.readSync(fr.fd, ab, { offset: 0, length: st.size });
        const afterBytes = new Uint8Array(ab);
        const readAt: ReadAt = (off: number, len: number): Uint8Array => {
          if (off >= afterBytes.length) {
            return new Uint8Array(0);
          }
          return afterBytes.subarray(off, Math.min(afterBytes.length, off + len));
        };
        const meta = parseAudioMeta('test_last_vc.flac', st.size, readAt, readAt);
        expect(meta.ok).assertTrue();
        expect(meta.title).assertEqual('UpdatedTitle');
        expect(meta.artist).assertEqual('UpdatedArtist');
        expect(meta.album).assertEqual('NewAlbum');
        expect(meta.albumArtist).assertEqual('NewAlbumArtist');
        expect(meta.genre).assertEqual('Jazz');
        expect(meta.year).assertEqual(2026);
        expect(meta.trackNo).assertEqual(3);
        expect(meta.discNo).assertEqual(1);
        expect(Math.abs(meta.rgTrackGain - (-6.5)) < 0.05).assertTrue();
        expect(extractFlacLyrics(afterBytes)).assertEqual('KeepThisLyricLine');

        // 写后交由 native dr_flac 实解码打开确认音频帧完好
        const info = nativeMod.openFd(fr.fd);
        expect(info.ok).assertTrue();
        expect(info.codec).assertEqual('flac');
        expect(info.sampleRate).assertEqual(44100);
        expect(info.channels).assertEqual(1);
        expect(info.bitDepth).assertEqual(16);
      } finally {
        fs.closeSync(fr);
        nativeMod.stop();
      }
    });
  });
}

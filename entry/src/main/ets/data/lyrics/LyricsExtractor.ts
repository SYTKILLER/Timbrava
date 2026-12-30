// 内嵌歌词提取:ID3v2 USLT / MP4 ©lyr / FLAC VorbisComment LYRICS。输入文件头部字节。
import { ascii, matchTag, u32be, utf16Decode, utf8Decode } from '../tag/Bytes';

function synchsafe32(b: Uint8Array, o: number): number {
  return ((b[o] & 0x7f) << 21) | ((b[o + 1] & 0x7f) << 14) | ((b[o + 2] & 0x7f) << 7) | (b[o + 3] & 0x7f);
}

function undoUnsync(src: Uint8Array): Uint8Array {
  const out: number[] = [];
  for (let i = 0; i < src.length; i++) {
    out.push(src[i]);
    if (src[i] === 0xFF && i + 1 < src.length && src[i + 1] === 0x00) {
      i++;
    }
  }
  return new Uint8Array(out);
}

// ID3v2 USLT:enc(1) + lang(3) + descriptor(\0 或 \0\0) + 文本
function extractUslt(id3Body: Uint8Array, verMajor: number): string {
  let p = 0;
  while (p + 10 <= id3Body.length) {
    if (id3Body[p] === 0) {
      break;
    }
    const fid = ascii(id3Body, p, 4);
    const size = verMajor === 4 ? synchsafe32(id3Body, p + 4) : u32be(id3Body, p + 4);
    const frameFlags = (id3Body[p + 8] << 8) | id3Body[p + 9];
    if (size <= 0 || p + 10 + size > id3Body.length) {
      break;
    }
    // 仅按 USLT 二进制布局解码(SYLT 布局不同,不可混解)
    if (fid === 'USLT') {
      let content = id3Body.subarray(p + 10, p + 10 + size);
      if (verMajor === 4) {
        if ((frameFlags & 0x0002) !== 0) {
          content = undoUnsync(content);
        }
        if ((frameFlags & 0x0001) !== 0 && content.length > 4) {
          content = content.subarray(4); // data length indicator
        }
      }
      if (content.length > 6) {
        const enc = content[0];
        let q = 4; // enc + lang
        if (enc === 1 || enc === 2) {
          while (q + 1 < content.length && !(content[q] === 0 && content[q + 1] === 0)) {
            q += 2;
          }
          q += 2;
        } else {
          while (q < content.length && content[q] !== 0) {
            q++;
          }
          q += 1;
        }
        const body = content.subarray(Math.min(q, content.length));
        let text = '';
        if (enc === 1) {
          text = utf16Decode(body, false);
        } else if (enc === 2) {
          text = utf16Decode(body, true);
        } else if (enc === 3) {
          text = utf8Decode(body);
        } else {
          text = latinToUtf(body);
        }
        text = text.replace(/\0/g, '').trim();
        if (text.length > 0) {
          return text;
        }
      }
    }
    p += 10 + size;
  }
  return '';
}

function latinToUtf(b: Uint8Array): string {
  let s = '';
  for (let i = 0; i < b.length; i++) {
    s += String.fromCharCode(b[i]);
  }
  return s;
}

export function extractId3Lyrics(bytes: Uint8Array): string {
  try {
    if (bytes.length < 10 || !matchTag(bytes, 0, 'ID3')) {
      return '';
    }
    const verMajor = bytes[3];
    if (verMajor !== 3 && verMajor !== 4) {
      return '';
    }
    const flags = bytes[5];
    const tagSize = synchsafe32(bytes, 6);
    const limit = Math.min(10 + tagSize, bytes.length);
    let body = bytes.subarray(10, limit);
    // ID3v2.3 才做 tag 级全局 unsync;v2.4 unsync 在帧级
    if ((flags & 0x80) !== 0 && verMajor <= 3) {
      body = undoUnsync(body);
    }
    // 跳过 Extended Header(flags bit 6)
    if ((flags & 0x40) !== 0 && body.length >= 4) {
      const extSkip = verMajor === 4 ? synchsafe32(body, 0) : u32be(body, 0) + 4;
      if (extSkip >= 4 && extSkip < body.length) {
        body = body.subarray(extSkip);
      }
    }
    return extractUslt(body, verMajor);
  } catch (e) {
    return '';
  }
}

export function extractFlacLyrics(bytes: Uint8Array): string {
  try {
    if (bytes.length < 8 || !matchTag(bytes, 0, 'fLaC')) {
      return '';
    }
    let p = 4;
    for (let guard = 0; guard < 64; guard++) {
      if (p + 4 > bytes.length) {
        break;
      }
      const last = (bytes[p] & 0x80) !== 0;
      const type = bytes[p] & 0x7f;
      const len = (bytes[p + 1] << 16) | (bytes[p + 2] << 8) | bytes[p + 3];
      if (type === 4 && len > 8 && p + 4 + len <= bytes.length) {
        const body = bytes.subarray(p + 4, p + 4 + len);
        let q = u32le(body, 0) + 4;
        if (q + 4 > body.length) {
          return '';
        }
        const count = Math.min(u32le(body, q), 512);
        q += 4;
        for (let i = 0; i < count && q + 4 <= body.length; i++) {
          const l = u32le(body, q);
          q += 4;
          if (l < 0 || q + l > body.length) {
            break;
          }
          const line = utf8Decode(body.subarray(q, q + l));
          q += l;
          const eq = line.indexOf('=');
          if (eq > 0) {
            const key = line.substring(0, eq).toUpperCase();
            const val = line.substring(eq + 1);
            if (key === 'LYRICS' || key === 'LYRIC' || key === 'UNSYNCEDLYRICS') {
              return val.trim();
            }
          }
        }
        return '';
      }
      p += 4 + len;
      if (last) {
        break;
      }
    }
    return '';
  } catch (e) {
    return '';
  }
}

function u32le(b: Uint8Array, o: number): number {
  return ((b[o + 3] << 24) | (b[o + 2] << 16) | (b[o + 1] << 8) | b[o]) >>> 0;
}

// 在容器区间 [start, end) 内沿 MP4 atom 边界查找指定 4 字节 box
function findMp4Box(bytes: Uint8Array, start: number, end: number, tagBytes: number[]): [number, number] | null {
  let p = start;
  while (p + 8 <= end) {
    let sz = u32be(bytes, p);
    let hdr = 8;
    if (sz === 1) {
      if (p + 16 > end) {
        break;
      }
      const hi = u32be(bytes, p + 8);
      const lo = u32be(bytes, p + 12);
      if (hi > 0) {
        break; // 超过头部缓冲窗口
      }
      sz = lo;
      hdr = 16;
    } else if (sz === 0) {
      sz = end - p;
    }
    if (sz < hdr || p + sz > end) {
      break;
    }
    if (bytes[p + 4] === tagBytes[0] && bytes[p + 5] === tagBytes[1] &&
      bytes[p + 6] === tagBytes[2] && bytes[p + 7] === tagBytes[3]) {
      return [p + hdr, p + sz];
    }
    p += sz;
  }
  return null;
}

export function extractMp4Lyrics(bytes: Uint8Array): string {
  try {
    // 严格校验 ftyp 魔数,禁止对 WAV/OGG/APE/DSD 等非 MP4 文件盲扫误匹配
    if (bytes.length < 16 || !matchTag(bytes, 4, 'ftyp')) {
      return '';
    }
    const moov = findMp4Box(bytes, 0, bytes.length, [0x6D, 0x6F, 0x6F, 0x76]);
    if (moov === null) {
      return '';
    }
    const udta = findMp4Box(bytes, moov[0], moov[1], [0x75, 0x64, 0x74, 0x61]);
    if (udta === null) {
      return '';
    }
    const meta = findMp4Box(bytes, udta[0], udta[1], [0x6D, 0x65, 0x74, 0x61]);
    if (meta === null || meta[0] + 4 > meta[1]) {
      return '';
    }
    // meta 为 FullBox(4B version/flags)
    const ilst = findMp4Box(bytes, meta[0] + 4, meta[1], [0x69, 0x6C, 0x73, 0x74]);
    if (ilst === null) {
      return '';
    }
    const lyr = findMp4Box(bytes, ilst[0], ilst[1], [0xA9, 0x6C, 0x79, 0x72]);
    if (lyr === null) {
      return '';
    }
    // data 子 box: size(4) + 'data'(4) + type(4) + locale(4) + payload
    const dataBox = findMp4Box(bytes, lyr[0], lyr[1], [0x64, 0x61, 0x74, 0x61]);
    if (dataBox === null || dataBox[0] + 8 > dataBox[1]) {
      return '';
    }
    const dataType = u32be(bytes, dataBox[0]);
    const payload = bytes.subarray(dataBox[0] + 8, dataBox[1]); // 跳过 type(4)+locale(4),不再截断末尾 4B
    if (payload.length === 0) {
      return '';
    }
    let text = '';
    if (dataType === 2) {
      text = utf16Decode(payload, true);
    } else {
      text = utf8Decode(payload);
    }
    return text.replace(/\0/g, '').trim();
  } catch (e) {
    return '';
  }
}

// 统一入口:按魔数分发
export function extractLyricsFromHead(bytes: Uint8Array): string {
  if (bytes.length >= 3 && matchTag(bytes, 0, 'ID3')) {
    const id3 = extractId3Lyrics(bytes);
    if (id3.length > 0) {
      return id3;
    }
  }
  if (bytes.length >= 4 && matchTag(bytes, 0, 'fLaC')) {
    return extractFlacLyrics(bytes);
  }
  if (bytes.length >= 12 && matchTag(bytes, 4, 'ftyp')) {
    return extractMp4Lyrics(bytes);
  }
  return '';
}

import { describe, it, expect } from '@ohos/hypium';
import { buildM3U, M3UEntry, parseM3U } from '../main/ets/data/m3u/M3U';
import { parseCue } from '../main/ets/data/cue/CueParser';
import { findActiveLineIndex, parseLrc } from '../main/ets/data/lyrics/LyricsParser';
import { extractId3Lyrics, extractMp4Lyrics } from '../main/ets/data/lyrics/LyricsExtractor';
import { isAudioExt, parseAudioMeta, probeCodec } from '../main/ets/data/tag/MetaParse';

function asciiBytes(s: string): number[] {
  const out: number[] = [];
  for (let i = 0; i < s.length; i++) {
    out.push(s.charCodeAt(i) & 0xFF);
  }
  return out;
}

function u32beBytes(v: number): number[] {
  return [(v >>> 24) & 0xFF, (v >>> 16) & 0xFF, (v >>> 8) & 0xFF, v & 0xFF];
}

function synchsafeBytes(v: number): number[] {
  return [(v >>> 21) & 0x7F, (v >>> 14) & 0x7F, (v >>> 7) & 0x7F, v & 0x7F];
}

function buildMp4Atom(fourcc: string, payload: number[]): number[] {
  return u32beBytes(8 + payload.length).concat(asciiBytes(fourcc), payload);
}

export default function localUnitTest() {
  describe('TimbravaCoreParsers', () => {
    it('m3u_roundtrip_and_crlf_sanitization', 0, () => {
      const e = new M3UEntry();
      e.path = '/music/test\r\n_clean.flac';
      e.artist = 'Artist\nInjected';
      e.title = 'Song\rTitle';
      e.durationMs = 215400;
      const text = buildM3U('My\r\nPlaylist', [e]);
      expect(text.indexOf('#PLAYLIST:My Playlist')).assertLarger(-1);
      const parsed = parseM3U('\uFEFF' + text);
      expect(parsed.length).assertEqual(1);
      expect(parsed[0].artist).assertEqual('Artist Injected');
      expect(parsed[0].title).assertEqual('Song Title');
      expect(parsed[0].path).assertEqual('/music/test_clean.flac');
      expect(parsed[0].durationMs).assertEqual(215000);
    });

    it('cue_parse_tracks_and_pregap', 0, () => {
      const cue = [
        'PERFORMER "Album Artist"',
        'TITLE "Live Concert"',
        'FILE "concert.flac" WAVE',
        '  TRACK 01 AUDIO',
        '    TITLE "Opening"',
        '    PERFORMER "Band A"',
        '    INDEX 00 00:00:00',
        '    INDEX 01 00:02:00',
        '  TRACK 02 AUDIO',
        '    TITLE "Finale"',
        '    INDEX 01 03:30:00'
      ].join('\r\n');
      const sheet = parseCue(cue);
      expect(sheet.valid()).assertTrue();
      expect(sheet.audioFile).assertEqual('concert.flac');
      expect(sheet.albumTitle).assertEqual('Live Concert');
      expect(sheet.tracks.length).assertEqual(2);
      expect(sheet.tracks[0].startMs).assertEqual(2000);
      expect(sheet.tracks[0].pregapMs).assertEqual(2000);
      expect(sheet.tracks[0].endMs).assertEqual(210000);
      expect(sheet.tracks[1].startMs).assertEqual(210000);
      expect(sheet.tracks[1].endMs).assertEqual(-1);
    });

    it('lrc_parse_offset_and_word_level', 0, () => {
      const lrc = [
        '\uFEFF[offset:500]',
        '[00:01.00]<00:01.00>Hello <00:01.50>world',
        '[00:05.00]Second line'
      ].join('\n');
      const parsed = parseLrc(lrc);
      expect(parsed.offsetMs).assertEqual(500);
      expect(parsed.isWordLevel).assertTrue();
      expect(parsed.lines.length).assertEqual(2);
      expect(parsed.lines[0].words !== null).assertTrue();
      expect((parsed.lines[0].words as Array<Object>).length).assertEqual(2);
      expect(findActiveLineIndex(parsed, 1200)).assertEqual(0);
      expect(findActiveLineIndex(parsed, 5200)).assertEqual(1);
    });

    it('lyrics_extractor_id3v24_synchsafe_uslt', 0, () => {
      // 构造最小 ID3v2.4 + USLT (UTF-8, eng, empty desc, body)
      const body = asciiBytes('Line 1\nLine 2');
      const framePayload = [3, 0x65, 0x6E, 0x67, 0].concat(body);
      const frame = asciiBytes('USLT').concat(synchsafeBytes(framePayload.length), [0, 0], framePayload);
      const header = asciiBytes('ID3').concat([4, 0, 0], synchsafeBytes(frame.length));
      const extracted = extractId3Lyrics(new Uint8Array(header.concat(frame)));
      expect(extracted).assertEqual('Line 1\nLine 2');
    });

    it('lyrics_extractor_mp4_atom_tree', 0, () => {
      // 构造最小 MP4: ftyp + moov -> udta -> meta(fullbox 4B) -> ilst -> ©lyr -> data(type=1, locale=0)
      const ftyp = buildMp4Atom('ftyp', asciiBytes('M4A ').concat(u32beBytes(0)));
      const lyricBytes = asciiBytes('MP4 Lyric Body');
      const dataAtom = buildMp4Atom('data', [0, 0, 0, 1, 0, 0, 0, 0].concat(lyricBytes));
      const lyrAtom = u32beBytes(8 + dataAtom.length).concat([0xA9, 0x6C, 0x79, 0x72], dataAtom);
      const ilst = buildMp4Atom('ilst', lyrAtom);
      const meta = buildMp4Atom('meta', [0, 0, 0, 0].concat(ilst));
      const udta = buildMp4Atom('udta', meta);
      const moov = buildMp4Atom('moov', udta);
      const extracted = extractMp4Lyrics(new Uint8Array(ftyp.concat(moov)));
      expect(extracted).assertEqual('MP4 Lyric Body');
    });

    it('meta_parse_wav_header_and_codec_probe', 0, () => {
      expect(isAudioExt('track.flac')).assertTrue();
      expect(isAudioExt('cover.jpg')).assertFalse();
      expect(probeCodec(new Uint8Array(asciiBytes('fLaC')), 'bin')).assertEqual('flac');
      expect(probeCodec(new Uint8Array(asciiBytes('DSD ')), 'dsf')).assertEqual('dsd');
      // 构造最小 44B PCM WAV (44100Hz, 2ch, 16bit, 1s data = 176400B)
      const wav = new Uint8Array(44);
      const dv = new DataView(wav.buffer);
      wav.set(asciiBytes('RIFF'), 0);
      dv.setUint32(4, 36 + 176400, true);
      wav.set(asciiBytes('WAVEfmt '), 8);
      dv.setUint32(16, 16, true);
      dv.setUint16(20, 1, true);
      dv.setUint16(22, 2, true);
      dv.setUint32(24, 44100, true);
      dv.setUint32(28, 176400, true);
      dv.setUint16(32, 4, true);
      dv.setUint16(34, 16, true);
      wav.set(asciiBytes('data'), 36);
      dv.setUint32(40, 176400, true);
      const readWav = (off: number, len: number): Uint8Array => {
        if (off >= wav.length) {
          return new Uint8Array(0);
        }
        return wav.subarray(off, Math.min(wav.length, off + len));
      };
      const meta = parseAudioMeta('demo.wav', 44 + 176400, readWav, readWav);
      expect(meta.codec).assertEqual('wav');
      expect(meta.sampleRate).assertEqual(44100);
      expect(meta.channels).assertEqual(2);
      expect(meta.bitDepth).assertEqual(16);
      expect(meta.durationMs).assertEqual(1000);
    });
  });
}

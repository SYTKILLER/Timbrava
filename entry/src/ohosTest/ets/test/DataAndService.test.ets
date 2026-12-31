import { describe, beforeAll, afterAll, it, expect } from '@ohos/hypium';
import { abilityDelegatorRegistry } from '@kit.TestKit';
import { common } from '@kit.AbilityKit';
import { Db } from '../../../main/ets/data/Db';
import { PlaylistRepo } from '../../../main/ets/data/PlaylistRepo';
import { LibraryStore } from '../../../main/ets/data/LibraryStore';
import { Song } from '../../../main/ets/data/Model';
import { QueueService } from '../../../main/ets/service/QueueService';
import { SettingsService } from '../../../main/ets/service/SettingsService';
import { L } from '../../../main/ets/common/Lang';

function makeTestSong(path: string, title: string, album: string, artist: string): Song {
  const s = new Song();
  s.path = path;
  s.title = title;
  s.album = album;
  s.albumArtist = artist;
  s.artist = artist;
  s.durationMs = 180000;
  s.sampleRate = 44100;
  s.bitDepth = 16;
  s.channels = 2;
  s.codec = 'flac';
  s.fileSize = 102400;
  s.mtime = Date.now();
  return s;
}

export default function dataAndServiceTest() {
  let ctx: common.Context | null = null;
  const createdSongIds: number[] = [];
  const createdPlaylistIds: number[] = [];

  describe('DataAndServiceEmulatorSuite', () => {
    beforeAll(async () => {
      const delegator = abilityDelegatorRegistry.getAbilityDelegator();
      await delegator.startAbility({
        bundleName: 'com.march.timbrava',
        abilityName: 'EntryAbility'
      });
      // 等待 EntryAbility.onCreate + PlayerController.init 完成
      for (let i = 0; i < 30; i++) {
        const uiCtx = AppStorage.get<common.UIAbilityContext>('uiAbilityContext') ?? null;
        if (uiCtx !== null && Db.get().ready()) {
          ctx = uiCtx;
          break;
        }
        await new Promise<void>((r: () => void): void => {
          setTimeout(r, 150);
        });
      }
      if (ctx === null) {
        const top = await delegator.getCurrentTopAbility();
        ctx = top.context;
        await Db.get().init(ctx);
      }
      await PlaylistRepo.get().init(ctx);
      await SettingsService.get().load(true);
    });

    afterAll(async () => {
      for (const plId of createdPlaylistIds) {
        try {
          await PlaylistRepo.get().deletePlaylist(plId);
        } catch (e) {
        }
      }
      for (const sid of createdSongIds) {
        try {
          await Db.get().removeSongCompletely(sid);
        } catch (e) {
        }
      }
      await LibraryStore.get().reload();
    });

    it('db_prefix_boundary_and_playlist_guards', 0, async () => {
      const tag = `__ohos_test_${Date.now()}`;
      const pA = `/${tag}/dir/song_a.flac`;
      const pB = `/${tag}/dir2/song_b.flac`;
      const pC = `/${tag}/dir/song_c.flac`;

      const idA = await Db.get().upsertSong(makeTestSong(pA, 'A', 'Alb1', 'Art1'), true);
      const idB = await Db.get().upsertSong(makeTestSong(pB, 'B', 'Alb2', 'Art1'), true);
      const idC = await Db.get().upsertSong(makeTestSong(pC, 'C', 'Alb1', 'Art1'), true);
      createdSongIds.push(idA, idB, idC);
      expect(idA).assertLarger(0);
      expect(idB).assertLarger(0);
      expect(idC).assertLarger(0);

      // 目录前缀边界测试: '/.../dir' 绝不可匹配兄弟目录 '/.../dir2'
      const matched = await Db.get().getSongsByPathPrefix(`/${tag}/dir`);
      expect(matched.indexOf(pA) >= 0).assertTrue();
      expect(matched.indexOf(pC) >= 0).assertTrue();
      expect(matched.indexOf(pB) >= 0).assertFalse();

      // 非法 playlistId <= 0 拦截
      await PlaylistRepo.get().addSongs(0, [idA]);
      await PlaylistRepo.get().addSongs(-5, [idA]);

      // 歌单创建 + 添加 3 首 + 两段位次删除首曲(不触发 UNIQUE 冲突)
      const plId = await PlaylistRepo.get().createPlaylist(`TestPl_${tag}`);
      expect(plId).assertLarger(0);
      createdPlaylistIds.push(plId);
      await PlaylistRepo.get().addSongs(plId, [idA, idB, idC]);
      let songs = await PlaylistRepo.get().getPlaylistSongs(plId);
      expect(songs.length).assertEqual(3);
      await PlaylistRepo.get().removeSongAt(plId, 0);
      songs = await PlaylistRepo.get().getPlaylistSongs(plId);
      expect(songs.length).assertEqual(2);
      expect(songs[0].id).assertEqual(idB);
      expect(songs[1].id).assertEqual(idC);
    });

    it('queue_original_list_pos_and_boundary_shuffle', 0, async () => {
      const tag = `__ohos_q_${Date.now()}`;
      const s1 = makeTestSong(`/${tag}/1.flac`, 'Q1', 'AlbumX', 'ArtistX');
      const s2 = makeTestSong(`/${tag}/2.flac`, 'Q2', 'AlbumX', 'ArtistX');
      const s3 = makeTestSong(`/${tag}/3.flac`, 'Q3', 'AlbumY', 'ArtistY');
      const s4 = makeTestSong(`/${tag}/4.flac`, 'Q4', 'AlbumY', 'ArtistY');
      s1.id = await Db.get().upsertSong(s1, true);
      s2.id = await Db.get().upsertSong(s2, true);
      s3.id = await Db.get().upsertSong(s3, true);
      s4.id = await Db.get().upsertSong(s4, true);
      createdSongIds.push(s1.id, s2.id, s3.id, s4.id);
      await LibraryStore.get().reload();

      const q = QueueService.get();
      const origOrder = [s1.id, s2.id, s3.id, s4.id];
      q.setQueueNow([s1, s2, s3, s4], 0, 'TestQueue');
      q.toggleShuffle();
      expect(q.shuffled).assertTrue();
      const idxOfS1 = q.list.indexOf(s1.id);
      expect(idxOfS1 >= 0).assertTrue();
      q.jumpTo(idxOfS1);
      q.persistNow(12345);
      // 等待异步 DB 落盘
      await new Promise<void>((r: () => void): void => {
        setTimeout(r, 250);
      });

      // 重新 restore 校验原序与位置
      q.list = [];
      q.originalList = [];
      q.restoredPosMs = 0;
      const ok = await q.restore();
      expect(ok).assertTrue();
      expect(q.shuffled).assertTrue();
      expect(q.restoredPosMs).assertEqual(12345);
      expect(q.originalList.length).assertEqual(4);
      expect(q.originalList[0]).assertEqual(origOrder[0]);
      expect(q.originalList[3]).assertEqual(origOrder[3]);

      // 随机模式 + album 边界过滤:从 s1(AlbumX) 自动推进只能选到 s2(AlbumX)
      q.setBoundary('album');
      q.jumpTo(q.list.indexOf(s1.id));
      for (let k = 0; k < 10; k++) {
        const nextIdx = q.nextIndex(true);
        expect(nextIdx >= 0).assertTrue();
        expect(q.list[nextIdx]).assertEqual(s2.id);
      }
      q.setBoundary('none');
      q.clear();
    });

    it('db_waveform_subarray_slice_integrity', 0, async () => {
      const songId = 999888777;
      const backing = new Float32Array([0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8]);
      // 仅传入偏移 2、长度 4 的子视图 [0.3, 0.4, 0.5, 0.6]
      const view = backing.subarray(2, 6);
      await Db.get().putWaveform(songId, 4, view);
      const got = await Db.get().getWaveform(songId, 4);
      expect(got !== null).assertTrue();
      if (got !== null) {
        expect(got.length).assertEqual(4);
        expect(Math.abs(got[0] - 0.3) < 0.001).assertTrue();
        expect(Math.abs(got[3] - 0.6) < 0.001).assertTrue();
      }
    });

    it('settings_force_reload_after_db_update', 0, async () => {
      const svc = SettingsService.get();
      const orig = svc.crossfadeMs;
      const target = orig === 4500 ? 5500 : 4500;
      await Db.get().setSetting('crossfadeMs', String(target));
      // 非强制 load 不覆盖内存
      await svc.load(false);
      expect(svc.crossfadeMs).assertEqual(orig);
      // 强制 load(true) 立即刷新内存与 AppStorage token
      await svc.load(true);
      expect(svc.crossfadeMs).assertEqual(target);
      // 还原
      await Db.get().setSetting('crossfadeMs', String(orig));
      await svc.load(true);
    });

    it('lang_single_pass_no_secondary_injection', 0, async () => {
      const delegator = abilityDelegatorRegistry.getAbilityDelegator();
      await delegator.startAbility({
        bundleName: 'com.march.timbrava',
        abilityName: 'EntryAbility'
      });
      await new Promise<void>((r: () => void): void => {
        setTimeout(r, 800);
      });
      const formatted = L($r('app.string.dup_group'), '100%d Track', 7);
      expect(formatted.indexOf('100%d Track') >= 0).assertTrue();
      expect(formatted.indexOf('7') >= 0).assertTrue();
      // 校验 EntryAbility 已正常挂载断点与前台标志
      const bp = AppStorage.get<string>('bp') ?? '';
      expect(bp.length > 0).assertTrue();
      expect(AppStorage.get<boolean>('appForeground')).assertTrue();
    });
  });
}

// 服务卡片扩展(M5):formId 持久化到 RDB(串行化读写防并发丢 id,跨进程共享给 UIAbility 侧推送)。
import { FormExtensionAbility, formBindingData, formInfo, formProvider } from '@kit.FormKit';
import { Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Db } from '../data/Db';

const TAG = '[Timbrava][FormAbility]';
const DOMAIN = 0x0001;
const KEY_FORM_IDS = 'cardFormIds';

export default class EntryFormAbility extends FormExtensionAbility {
  private static opChain: Promise<void> = Promise.resolve();

  private serialize(task: () => Promise<void>): void {
    EntryFormAbility.opChain = EntryFormAbility.opChain
      .then(task)
      .catch((e: Error): void => {
        hilog.warn(DOMAIN, TAG, 'form op fail %{public}s', e.message);
      });
  }

  private async loadIds(): Promise<string[]> {
    await Db.get().init(this.context);
    const raw = await Db.get().getSetting(KEY_FORM_IDS, '');
    return raw.length > 0 ? raw.split(',').filter((s: string): boolean => s.length > 0) : [];
  }

  private async saveIds(ids: string[]): Promise<void> {
    await Db.get().setSetting(KEY_FORM_IDS, ids.join(','));
  }

  onAddForm(want: Want): formBindingData.FormBindingData {
    const formId = want.parameters?.[formInfo.FormParam.IDENTITY_KEY] as string;
    if (typeof formId === 'string' && formId.length > 0) {
      this.serialize(async (): Promise<void> => {
        const ids = await this.loadIds();
        if (ids.indexOf(formId) < 0) {
          ids.push(formId);
          await this.saveIds(ids);
          hilog.info(DOMAIN, TAG, 'card added %{public}s total=%{public}d', formId, ids.length);
        }
      });
    }
    const data: Record<string, Object> = {
      'title': '', 'artist': '', 'playing': false, 'hasSong': false
    };
    return formBindingData.createFormBindingData(data);
  }

  onRemoveForm(formId: string): void {
    if (formId.length === 0) {
      return;
    }
    this.serialize(async (): Promise<void> => {
      const ids = await this.loadIds();
      const idx = ids.indexOf(formId);
      if (idx >= 0) {
        ids.splice(idx, 1);
        await this.saveIds(ids);
        hilog.info(DOMAIN, TAG, 'card removed %{public}s total=%{public}d', formId, ids.length);
      }
    });
  }

  onCastToNormalForm(formId: string): void {
    hilog.info(DOMAIN, TAG, 'cast to normal %{public}s', formId);
  }

  onUpdateForm(formId: string): void {
    // 系统定点/定时刷新:从库读最近队列当前曲刷新卡片展示(不依赖主进程在线)
    this.serialize(async (): Promise<void> => {
      const ids = await this.loadIds();
      if (formId.length > 0 && ids.indexOf(formId) < 0) {
        ids.push(formId);
        await this.saveIds(ids);
      }
      const snap = await Db.get().loadLastQueue();
      if (snap !== null && snap.songIds.length > 0) {
        const idx = Math.max(0, Math.min(snap.songIds.length - 1, snap.activeIndex));
        const rows = await Db.get().querySongs('id = ?', [snap.songIds[idx]], '', 1, 0);
        if (rows.length > 0) {
          const data: Record<string, Object> = {
            'title': rows[0].displayTitle(),
            'artist': rows[0].displayArtist(),
            'playing': false,
            'hasSong': true
          };
          await formProvider.updateForm(formId, formBindingData.createFormBindingData(data));
        }
      }
    });
  }

  onFormEvent(formId: string, message: string): void {
    hilog.debug(DOMAIN, TAG, 'onFormEvent %{public}s %{public}s', formId, message);
  }

  onAcquireFormState?(want: Want): formInfo.FormState {
    return formInfo.FormState.UNKNOWN;
  }
}

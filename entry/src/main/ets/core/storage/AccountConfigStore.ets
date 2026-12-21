import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { ZoteroLibraryIdentity } from '../model/ZoteroModels';

export interface AccountConfig extends ZoteroLibraryIdentity {
  username: string;
  isTestLibraryOnly: boolean;
  approvedTestLibraryKey?: string;
}

const STORE_NAME: string = 'zoteropad_account';
const CONFIG_KEY: string = 'account';

export function libraryKey(library: ZoteroLibraryIdentity): string {
  if ((library.libraryType !== 'users' && library.libraryType !== 'groups') ||
    typeof library.libraryId !== 'string' || !/^[1-9][0-9]*$/.test(library.libraryId)) {
    throw new Error('Invalid library identity');
  }
  return library.libraryType + ':' + library.libraryId;
}

function validateConfig(config: AccountConfig): void {
  if (!config || typeof config.username !== 'string' || typeof config.isTestLibraryOnly !== 'boolean' ||
    (config.approvedTestLibraryKey !== undefined && typeof config.approvedTestLibraryKey !== 'string')) {
    throw new Error('Invalid account configuration');
  }
  libraryKey(config);
}

export class AccountConfigStore {
  static async save(context: common.Context, config: AccountConfig): Promise<void> {
    validateConfig(config);
    // Persist only non-secret account fields. Never infer approval from the selected library.
    const fields: AccountConfig = {
      libraryType: config.libraryType,
      libraryId: config.libraryId,
      username: config.username,
      isTestLibraryOnly: config.isTestLibraryOnly,
      approvedTestLibraryKey: config.approvedTestLibraryKey
    };
    const store: preferences.Preferences = await preferences.getPreferences(context, STORE_NAME);
    await store.put(CONFIG_KEY, JSON.stringify(fields));
    await store.flush();
  }

  static async load(context: common.Context): Promise<AccountConfig | undefined> {
    const store: preferences.Preferences = await preferences.getPreferences(context, STORE_NAME);
    const value: preferences.ValueType = await store.get(CONFIG_KEY, '');
    if (typeof value !== 'string' || value.length === 0) {
      return undefined;
    }
    const fields: AccountConfig = JSON.parse(value) as AccountConfig;
    validateConfig(fields);
    return fields;
  }

  static async clear(context: common.Context): Promise<void> {
    const store: preferences.Preferences = await preferences.getPreferences(context, STORE_NAME);
    await store.delete(CONFIG_KEY);
    await store.flush();
  }
}

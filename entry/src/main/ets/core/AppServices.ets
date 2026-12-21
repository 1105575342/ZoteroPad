import { common } from '@kit.AbilityKit';
import { LibraryRepository } from '../features/library/LibraryRepository';
import { SyncRunSummary } from './model/SyncContracts';
import { ZoteroLibraryIdentity } from './model/ZoteroModels';
import { ZoteroApiClient, ZoteroReadApi } from './network/ZoteroApiClient';
import { AccountConfig, AccountConfigStore, libraryKey } from './storage/AccountConfigStore';
import { CredentialStore } from './storage/CredentialStore';
import { RdbHelper } from './storage/RdbHelper';
import { SyncEngine } from './sync/SyncEngine';

const OAUTH_APP_CONFIG_ALIAS: string = 'zotero_oauth_app_config';

export interface OAuthAppConfig {
  clientKey: string;
  clientSecret: string;
}

export interface OAuthLoginParams {
  writeAccess: boolean;
}

function appConfig(key?: string, secret?: string): OAuthAppConfig | undefined {
  if (typeof key !== 'string' || typeof secret !== 'string') {
    return undefined;
  }
  const clientKey: string = key.trim();
  const clientSecret: string = secret.trim();
  if (!clientKey || !clientSecret || clientKey.startsWith('YOUR_ZOTERO_') ||
    clientSecret.startsWith('YOUR_ZOTERO_')) {
    return undefined;
  }
  return { clientKey: clientKey, clientSecret: clientSecret };
}

export function apiKeyAlias(library: ZoteroLibraryIdentity): string {
  return 'zotero_api_key_' + libraryKey(library).replace(':', '_');
}

export function isWriteAllowed(account: AccountConfig): boolean {
  const key: string = libraryKey(account);
  return account.isTestLibraryOnly === false ||
    (account.isTestLibraryOnly === true && account.approvedTestLibraryKey === key);
}

export function assertWriteAllowed(account: AccountConfig): void {
  if (!isWriteAllowed(account)) {
    throw new Error('当前文献库仅允许拉取，已禁止写入和双向同步。');
  }
}

export class AccountStore {
  private readonly context: common.Context;
  private busy: boolean = false;

  constructor(context: common.Context) {
    this.context = context;
  }

  get inProgress(): boolean {
    return this.busy;
  }

  async runExclusive<T>(operation: () => Promise<T>): Promise<T> {
    if (this.busy) {
      throw new Error('Sync or account change already in progress');
    }
    this.busy = true;
    try {
      return await operation();
    } finally {
      this.busy = false;
    }
  }

  load(): Promise<AccountConfig | undefined> {
    return AccountConfigStore.load(this.context);
  }

  save(config: AccountConfig, apiKey: string): Promise<void> {
    return this.runExclusive<void>(async (): Promise<void> => {
      if (!apiKey) {
        throw new Error('Missing credential');
      }
      // Snapshot the identity and approval together before the first asynchronous operation.
      const account: AccountConfig = {
        libraryType: config.libraryType, libraryId: config.libraryId, username: config.username,
        isTestLibraryOnly: config.isTestLibraryOnly, approvedTestLibraryKey: config.approvedTestLibraryKey
      };
      const alias: string = apiKeyAlias(account);
      const previous: string | undefined = await CredentialStore.readSecret(alias);
      await CredentialStore.saveSecret(alias, apiKey);
      try {
        await AccountConfigStore.save(this.context, account);
      } catch (error) {
        if (previous !== undefined) {
          await CredentialStore.saveSecret(alias, previous);
        } else {
          await CredentialStore.removeSecret(alias);
        }
        throw error as Error;
      }
    });
  }

  clear(): Promise<void> {
    return this.runExclusive<void>(async (): Promise<void> => {
      const current: AccountConfig | undefined = await this.load();
      if (current) {
        await CredentialStore.removeSecret(apiKeyAlias(current));
      }
      await AccountConfigStore.clear(this.context);
    });
  }
}

export function describeSync(result: SyncRunSummary): string {
  const counts: string = `推送 ${result.pushedCount} · 拉取 ${result.pulledCount} · 冲突 ${result.conflictCount} · 失败 ${result.failedCount}`;
  return result.lastError ? counts + '  ' + result.lastError : counts;
}

export class AppServices {
  private static instance: Promise<AppServices> | undefined = undefined;
  readonly rdb: RdbHelper;
  readonly apiClient: ZoteroReadApi;
  readonly accountStore: AccountStore;
  readonly libraryRepo: LibraryRepository;
  private readonly syncEngine: SyncEngine;

  private constructor(context: common.Context) {
    this.accountStore = new AccountStore(context);
    this.rdb = new RdbHelper(async (library: ZoteroLibraryIdentity): Promise<void> => {
      this.assertWriteAllowed(await this.currentAccount(library));
    });
    this.libraryRepo = new LibraryRepository(this.rdb);
    const client: ZoteroApiClient = new ZoteroApiClient();
    this.apiClient = client;
    this.syncEngine = new SyncEngine(client, this.rdb);
  }

  static getInstance(context: common.Context): Promise<AppServices> {
    if (AppServices.instance === undefined) {
      AppServices.instance = AppServices.initialize(context.getApplicationContext()).catch((error: Error): never => {
        AppServices.instance = undefined;
        throw error;
      });
    }
    return AppServices.instance;
  }

  private static async initialize(context: common.Context): Promise<AppServices> {
    const services: AppServices = new AppServices(context);
    await services.rdb.init(context);
    return services;
  }

  get syncInProgress(): boolean {
    return this.accountStore.inProgress;
  }

  runExclusiveSync<T>(operation: () => Promise<T>): Promise<T> {
    return this.accountStore.runExclusive<T>(operation);
  }

  assertWriteAllowed(account: AccountConfig): void {
    assertWriteAllowed(account);
  }

  saveAccount(config: AccountConfig, apiKey: string): Promise<void> {
    return this.accountStore.save(config, apiKey);
  }

  clearAccount(): Promise<void> {
    return this.accountStore.clear();
  }

  async loadOAuthAppConfig(_context?: common.Context): Promise<OAuthAppConfig | undefined> {
    const raw: string | undefined = await CredentialStore.readSecret(OAUTH_APP_CONFIG_ALIAS);
    if (!raw) {
      return undefined;
    }
    try {
      const parsed: OAuthAppConfig = JSON.parse(raw) as OAuthAppConfig;
      return appConfig(parsed.clientKey, parsed.clientSecret);
    } catch {
      return undefined;
    }
  }

  saveOAuthAppConfig(clientKey: string, clientSecret: string): Promise<void> {
    return this.accountStore.runExclusive<void>(async (): Promise<void> => {
      const config: OAuthAppConfig | undefined = appConfig(clientKey, clientSecret);
      if (!config) {
        throw new Error('无效的 OAuth 应用配置。');
      }
      await CredentialStore.saveSecret(OAUTH_APP_CONFIG_ALIAS, JSON.stringify(config));
    });
  }

  private async currentAccount(library: ZoteroLibraryIdentity): Promise<AccountConfig> {
    const current: AccountConfig | undefined = await this.accountStore.load();
    if (!current || libraryKey(current) !== libraryKey(library)) {
      throw new Error('Library changed');
    }
    return current;
  }

  async readApiKey(library: ZoteroLibraryIdentity): Promise<string> {
    return this.credentialFor(await this.currentAccount(library));
  }

  private async credentialFor(current: AccountConfig): Promise<string> {
    const key: string | undefined = await CredentialStore.readSecret(apiKeyAlias(current));
    if (!key) {
      throw new Error('Missing credential');
    }
    return key;
  }

  async pullOnly(library: ZoteroLibraryIdentity): Promise<SyncRunSummary> {
    return this.runExclusiveSync<SyncRunSummary>(async (): Promise<SyncRunSummary> => {
      const current: AccountConfig = await this.currentAccount(library);
      const key: string = await this.credentialFor(current);
      return await this.syncEngine.pullOnly(current, key);
    });
  }

  async sync(library: ZoteroLibraryIdentity): Promise<SyncRunSummary> {
    return this.runExclusiveSync<SyncRunSummary>(async (): Promise<SyncRunSummary> => {
      const current: AccountConfig = await this.currentAccount(library);
      this.assertWriteAllowed(current);
      const key: string = await this.credentialFor(current);
      return await this.syncEngine.syncOnce(current, key);
    });
  }
}

import { curves, uiMaterial } from '@kit.ArkUI';
import { createImmersiveGlass, NativeGlassModifier } from '../core/ui/MaterialEffects';
import { common } from '@kit.AbilityKit';
import { ZoteroApiError } from '../core/network/ZoteroApiClient';
import { util } from '@kit.ArkTS';
import { fileIo, hash } from '@kit.CoreFileKit';
import { AppServices, describeSync } from '../core/AppServices';
import { AttachmentFileRecord, ZoteroItemRecord, ZoteroLibraryIdentity, ZoteroLibraryType } from '../core/model/ZoteroModels';
import { AccountConfig, libraryKey } from '../core/storage/AccountConfigStore';
import { ImportedPdfFile, PdfImportService } from '../features/library/PdfImportService';

type LibraryFilter = '全部文献' | '待同步' | '含 PDF';

@Extend(Button)
function libraryAction(primary: boolean) {
  .height(44).borderRadius(999).fontSize(15).fontWeight(FontWeight.Medium)
  .backgroundColor(primary ? '#1F2024' : '#CCFFFFFF')
  .fontColor(primary ? '#FFFFFF' : '#1F2024')
  .border({ width: 1, color: primary ? '#1F2024' : '#D9FFFFFF' })
}

interface PdfMetadata {
  linkMode?: string;
  contentType?: string;
  data?: PdfMetadata;
  filename?: string;
  md5?: string;
  mtime?: number;
}

interface ReaderParams {
  attachmentParentKey: string;
  attachmentLocalUuid: string;
  attachmentKey: string;
  localPath: string;
  title: string;
}

class PdfError extends Error {
  constructor(message: string) {
    super(message);
  }
}

function pdfFailure(error: Error): string {
  if (error instanceof PdfError) {
    return error.message;
  }
  if (error instanceof ZoteroApiError) {
    if (error.status === 401 || error.status === 403) {
      return '没有附件下载权限，请检查 Zotero 授权。';
    }
    if (error.status === 404) {
      return '云端未找到此文件，请确认附件已上传。';
    }
    if (error.stage === 'downloadSize') {
      return '文件为空或超出下载大小限制。';
    }
    return error.status === 0 ? '网络连接失败，点击附件重试。' :
      '下载失败（HTTP ' + error.status + '），请稍后重试。';
  }
  return '无法读取或保存 PDF，请检查本机存储后重试。';
}

// Bind in-flight downloads to both user session and library so switching accounts inside a group library cannot collide.
function accountSessionKey(account: AccountConfig): string {
  return account.username + ':' + libraryKey(account);
}

// A page may be popped and recreated while the same attachment is still in flight.
const pdfTasks: Map<string, Promise<ReaderParams>> = new Map<string, Promise<ReaderParams>>();

async function acquirePdf(services: AppServices, account: AccountConfig, selected: ZoteroItemRecord,
  filesDir: string): Promise<ReaderParams> {
  const id: string = accountSessionKey(account) + ':' + selected.itemKey + ':' + selected.localUuid;
  const existing: Promise<ReaderParams> | undefined = pdfTasks.get(id);
  if (existing) {
    return existing;
  }
  const task: Promise<ReaderParams> = preparePdf(services, account, selected, filesDir);
  pdfTasks.set(id, task);
  try {
    return await task;
  } finally {
    pdfTasks.delete(id);
  }
}

async function currentAttachment(services: AppServices, account: AccountConfig,
  selected: ZoteroItemRecord): Promise<ZoteroItemRecord> {
  const items: ZoteroItemRecord[] = await services.rdb.listAttachmentsForParent(account, selected.parentKey);
  const item: ZoteroItemRecord | undefined = items.find((candidate: ZoteroItemRecord): boolean =>
    !candidate.deleted && candidate.localUuid === selected.localUuid);
  if (!item || !item.itemKey) {
    throw new PdfError('附件已移除，请刷新文献库。');
  }
  return item;
}

async function preparePdf(services: AppServices, account: AccountConfig, selected: ZoteroItemRecord,
  filesDir: string): Promise<ReaderParams> {
  const item: ZoteroItemRecord = await currentAttachment(services, account, selected);
  const version: number = item.version;
  const metadata: string = item.dataJson;
  const json: PdfMetadata = JSON.parse(metadata) as PdfMetadata;
  const data: PdfMetadata = json.data ?? json;
  const remoteMd5: string = data.md5?.trim().toLowerCase() ?? '';
  let file: AttachmentFileRecord | undefined = await services.rdb.getAttachmentFile(account, item.itemKey);
  let exists: boolean = false;
  if (file && file.localPath) {
    try {
      exists = await fileIo.access(file.localPath) && (await fileIo.stat(file.localPath)).size > 0;
    } catch {
      // Missing sandbox files may also be reported as an access error.
      exists = false;
    }
  }
  const pending: boolean = file !== undefined && file.localPath.length > 0 &&
    (file.syncState === 'LOCAL_ONLY' || file.syncState === 'UPLOADING');
  const changed: boolean = file !== undefined && remoteMd5.length > 0 && file.md5.toLowerCase() !== remoteMd5;
  if (pending && changed && exists) {
    throw new PdfError('远端 PDF 已换版，本机仍有待上传文件。请先处理版本冲突。');
  }
  if (!file || !exists || changed) {
    if (data.linkMode !== 'imported_file') {
      throw new PdfError('此附件不是 Zotero 导入的文件，无法从云端下载。');
    }
    const directory: string = filesDir + '/attachments';
    const path: string = directory + '/' + util.generateRandomUUID() + '.pdf';
    let key: string = '';
    try {
      key = await services.readApiKey(account);
    } catch {
      throw new PdfError('无法读取当前账号凭据，请检查登录状态。');
    }
    try {
      if (!await fileIo.access(directory)) {
        try {
          await fileIo.mkdir(directory, true);
        } catch {
          if (!await fileIo.access(directory)) {
            throw new PdfError('无法创建附件目录，请检查本机存储。');
          }
        }
      }
      try {
        await services.apiClient.downloadAttachmentFile(account, key, item.itemKey, path);
      } catch (error) {
        if (error instanceof ZoteroApiError) {
          throw error;
        }
        throw new PdfError('下载中断，请检查网络连接后重试。');
      }
      const stat: fileIo.Stat = await fileIo.stat(path);
      const md5: string = (await hash.hash(path, 'md5')).toLowerCase();
      if (stat.size <= 0 || (remoteMd5 && remoteMd5 !== md5)) {
        throw new PdfError('下载文件为空或 MD5 校验失败，请重新下载。');
      }
      const downloaded: AttachmentFileRecord = {
        libraryType: account.libraryType, libraryId: account.libraryId, attachmentKey: item.itemKey,
        localPath: path, filename: data.filename || item.title || 'attachment.pdf',
        md5: md5, filesize: stat.size, mtime: data.mtime ?? stat.mtime * 1000, syncState: 'DOWNLOADED'
      };
      // Keep network and hashing outside the account lock. Revalidate before replacing the cache.
      while (services.syncInProgress) {
        await new Promise<void>((resolve: () => void): void => {
          setTimeout((): void => { resolve(); }, 80);
        });
      }
      await services.runExclusiveSync<void>(async (): Promise<void> => {
        const active: AccountConfig | undefined = await services.accountStore.load();
        if (!active || accountSessionKey(active) !== accountSessionKey(account)) {
          throw new PdfError('账号已切换，请重新打开附件。');
        }
        const latest: ZoteroItemRecord = await currentAttachment(services, account, item);
        const cached: AttachmentFileRecord | undefined = await services.rdb.getAttachmentFile(account, item.itemKey);
        if (latest.itemKey !== item.itemKey || latest.version !== version || latest.dataJson !== metadata ||
          cached?.localPath !== file?.localPath || cached?.md5 !== file?.md5 || cached?.syncState !== file?.syncState) {
          throw new PdfError('下载期间附件已变更，请重新打开。');
        }
        await services.rdb.upsertAttachmentFile(downloaded);
      });
      file = downloaded;
    } catch (error) {
      await removeUnregisteredCopy(path);
      throw error as Error;
    }
  }
  return {
    attachmentKey: item.itemKey, attachmentLocalUuid: item.localUuid, attachmentParentKey: item.parentKey,
    localPath: file.localPath, title: item.title || file.filename
  };
}

// Only remove newly created sandbox copies that were never registered.
async function removeUnregisteredCopy(path: string): Promise<void> {
  try {
    await fileIo.unlink(path);
  } catch {
    // Preserve the original import or download failure.
  }
}

// Load children as their list rows appear, without blocking the first screen on every PDF query.
@Component
struct PdfList {
  @Link downloadingKeys: string[];
  @Link pdfStatus: Map<string, string>;
  @Prop libraryType: ZoteroLibraryType = 'users';
  @Prop libraryId: string = '';
  @Prop parentKey: string = '';
  onOpen: (pdf: ZoteroItemRecord) => void = (_pdf: ZoteroItemRecord): void => {};
  @State private attachments: ZoteroItemRecord[] = [];
  @State private failed: boolean = false;
  private pageAlive: boolean = false;
  private loadGeneration: number = 0;

  private isCurrent(generation: number): boolean {
    return this.pageAlive && generation === this.loadGeneration;
  }

  aboutToAppear(): void {
    this.pageAlive = true;
    void this.load();
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    this.loadGeneration++;
  }

  private async load(): Promise<void> {
    const generation: number = ++this.loadGeneration;
    this.failed = false;
    try {
      const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const services: AppServices = await AppServices.getInstance(context);
      if (!this.isCurrent(generation)) {
        return;
      }
      const library: ZoteroLibraryIdentity = {
        libraryType: this.libraryType, libraryId: this.libraryId
      };
      const items: ZoteroItemRecord[] = await services.libraryRepo.getPdfAttachments(library, this.parentKey);
      if (this.isCurrent(generation)) {
        this.attachments = items;
      }
    } catch {
      if (this.isCurrent(generation)) {
        this.failed = true;
      }
    }
  }

  build(): void {
    Column({ space: 6 }) {
      if (this.failed) {
        Button('附件加载失败，点击重试', { type: ButtonType.Capsule }).libraryAction(false)
          .onClick((): void => { void this.load(); })
      }
      ForEach(this.attachments, (pdf: ZoteroItemRecord): void => {
        Row({ space: 10 }) {
          Text('PDF').fontSize(12).fontColor('#65655F').fontWeight(FontWeight.Bold)
          Text(pdf.title || '未命名 PDF').layoutWeight(1).fontColor('#1F2024')
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Column({ space: 3 }) {
            Text(this.downloadingKeys.includes(pdf.itemKey) ? '下载中…' : '打开阅读 ›')
              .fontSize(14).fontWeight(FontWeight.Medium).fontColor('#1F2024')
            if (pdf.dirty) {
              Text('待同步').fontSize(12).fontColor('#805219')
            }
          }
        }
        .width('100%')
        .padding(12)
        .backgroundColor('#82F3EFE8')
        .borderRadius(20).border({ width: 1, color: '#BFFFFFFF' })
        .onClick((): void => { this.onOpen(pdf); })
        if (this.pdfStatus.has(pdf.itemKey)) {
          Text(this.pdfStatus.get(pdf.itemKey) ?? '').fontSize(13)
            .fontColor(this.pdfStatus.get(pdf.itemKey) === '已下载' ? '#306148' : '#883D38')
            .width('100%').padding({ left: 12, right: 12 })
        }
      }, (pdf: ZoteroItemRecord): string => pdf.itemKey)
    }
    .width('100%')
  }
}

class LibraryItemSource implements IDataSource {
  private items: ZoteroItemRecord[] = [];
  private listeners: Set<DataChangeListener> = new Set<DataChangeListener>();

  totalCount(): number {
    return this.items.length;
  }

  getData(index: number): ZoteroItemRecord {
    return this.items[index];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    this.listeners.add(listener);
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners.delete(listener);
  }

  reload(items: ZoteroItemRecord[]): void {
    this.items = items;
    this.listeners.forEach((listener: DataChangeListener): void => {
      listener.onDataReloaded();
    });
  }
}

@Entry
@Component
struct LibraryPage {
  private readonly glass: NativeGlassModifier = new NativeGlassModifier(
    createImmersiveGlass(uiMaterial.ImmersiveStyle.THIN, '#80FFFCF6', '#CCFFFFFF', true, false),
    '#BFFFFFFF', BlurStyle.COMPONENT_REGULAR);
  private readonly porcelain: NativeGlassModifier = new NativeGlassModifier(
    createImmersiveGlass(uiMaterial.ImmersiveStyle.ULTRA_THIN, '#99FFFFFF', '#99F3E7D3', true, false),
    '#CCFFFFFF', BlurStyle.COMPONENT_THIN);
  @State private pressedKey: string = '';
  private pageAlive: boolean = false;
  private loadGeneration: number = 0;
  @State private account: AccountConfig | undefined = undefined;
  @State private items: ZoteroItemRecord[] = [];
  private readonly itemSource: LibraryItemSource = new LibraryItemSource();
  @State private resultsEmpty: boolean = true;
  @State private downloadingKeys: string[] = [];
  @State private pdfStatus: Map<string, string> = new Map<string, string>();
  private openGeneration: number = 0;
  private activeLibrary: string = '';
  private pageVisible: boolean = false;
  private openingReader: boolean = false;
  @State private keyword: string = '';
  @State private busy: boolean = false;
  @State private message: string = '';
  @State private revision: number = 0;

  @State private wide: boolean = true;
  @State private filter: LibraryFilter = '全部文献';
  @State private indexState: 'idle' | 'loading' | 'ready' | 'failed' = 'idle';
  private pdfParents: Set<string> = new Set<string>();
  private pendingParents: Set<string> = new Set<string>();

  onPageShow(): void {
    this.pageVisible = true;
    this.openingReader = false;
    const refreshNeeded: boolean = !this.pageAlive || !this.busy;
    this.pageAlive = true;
    if (refreshNeeded) {
      void this.refresh();
    }
  }

  onPageHide(): void {
    this.pageVisible = false;
    this.openGeneration++;
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    this.loadGeneration++;
  }

  private isCurrent(generation: number): boolean {
    return this.pageAlive && generation === this.loadGeneration;
  }

  onBackPress(): boolean {
    this.openGeneration++;
    return false;
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private async reload(services: AppServices, account: AccountConfig, generation: number): Promise<void> {
    const items: ZoteroItemRecord[] = await services.libraryRepo.listTopLevelItems(account);
    if (!this.isCurrent(generation)) {
      return;
    }
    this.items = items;
    this.resetFilters();
  }

  private async refresh(): Promise<void> {
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    this.message = '正在读取文献库…';
    this.items = [];
    this.resetFilters();
    this.account = undefined;
    try {
      const services: AppServices = await AppServices.getInstance(this.context());
      const account: AccountConfig | undefined = await services.accountStore.load();
      if (!this.isCurrent(generation)) {
        return;
      }
      const identity: string = account ? accountSessionKey(account) : '';
      if (identity !== this.activeLibrary) {
        this.activeLibrary = identity;
        this.downloadingKeys = [];
        this.pdfStatus.clear();
      }
      if (!account) {
        this.message = '请先在设置中验证并保存账号。';
        return;
      }
      await this.reload(services, account, generation);
      if (!this.isCurrent(generation)) {
        return;
      }
      this.account = account;
      this.message = '';
    } catch {
      if (this.isCurrent(generation)) {
        this.message = '无法读取文献库，请检查账号或重新进入。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  private resetFilters(): void {
    this.revision++;
    this.pdfParents.clear();
    this.pendingParents.clear();
    this.indexState = 'idle';
    this.updateResults();
    if (this.filter !== '全部文献' && this.items.length > 0) {
      void this.indexAttachments();
    }
  }

  // A single local read covers off-screen rows. Keep PdfList lazy on the default view.
  private async indexAttachments(): Promise<void> {
    const revision: number = this.revision;
    const first: ZoteroItemRecord | undefined = this.items[0];
    if (!first || this.indexState === 'loading' || this.indexState === 'ready') {
      return;
    }
    this.indexState = 'loading';
    try {
      const services: AppServices = await AppServices.getInstance(this.context());
      if (!this.pageAlive || revision !== this.revision) {
        return;
      }
      const library: ZoteroLibraryIdentity = { libraryType: first.libraryType, libraryId: first.libraryId };
      const records: ZoteroItemRecord[] = await services.rdb.listItems(library);
      if (!this.pageAlive || revision !== this.revision) {
        return;
      }
      for (let i: number = 0; i < records.length; i++) {
        const record: ZoteroItemRecord = records[i];
        if (record.itemType !== 'attachment' || !record.parentKey) {
          continue;
        }
        // Match LibraryRepository.getPdfAttachments: MIME type takes precedence.
        const data: PdfMetadata = JSON.parse(record.dataJson) as PdfMetadata;
        const isPdf: boolean = data.contentType ? data.contentType.toLowerCase() === 'application/pdf' :
          (data.filename ?? record.title).toLowerCase().endsWith('.pdf');
        if (isPdf) {
          this.pdfParents.add(record.parentKey);
          if (record.dirty) {
            this.pendingParents.add(record.parentKey);
          }
        }
      }
      this.indexState = 'ready';
      if (this.filter !== '全部文献') {
        this.updateResults();
      }
    } catch {
      if (this.pageAlive && revision === this.revision) {
        this.indexState = 'failed';
      }
    }
  }

  private updateResults(): void {
    const items: ZoteroItemRecord[] = this.filteredItems();
    this.resultsEmpty = items.length === 0;
    this.itemSource.reload(items);
  }

  private filteredItems(): ZoteroItemRecord[] {
    const term: string = this.keyword.trim().toLowerCase();
    const filter: LibraryFilter = this.filter;
    if (filter !== '全部文献' && this.indexState !== 'ready') {
      return [];
    }
    if (!term && filter === '全部文献') {
      return this.items;
    }
    return this.items.filter((item: ZoteroItemRecord): boolean => {
      if (term && !item.title.toLowerCase().includes(term)) {
        return false;
      }
      if (filter === '待同步') {
        return item.dirty || this.pendingParents.has(item.itemKey);
      }
      return filter === '全部文献' || this.pdfParents.has(item.itemKey);
    });
  }

  private async settings(): Promise<void> {
    if (!this.pageAlive || this.busy) {
      return;
    }
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    try {
      await this.getUIContext().getRouter().pushUrl({ url: 'pages/SettingsPage' });
    } catch {
      if (this.isCurrent(generation)) {
        this.message = '无法打开账号设置。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  private async runAction(action: 'create' | 'import' | 'sync', item?: ZoteroItemRecord): Promise<void> {
    const account: AccountConfig | undefined = this.account;
    if (!this.pageAlive || this.busy || !account) {
      return;
    }
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    this.message = '';
    let completed: boolean = false;
    try {
      const context: common.UIAbilityContext = this.context();
      const services: AppServices = await AppServices.getInstance(context);
      if (!this.isCurrent(generation)) {
        return;
      }
      try {
        services.assertWriteAllowed(account);
      } catch {
        this.message = '请先在设置中确认测试库并保存账号。';
        return;
      }
      if (action === 'create') {
        const title: string = '测试条目 ' + new Date().toLocaleString();
        await services.libraryRepo.createLocalTestItem(account, title);
        if (!this.isCurrent(generation)) {
          return;
        }
        this.keyword = '';
        this.filter = '全部文献';
        this.updateResults();
        this.message = '测试条目已保存，等待同步。';
      } else if (action === 'sync') {
        this.message = '正在同步…';
        const result: string = describeSync(await services.sync(account));
        if (!this.isCurrent(generation)) {
          return;
        }
        this.message = result;
      } else if (action === 'import' && item) {
        this.message = '请选择 PDF 文件…';
        const imported: ImportedPdfFile | undefined = await PdfImportService.pickAndImport(context);
        if (!this.isCurrent(generation)) {
          if (imported) {
            await removeUnregisteredCopy(imported.localPath);
          }
          return;
        }
        if (!imported) {
          this.message = '';
          return;
        }
        try {
          await services.libraryRepo.attachLocalPdf(account, item.itemKey, imported);
        } catch {
          await removeUnregisteredCopy(imported.localPath);
          throw new Error('Attachment transaction failed');
        }
        if (!this.isCurrent(generation)) {
          return;
        }
        this.message = 'PDF 已导入，等待同步。';
      }
      completed = true;
      await this.reload(services, account, generation);
    } catch {
      if (!this.isCurrent(generation)) {
        return;
      }
      if (completed) {
        this.message += ' 列表刷新失败，请重新进入。';
      } else if (action === 'import') {
        this.message = '导入未完成，请重新选择有效的 PDF。';
      } else {
        this.message = action === 'sync' ? '同步未启动，请检查账号凭据。' : '创建条目失败，请重试。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.busy = false;
      }
    }
  }

  private async openPdf(selected: ZoteroItemRecord): Promise<void> {
    const account: AccountConfig | undefined = this.account;
    const key: string = selected.itemKey;
    if (!this.pageAlive || !this.pageVisible || !account || this.busy || this.downloadingKeys.includes(key)) {
      return;
    }
    const generation: number = this.loadGeneration;
    const intent: number = ++this.openGeneration;
    const identity: string = accountSessionKey(account);
    this.downloadingKeys.push(key);
    this.pdfStatus.delete(key);
    try {
      const context: common.UIAbilityContext = this.context();
      const services: AppServices = await AppServices.getInstance(context);
      const params: ReaderParams = await acquirePdf(services, account, selected, context.filesDir);
      if (!this.pageAlive || this.activeLibrary !== identity) {
        return;
      }
      this.pdfStatus.set(key, '已下载');
      if (this.pageVisible && this.isCurrent(generation) && this.openGeneration === intent && !this.openingReader) {
        this.openingReader = true;
        try {
          await this.getUIContext().getRouter().pushUrl({ url: 'pages/ReaderPage', params: params });
        } catch {
          this.openingReader = false;
          throw new PdfError('PDF 已就绪，阅读页打开失败，请重试。');
        }
      }
    } catch (error) {
      if (this.pageAlive && this.activeLibrary === identity) {
        this.pdfStatus.set(key, pdfFailure(error as Error));
      }
    } finally {
      if (this.pageAlive && this.activeLibrary === identity) {
        this.downloadingKeys = this.downloadingKeys.filter((entry: string): boolean => entry !== key);
      }
    }
  }

  @Builder
  private navigation(): void {
    Row({ space: 12 }) {
      Button('返回', { type: ButtonType.Capsule }).libraryAction(false)
        .onClick((): void => { this.openGeneration++; this.getUIContext().getRouter().back(); })
      Text('文献库').fontSize(23).fontWeight(FontWeight.Bold).fontColor('#1F2024')
      if (!this.wide) {
        Blank()
        this.settingsButton()
      }
    }
    .width('100%')
  }

  @Builder
  private settingsButton(): void {
    Button('账号设置', { type: ButtonType.Capsule }).libraryAction(false)
      .width(this.wide ? '100%' : 96).enabled(!this.busy)
      .onClick((): void => { void this.settings(); })
  }

  @Builder
  private filterButton(label: LibraryFilter): void {
    Button(label, { type: ButtonType.Capsule })
      .libraryAction(this.filter === label)
      .width(this.wide ? '100%' : '32%').padding({ left: 6, right: 6 })
      .onClick((): void => {
        if (this.filter !== label) {
          this.filter = label;
          this.updateResults();
        }
        if (label !== '全部文献') {
          void this.indexAttachments();
        }
      })
  }

  @Builder
  private filters(): void {
    this.filterButton('全部文献')
    this.filterButton('待同步')
    this.filterButton('含 PDF')
  }

  private syncSummary(): string {
    const indexed: boolean = this.indexState === 'ready';
    const count: number = this.items.filter((item: ZoteroItemRecord): boolean =>
      item.dirty || (indexed && this.pendingParents.has(item.itemKey))).length;
    if (this.items.length === 0) {
      return '暂无文献';
    }
    return count > 0 ? count + ' 条文献待同步' : '文献条目已同步';
  }

  @Builder
  private sidebar(): void {
    Column({ space: 20 }) {
      this.navigation()
      Divider().color('#DCDCD6')
      Column({ space: 6 }) {
        this.filters()
      }
      .width('100%').enabled(!this.busy)
      Blank()
      Column({ space: 10 }) {
        Text('当前账号').fontSize(13).fontColor('#65655F')
        if (this.account !== undefined) {
          Text(this.account.username).fontSize(17).fontWeight(FontWeight.Bold)
            .fontColor('#1F2024').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(`${this.account.libraryType === 'users' ? '个人库' : '群组库'} ${this.account.libraryId} · ${this.items.length} 条`)
            .fontSize(14).fontColor('#65655F')
          Text(this.syncSummary()).fontSize(14).fontColor('#52524D')
        } else {
          Text(this.busy ? '正在读取…' : '尚未登录').fontColor('#65655F')
        }
        this.settingsButton()
      }
      .alignItems(HorizontalAlign.Start).width('100%').padding(14)
      .backgroundColor('#80FFFFFF').borderRadius(20).border({ width: 1, color: '#D9FFFFFF' })
    }
    .width(248).height('100%').padding(18).margin({ right: 14 })
    .attributeModifier(this.glass).borderRadius(26)
    .border({ width: 1, color: '#D9FFFFFF' })
    .shadow({ radius: 24, offsetY: 8, color: '#1754422D' })
  }

  @Builder
  private searchField(): void {
    Search({ value: this.keyword, placeholder: '搜索文献标题' })
      .width('100%').height(46).borderRadius(999).backgroundColor('#BFFFFFFF')
      .border({ width: 1, color: '#D9FFFFFF' })
      .fontColor('#1F2024').placeholderColor('#65655F').caretStyle({ color: '#1F2024' })
      .selectedBackgroundColor('#261F2024')
      .onChange((value: string): void => {
        this.keyword = value;
        this.updateResults();
      })
  }

  @Builder
  private topToolbar(): void {
    Column({ space: 10 }) {
      if (!this.wide) {
        this.searchField()
      }
      Row({ space: 10 }) {
        if (this.wide) {
          Column() {
            this.searchField()
          }
          .layoutWeight(1)
        }
        Button('+ 新建测试条目', { type: ButtonType.Capsule }).libraryAction(false)
          .onClick((): void => { void this.runAction('create'); })
        Button('同步', { type: ButtonType.Capsule }).libraryAction(true).width(84)
          .onClick((): void => { void this.runAction('sync'); })
      }
      .width('100%').justifyContent(FlexAlign.End)
    }
    .width('100%').padding(8).borderRadius(this.wide ? 999 : 26)
    .attributeModifier(this.glass).border({ width: 1, color: '#D9FFFFFF' })
    .shadow({ radius: 18, offsetY: 5, color: '#1454422D' })
    .enabled(!this.busy && this.account !== undefined)
  }

  @Builder
  private itemCard(item: ZoteroItemRecord): void {
    Column({ space: 10 }) {
      Row({ space: 12 }) {
        Column({ space: 8 }) {
          Text(item.title || '未命名文献').fontSize(18).fontWeight(FontWeight.Bold).fontColor('#1F2024')
          Row({ space: 6 }) {
            Circle().width(7).height(7)
              .fill(item.dirty || (this.indexState === 'ready' && this.pendingParents.has(item.itemKey)) ?
                '#916221' : '#306148')
            if (item.dirty) {
              Text('条目待同步').fontSize(13).fontColor('#805219')
            } else if (this.indexState === 'ready' && this.pendingParents.has(item.itemKey)) {
              Text('PDF 待同步').fontSize(13).fontColor('#805219')
            } else {
              Text('条目已同步').fontSize(13).fontColor('#306148')
            }
          }
        }
        .alignItems(HorizontalAlign.Start).layoutWeight(1)
        Button('导入 PDF', { type: ButtonType.Capsule }).libraryAction(false)
          .onClick((): void => { void this.runAction('import', item); })
      }
      .width('100%')
      PdfList({
        downloadingKeys: $downloadingKeys, pdfStatus: $pdfStatus,
        libraryType: item.libraryType, libraryId: item.libraryId, parentKey: item.itemKey,
        onOpen: (pdf: ZoteroItemRecord): void => { void this.openPdf(pdf); }
      })
    }
    .width('100%').padding(16).borderRadius(22).attributeModifier(this.porcelain)
    .border({ width: 1, color: '#D9FFFFFF' })
    .shadow({ radius: 14, offsetY: 4, color: '#1254422D' })
    .scale({ x: this.pressedKey === item.itemKey ? 0.985 : 1, y: this.pressedKey === item.itemKey ? 0.985 : 1 })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Down || event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.getUIContext().animateTo({ curve: curves.springMotion(0.26, 0.85) }, (): void => {
          this.pressedKey = event.type === TouchType.Down ? item.itemKey : '';
        });
      }
    })
  }

  build(): void {
    Stack() {
      Column() {}
        .width('100%').height('100%')
        .radialGradient({
          center: ['14%', '10%'],
          radius: '52%',
          colors: [['#CCFFFEFA', 0.0], ['#00FFFEFA', 1.0]]
        })
        .hitTestBehavior(HitTestMode.None)
      Column() {}
        .width('100%').height('100%')
        .radialGradient({
          center: ['88%', '90%'],
          radius: '56%',
          colors: [['#58F3DFC0', 0.0], ['#00F3DFC0', 1.0]]
        })
        .hitTestBehavior(HitTestMode.None)
      Row() {
        if (this.wide) {
          this.sidebar()
        }
        Column({ space: 14 }) {
          if (this.wide) {
            Text(this.filter).fontSize(26).fontWeight(FontWeight.Bold).fontColor('#1F2024')
          } else {
            this.navigation()
            Row() {
              this.filters()
            }
            .width('100%').justifyContent(FlexAlign.SpaceBetween).padding(4)
            .attributeModifier(this.glass).borderRadius(999).enabled(!this.busy)
          }
          this.topToolbar()
          if (this.message) {
            Text(this.message).fontSize(15).fontColor('#52524D')
              .padding({ left: 16, right: 16, top: 8, bottom: 8 }).borderRadius(999).backgroundColor('#CCFFFFFF')
          }
          if (this.filter !== '全部文献' && this.indexState === 'loading') {
            Text('正在筛选本地文献…').fontColor('#65655F')
          } else if (this.filter !== '全部文献' && this.indexState === 'failed') {
            Button('筛选失败，点击重试', { type: ButtonType.Capsule }).libraryAction(false)
              .enabled(!this.busy).onClick((): void => { void this.indexAttachments(); })
          } else if (this.account !== undefined && this.resultsEmpty) {
            Text(this.keyword.trim() || this.filter !== '全部文献' ? '没有匹配的文献' : '文献库为空，点击同步或新建测试条目。')
              .fontColor('#65655F').margin({ top: 32 })
          }
          List({ space: 12 }) {
            LazyForEach(this.itemSource, (item: ZoteroItemRecord): void => {
              ListItem() {
                this.itemCard(item)
              }
            }, (item: ZoteroItemRecord): string => `${this.revision}_${item.itemKey}`)
          }
          .width('100%').layoutWeight(1).padding(6).enabled(!this.busy)
        }
        .layoutWeight(1).height('100%').padding(this.wide ? 8 : 0)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%').height('100%')
      .padding(14)
      .onAreaChange((_old: Area, area: Area): void => {
        this.wide = Number(area.width) >= 800 && Number(area.height) >= 600;
      })
    }
    .width('100%').height('100%').clip(true)
    .linearGradient({ angle: 145, colors: [['#F4F2EE', 0], ['#ECEEF2', 1]] })
  }
}

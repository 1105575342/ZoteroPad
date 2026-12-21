import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo, hash } from '@kit.CoreFileKit';
import { AppServices, describeSync } from '../core/AppServices';
import { AttachmentFileRecord, ZoteroItemRecord, ZoteroLibraryIdentity, ZoteroLibraryType } from '../core/model/ZoteroModels';
import { AccountConfig } from '../core/storage/AccountConfigStore';
import { ImportedPdfFile, PdfImportService } from '../features/library/PdfImportService';

interface PdfMetadata {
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

// Load children as their list rows appear, without blocking the first screen on every PDF query.
@Component
struct PdfList {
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
        Button('附件加载失败，点击重试').onClick((): void => { void this.load(); })
      }
      ForEach(this.attachments, (pdf: ZoteroItemRecord): void => {
        Row({ space: 10 }) {
          Text('PDF').fontSize(12).fontColor('#A53333').fontWeight(FontWeight.Bold)
          Text(pdf.title || '未命名 PDF').layoutWeight(1).fontColor('#145754')
            .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(pdf.dirty ? '待同步  ›' : '打开  ›').fontSize(14).fontColor('#516578')
        }
        .width('100%')
        .padding(12)
        .backgroundColor('#EFF6F6')
        .borderRadius(10)
        .onClick((): void => { this.onOpen(pdf); })
      }, (pdf: ZoteroItemRecord): string => pdf.itemKey)
    }
    .width('100%')
  }
}

@Entry
@Component
struct LibraryPage {
  private pageAlive: boolean = false;
  private loadGeneration: number = 0;
  @State private account: AccountConfig | undefined = undefined;
  @State private items: ZoteroItemRecord[] = [];
  @State private keyword: string = '';
  @State private busy: boolean = false;
  @State private message: string = '';
  @State private revision: number = 0;

  onPageShow(): void {
    const refreshNeeded: boolean = !this.pageAlive || !this.busy;
    this.pageAlive = true;
    if (refreshNeeded) {
      void this.refresh();
    }
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    this.loadGeneration++;
  }

  private isCurrent(generation: number): boolean {
    return this.pageAlive && generation === this.loadGeneration;
  }

  onBackPress(): boolean {
    return this.busy;
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private async reload(services: AppServices, account: AccountConfig, generation: number): Promise<void> {
    const items: ZoteroItemRecord[] = await services.libraryRepo.listTopLevelItems(account);
    if (!this.isCurrent(generation)) {
      return;
    }
    this.revision++;
    this.items = items;
  }

  private async refresh(): Promise<void> {
    const generation: number = ++this.loadGeneration;
    this.busy = true;
    this.message = '正在读取文献库…';
    this.items = [];
    this.account = undefined;
    try {
      const services: AppServices = await AppServices.getInstance(this.context());
      const account: AccountConfig | undefined = await services.accountStore.load();
      if (!this.isCurrent(generation)) {
        return;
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

  private filteredItems(): ZoteroItemRecord[] {
    const term: string = this.keyword.trim().toLowerCase();
    if (term.length === 0) {
      return this.items;
    }
    return this.items.filter((item: ZoteroItemRecord): boolean => item.title.toLowerCase().includes(term));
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

  private async runAction(action: 'create' | 'import' | 'sync' | 'open', item?: ZoteroItemRecord): Promise<void> {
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
      if (action !== 'open') {
        try {
          services.assertWriteAllowed(account);
        } catch {
          this.message = '请先在设置中确认测试库并保存账号。';
          return;
        }
      }
      if (action === 'create') {
        const title: string = '测试条目 ' + new Date().toLocaleString();
        await services.libraryRepo.createLocalTestItem(account, title);
        if (!this.isCurrent(generation)) {
          return;
        }
        this.keyword = '';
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
            await this.removeUnregisteredCopy(imported.localPath);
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
          await this.removeUnregisteredCopy(imported.localPath);
          throw new Error('Attachment transaction failed');
        }
        if (!this.isCurrent(generation)) {
          return;
        }
        this.message = 'PDF 已导入，等待同步。';
      } else if (action === 'open' && item) {
        const params: ReaderParams | undefined = await services.runExclusiveSync<ReaderParams | undefined>(
          async (): Promise<ReaderParams | undefined> => this.preparePdf(services, account, item, generation));
        if (params && this.isCurrent(generation)) {
          this.message = '';
          await this.getUIContext().getRouter().pushUrl({ url: 'pages/ReaderPage', params: params });
        }
        return;
      }
      completed = true;
      await this.reload(services, account, generation);
    } catch {
      if (!this.isCurrent(generation)) {
        return;
      }
      if (completed) {
        this.message += ' 列表刷新失败，请重新进入。';
      } else if (action === 'open') {
        this.message = '无法打开 PDF，请检查本地文件、网络和附件下载权限。';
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

  private async preparePdf(services: AppServices, account: AccountConfig, selected: ZoteroItemRecord,
    generation: number): Promise<ReaderParams | undefined> {
    // The visible row may predate a pull. Read metadata again before trusting the cache.
    const items: ZoteroItemRecord[] = await services.rdb.listAttachmentsForParent(account, selected.parentKey);
    const item: ZoteroItemRecord | undefined = items.find((candidate: ZoteroItemRecord): boolean =>
      !candidate.deleted && candidate.localUuid === selected.localUuid);
    if (!item || !item.itemKey) {
      throw new Error('Missing attachment');
    }
    const json: PdfMetadata = JSON.parse(item.dataJson) as PdfMetadata;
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
    if (!this.isCurrent(generation)) {
      return undefined;
    }
    const pending: boolean = file !== undefined && file.localPath.length > 0 &&
      (file.syncState === 'LOCAL_ONLY' || file.syncState === 'UPLOADING');
    const changed: boolean = file !== undefined && remoteMd5.length > 0 && file.md5.toLowerCase() !== remoteMd5;
    if (pending && changed && exists) {
      this.message = '远端 PDF 已换版，本机仍有待上传文件。请先处理版本冲突。';
      return undefined;
    }
    if (!file || !exists || changed) {
      this.message = changed ? '远端 PDF 已换版，正在下载…' : '正在下载 PDF…';
      const directory: string = this.context().filesDir + '/attachments';
      const path: string = directory + '/' + util.generateRandomUUID() + '.pdf';
      const key: string = await services.readApiKey(account);
      if (!this.isCurrent(generation)) {
        return undefined;
      }
      try {
        if (!await fileIo.access(directory)) {
          await fileIo.mkdir(directory, true);
        }
        await services.apiClient.downloadAttachmentFile(account, key, item.itemKey, path);
        const stat: fileIo.Stat = await fileIo.stat(path);
        const md5: string = (await hash.hash(path, 'md5')).toLowerCase();
        if (!this.isCurrent(generation) || stat.size <= 0 || (remoteMd5 && remoteMd5 !== md5)) {
          throw new Error('Invalid or superseded download');
        }
        file = {
          libraryType: account.libraryType, libraryId: account.libraryId, attachmentKey: item.itemKey,
          localPath: path, filename: data.filename || item.title || 'attachment.pdf',
          md5: md5, filesize: stat.size, mtime: data.mtime ?? stat.mtime * 1000, syncState: 'DOWNLOADED'
        };
        await services.rdb.upsertAttachmentFile(file);
      } catch {
        await this.removeUnregisteredCopy(path);
        throw new Error('Cannot cache download');
      }
    }
    if (!this.isCurrent(generation)) {
      return undefined;
    }
    const params: ReaderParams = {
      attachmentKey: item.itemKey, attachmentLocalUuid: item.localUuid, attachmentParentKey: item.parentKey,
      localPath: file.localPath, title: item.title || file.filename
    };
    return params;
  }

  // Only remove newly created sandbox copies that were never registered.
  private async removeUnregisteredCopy(path: string): Promise<void> {
    try {
      await fileIo.unlink(path);
    } catch {
      // Preserve the original import or download failure.
    }
  }

  build(): void {
    Column({ space: 14 }) {
      Row({ space: 12 }) {
        Button('返回').onClick((): void => { this.getUIContext().getRouter().back(); })
        Text('文献库').fontSize(26).fontWeight(FontWeight.Bold)
        if (this.account !== undefined) {
          Text(`${this.account.libraryType === 'users' ? '个人库' : '群组库'} ${this.account.libraryId} · ${this.items.length} 条`)
            .fontSize(14).fontColor('#516578').layoutWeight(1)
        } else {
          Blank()
        }
        Button('设置').onClick((): void => { void this.settings(); })
      }
      .width('100%')
      .enabled(!this.busy)

      Row({ space: 10 }) {
        Search({ value: this.keyword, placeholder: '搜索文献标题' })
          .layoutWeight(1)
          .onChange((value: string): void => { this.keyword = value; })
        Button('+ 新建测试条目')
          .backgroundColor('#146762')
          .onClick((): void => { void this.runAction('create'); })
        Button('同步').onClick((): void => { void this.runAction('sync'); })
      }
      .width('100%')
      .enabled(!this.busy && this.account !== undefined)

      if (this.message) {
        Text(this.message).fontSize(15).fontColor('#315670').width('100%')
      }
      if (this.account !== undefined && this.filteredItems().length === 0) {
        Text(this.keyword.trim() ? '没有匹配的文献' : '文献库为空，点击同步或新建测试条目。')
          .fontColor('#516578').margin({ top: 40 })
      }
      List({ space: 12 }) {
        ForEach(this.filteredItems(), (item: ZoteroItemRecord): void => {
          ListItem() {
            Column({ space: 8 }) {
              Row({ space: 16 }) {
                Column({ space: 6 }) {
                  Text(item.title || '未命名文献').fontSize(18).fontWeight(FontWeight.Medium)
                  Text(item.dirty ? '待同步' : '已同步')
                    .fontSize(13).fontColor(item.dirty ? '#975B09' : '#146762')
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)
                Button('导入 PDF')
                  .backgroundColor('#E2EDEE').fontColor('#145754')
                  .onClick((): void => { void this.runAction('import', item); })
              }
              .width('100%')
              PdfList({
                libraryType: item.libraryType, libraryId: item.libraryId, parentKey: item.itemKey,
                onOpen: (pdf: ZoteroItemRecord): void => { void this.runAction('open', pdf); }
              })
            }
            .width('100%').padding(16).backgroundColor(Color.White).borderRadius(14)
          }
        }, (item: ZoteroItemRecord): string => `${this.revision}_${item.itemKey}`)
      }
      .width('100%')
      .layoutWeight(1)
      .enabled(!this.busy)
    }
    .width('100%').height('100%').padding(20).backgroundColor('#F4F7FA')
  }
}

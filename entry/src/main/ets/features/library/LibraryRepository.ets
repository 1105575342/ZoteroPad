import { util } from '@kit.ArkTS';
import { OutboxOpType, OutboxTokenHelper, SyncOutboxTask } from '../../core/model/SyncOutboxModels';
import { AttachmentFileRecord, ZoteroItemRecord, ZoteroLibraryIdentity } from '../../core/model/ZoteroModels';
import { RdbHelper } from '../../core/storage/RdbHelper';
import { ImportedPdfFile } from './PdfImportService';

interface CreateItemData {
  itemType: string;
  title: string;
  parentItem?: string;
  linkMode?: string;
  contentType?: string;
  filename?: string;
}

interface UploadFileData {
  attachmentKey: string;
}

function localItem(library: ZoteroLibraryIdentity, data: CreateItemData): ZoteroItemRecord {
  const uuid: string = util.generateRandomUUID();
  return {
    libraryType: library.libraryType,
    libraryId: library.libraryId,
    itemKey: uuid,
    localUuid: uuid,
    parentKey: data.parentItem ?? '',
    itemType: data.itemType,
    title: data.title,
    version: 0,
    dataJson: JSON.stringify(data),
    deleted: false,
    dirty: true,
    updatedAt: Date.now()
  };
}

function pendingTask(item: ZoteroItemRecord, operation: OutboxOpType, payloadJson: string): SyncOutboxTask {
  return {
    taskId: util.generateRandomUUID(),
    opType: operation,
    targetLocalId: item.localUuid,
    payloadJson: payloadJson,
    writeToken: OutboxTokenHelper.generateWriteToken(),
    baseVersion: item.version,
    retryCount: 0,
    nextRetryAt: 0,
    status: 'PENDING',
    lastError: '',
    createdAt: item.updatedAt,
    updatedAt: item.updatedAt
  };
}

export class LibraryRepository {
  private readonly db: RdbHelper;

  constructor(db: RdbHelper) {
    this.db = db;
  }

  async createLocalTestItem(library: ZoteroLibraryIdentity, title: string): Promise<ZoteroItemRecord> {
    const data: CreateItemData = { itemType: 'journalArticle', title: title.trim() };
    if (data.title.length === 0) {
      throw new Error('Missing item title');
    }
    const item: ZoteroItemRecord = localItem(library, data);
    await this.db.createItemWithOutbox(item, [pendingTask(item, 'CREATE_ITEM', item.dataJson)]);
    return item;
  }

  async attachLocalPdf(library: ZoteroLibraryIdentity, parentItemKey: string,
    importedFile: ImportedPdfFile): Promise<ZoteroItemRecord> {
    const data: CreateItemData = {
      itemType: 'attachment',
      parentItem: parentItemKey,
      title: importedFile.filename,
      filename: importedFile.filename,
      linkMode: 'imported_file',
      contentType: 'application/pdf'
    };
    const item: ZoteroItemRecord = localItem(library, data);
    const file: AttachmentFileRecord = {
      libraryType: library.libraryType,
      libraryId: library.libraryId,
      attachmentKey: item.itemKey,
      localPath: importedFile.localPath,
      filename: importedFile.filename,
      md5: importedFile.md5,
      filesize: importedFile.filesize,
      mtime: importedFile.mtime,
      syncState: 'LOCAL_ONLY'
    };
    const upload: UploadFileData = { attachmentKey: item.itemKey };
    const tasks: SyncOutboxTask[] = [
      pendingTask(item, 'CREATE_ITEM', item.dataJson),
      pendingTask(item, 'UPLOAD_FILE', JSON.stringify(upload))
    ];
    await this.db.createItemWithOutbox(item, tasks, file);
    return item;
  }

  async listTopLevelItems(library: ZoteroLibraryIdentity, keyword?: string): Promise<ZoteroItemRecord[]> {
    return this.db.listItems(library, keyword, true);
  }

  async getPdfAttachments(library: ZoteroLibraryIdentity, parentKey: string): Promise<ZoteroItemRecord[]> {
    const items: ZoteroItemRecord[] = await this.db.listAttachmentsForParent(library, parentKey);
    return items.filter((item: ZoteroItemRecord): boolean => {
      const data: CreateItemData = JSON.parse(item.dataJson) as CreateItemData;
      if (data.contentType) {
        return data.contentType.toLowerCase() === 'application/pdf';
      }
      return (data.filename ?? item.title).toLowerCase().endsWith('.pdf');
    });
  }
}

import { util } from '@kit.ArkTS';
import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { SyncStorageAdapter } from '../model/SyncContracts';
import { OutboxOpType, OutboxStatus, SyncOutboxTask } from '../model/SyncOutboxModels';
import {
  AttachmentFileRecord, AttachmentSyncState, LocalInkStroke,
  ZoteroItemRecord, ZoteroLibraryIdentity, ZoteroLibraryType
} from '../model/ZoteroModels';

const DB_CONFIG: relationalStore.StoreConfig = {
  name: 'zoteropad.db',
  securityLevel: relationalStore.SecurityLevel.S2
};

const CREATE_INK_SQL: string = `CREATE TABLE IF NOT EXISTS ink_strokes_local (
    stroke_id TEXT NOT NULL,
    library_type TEXT NOT NULL,
    library_id TEXT NOT NULL,
    annotation_local_id TEXT NOT NULL,
    attachment_key TEXT NOT NULL,
    page_index INTEGER NOT NULL,
    raw_points_json TEXT NOT NULL,
    adjusted_points_json TEXT NOT NULL,
    width_pt REAL NOT NULL,
    color_hex TEXT NOT NULL,
    is_beautified INTEGER NOT NULL DEFAULT 0,
    deleted INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (library_type, library_id, stroke_id)
  )`;

const CREATE_SQLS: string[] = [
  `CREATE TABLE IF NOT EXISTS zotero_items (
    library_type TEXT NOT NULL,
    library_id TEXT NOT NULL,
    item_key TEXT NOT NULL,
    local_uuid TEXT NOT NULL,
    parent_key TEXT,
    item_type TEXT NOT NULL,
    title TEXT NOT NULL DEFAULT '',
    version INTEGER NOT NULL DEFAULT 0,
    data_json TEXT NOT NULL,
    deleted INTEGER NOT NULL DEFAULT 0,
    dirty INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (library_type, library_id, item_key)
  )`,
  `CREATE TABLE IF NOT EXISTS attachment_files (
    library_type TEXT NOT NULL,
    library_id TEXT NOT NULL,
    attachment_key TEXT NOT NULL,
    local_path TEXT NOT NULL,
    filename TEXT NOT NULL DEFAULT '',
    md5 TEXT NOT NULL,
    filesize INTEGER NOT NULL,
    mtime INTEGER NOT NULL,
    sync_state TEXT NOT NULL,
    PRIMARY KEY (library_type, library_id, attachment_key)
  )`,
  CREATE_INK_SQL,
  `CREATE TABLE IF NOT EXISTS sync_outbox (
    task_id TEXT PRIMARY KEY,
    library_type TEXT NOT NULL,
    library_id TEXT NOT NULL,
    op_type TEXT NOT NULL,
    target_local_id TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    write_token TEXT NOT NULL,
    base_version INTEGER NOT NULL DEFAULT 0,
    retry_count INTEGER NOT NULL DEFAULT 0,
    next_retry_at INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL,
    last_error TEXT NOT NULL DEFAULT '',
    created_at INTEGER NOT NULL,
    updated_at INTEGER NOT NULL
  )`,
  `CREATE TABLE IF NOT EXISTS sync_meta (
    library_type TEXT NOT NULL,
    library_id TEXT NOT NULL,
    last_modified_version INTEGER NOT NULL DEFAULT 0,
    last_sync_time INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (library_type, library_id)
  )`,
  'CREATE INDEX IF NOT EXISTS items_parent ON zotero_items(library_type, library_id, parent_key, item_type)',
  'CREATE INDEX IF NOT EXISTS items_uuid ON zotero_items(library_type, library_id, local_uuid)',
  'CREATE INDEX IF NOT EXISTS outbox_due ON sync_outbox(library_type, library_id, status, next_retry_at)'
];

interface ColumnInfo {
  name: string;
  primary: boolean;
}

interface ItemData {
  itemType?: string;
  md5?: string;
  title?: string;
  parentItem?: string;
  attachmentKey?: string;
}

function rows<T>(resultSet: relationalStore.ResultSet, read: (row: relationalStore.ResultSet) => T): T[] {
  try {
    const values: T[] = [];
    while (resultSet.goToNextRow()) {
      values.push(read(resultSet));
    }
    return values;
  } finally {
    resultSet.close();
  }
}

function str(row: relationalStore.ResultSet, name: string): string {
  const index: number = row.getColumnIndex(name);
  return row.isColumnNull(index) ? '' : row.getString(index);
}

function num(row: relationalStore.ResultSet, name: string): number {
  return row.getLong(row.getColumnIndex(name));
}

function readColumn(row: relationalStore.ResultSet): ColumnInfo {
  return { name: str(row, 'name'), primary: num(row, 'pk') > 0 };
}

function checkInsert(rowId: number): void {
  if (rowId === -1) {
    throw new Error('Database insert failed');
  }
}

function readItem(row: relationalStore.ResultSet): ZoteroItemRecord {
  return {
    libraryType: str(row, 'library_type') as ZoteroLibraryType,
    libraryId: str(row, 'library_id'),
    itemKey: str(row, 'item_key'),
    localUuid: str(row, 'local_uuid'),
    parentKey: str(row, 'parent_key'),
    itemType: str(row, 'item_type'),
    title: str(row, 'title'),
    version: num(row, 'version'),
    dataJson: str(row, 'data_json'),
    deleted: num(row, 'deleted') !== 0,
    dirty: num(row, 'dirty') !== 0,
    updatedAt: num(row, 'updated_at')
  };
}

function readFile(row: relationalStore.ResultSet): AttachmentFileRecord {
  return {
    libraryType: str(row, 'library_type') as ZoteroLibraryType,
    libraryId: str(row, 'library_id'),
    attachmentKey: str(row, 'attachment_key'),
    localPath: str(row, 'local_path'),
    filename: str(row, 'filename'),
    md5: str(row, 'md5'),
    filesize: num(row, 'filesize'),
    mtime: num(row, 'mtime'),
    syncState: str(row, 'sync_state') as AttachmentSyncState
  };
}

function readTask(row: relationalStore.ResultSet): SyncOutboxTask {
  return {
    taskId: str(row, 'task_id'),
    opType: str(row, 'op_type') as OutboxOpType,
    targetLocalId: str(row, 'target_local_id'),
    payloadJson: str(row, 'payload_json'),
    writeToken: str(row, 'write_token'),
    baseVersion: num(row, 'base_version'),
    retryCount: num(row, 'retry_count'),
    nextRetryAt: num(row, 'next_retry_at'),
    status: str(row, 'status') as OutboxStatus,
    lastError: str(row, 'last_error'),
    createdAt: num(row, 'created_at'),
    updatedAt: num(row, 'updated_at')
  };
}

function readStroke(row: relationalStore.ResultSet): LocalInkStroke {
  return {
    strokeId: str(row, 'stroke_id'),
    annotationLocalId: str(row, 'annotation_local_id'),
    attachmentKey: str(row, 'attachment_key'),
    pageIndex: num(row, 'page_index'),
    rawPointsFlat: JSON.parse(str(row, 'raw_points_json')) as number[],
    adjustedPointsFlat: JSON.parse(str(row, 'adjusted_points_json')) as number[],
    widthPt: row.getDouble(row.getColumnIndex('width_pt')),
    colorHex: str(row, 'color_hex'),
    isBeautified: num(row, 'is_beautified') !== 0,
    deleted: num(row, 'deleted') !== 0,
    createdAt: num(row, 'created_at')
  };
}

function itemValues(record: ZoteroItemRecord): relationalStore.ValuesBucket {
  return {
    library_type: record.libraryType,
    library_id: record.libraryId,
    item_key: record.itemKey,
    local_uuid: record.localUuid,
    parent_key: record.parentKey,
    item_type: record.itemType,
    title: record.title,
    version: record.version,
    data_json: record.dataJson,
    deleted: record.deleted ? 1 : 0,
    dirty: record.dirty ? 1 : 0,
    updated_at: record.updatedAt
  };
}

function fileValues(record: AttachmentFileRecord): relationalStore.ValuesBucket {
  return {
    library_type: record.libraryType,
    library_id: record.libraryId,
    attachment_key: record.attachmentKey,
    local_path: record.localPath,
    filename: record.filename,
    md5: record.md5,
    filesize: record.filesize,
    mtime: record.mtime,
    sync_state: record.syncState
  };
}

function taskValues(type: ZoteroLibraryType, id: string, task: SyncOutboxTask): relationalStore.ValuesBucket {
  return {
    task_id: task.taskId,
    library_type: type,
    library_id: id,
    op_type: task.opType,
    target_local_id: task.targetLocalId,
    payload_json: task.payloadJson,
    write_token: task.writeToken,
    base_version: task.baseVersion,
    retry_count: task.retryCount,
    next_retry_at: task.nextRetryAt,
    status: task.status,
    last_error: task.lastError,
    created_at: task.createdAt,
    updated_at: task.updatedAt
  };
}

function strokeValues(library: ZoteroLibraryIdentity, stroke: LocalInkStroke, annotationId: string,
  attachmentKey: string): relationalStore.ValuesBucket {
  return {
    library_type: library.libraryType,
    library_id: library.libraryId,
    stroke_id: stroke.strokeId,
    annotation_local_id: annotationId,
    attachment_key: attachmentKey,
    page_index: stroke.pageIndex,
    raw_points_json: JSON.stringify(stroke.rawPointsFlat),
    adjusted_points_json: JSON.stringify(stroke.adjustedPointsFlat),
    width_pt: stroke.widthPt,
    color_hex: stroke.colorHex,
    is_beautified: stroke.isBeautified ? 1 : 0,
    deleted: stroke.deleted ? 1 : 0,
    created_at: stroke.createdAt
  };
}

async function inTransaction(store: relationalStore.RdbStore,
  work: (tx: relationalStore.Transaction) => Promise<void>): Promise<void> {
  const options: relationalStore.TransactionOptions = { transactionType: relationalStore.TransactionType.IMMEDIATE };
  const tx: relationalStore.Transaction = await store.createTransaction(options);
  try {
    await work(tx);
    await tx.commit();
  } catch (error) {
    await tx.rollback();
    throw error as Error;
  }
}

async function prepareSchema(tx: relationalStore.Transaction): Promise<void> {
  for (let i: number = 0; i < CREATE_SQLS.length; i++) {
    await tx.execute(CREATE_SQLS[i]);
  }
  const items: ColumnInfo[] = rows<ColumnInfo>(await tx.querySql('PRAGMA table_info(zotero_items)'), readColumn);
  if (!items.some((column: ColumnInfo): boolean => column.name === 'title')) {
    await tx.execute("ALTER TABLE zotero_items ADD COLUMN title TEXT NOT NULL DEFAULT ''");
    const oldItems: ZoteroItemRecord[] = rows<ZoteroItemRecord>(await tx.querySql('SELECT * FROM zotero_items'), readItem);
    for (let i: number = 0; i < oldItems.length; i++) {
      const item: ZoteroItemRecord = oldItems[i];
      let title: string = '';
      try {
        const data: ItemData = JSON.parse(item.dataJson) as ItemData;
        title = data.title ?? '';
      } catch {
        // Keep malformed legacy JSON available for recovery without blocking startup.
        continue;
      }
      await tx.execute('UPDATE zotero_items SET title=? WHERE library_type=? AND library_id=? AND item_key=?',
        [title, item.libraryType, item.libraryId, item.itemKey]);
    }
  }
  const files: ColumnInfo[] = rows<ColumnInfo>(await tx.querySql('PRAGMA table_info(attachment_files)'), readColumn);
  if (!files.some((column: ColumnInfo): boolean => column.name === 'filename')) {
    await tx.execute("ALTER TABLE attachment_files ADD COLUMN filename TEXT NOT NULL DEFAULT ''");
    const oldFiles: AttachmentFileRecord[] = rows<AttachmentFileRecord>(
      await tx.querySql('SELECT * FROM attachment_files'), readFile);
    for (let i: number = 0; i < oldFiles.length; i++) {
      const file: AttachmentFileRecord = oldFiles[i];
      await tx.execute('UPDATE attachment_files SET filename=? WHERE library_type=? AND library_id=? AND attachment_key=?',
        [file.localPath.substring(file.localPath.lastIndexOf('/') + 1), file.libraryType, file.libraryId, file.attachmentKey]);
    }
  }
  const ink: ColumnInfo[] = rows<ColumnInfo>(await tx.querySql('PRAGMA table_info(ink_strokes_local)'), readColumn);
  if (!ink.some((column: ColumnInfo): boolean => column.name === 'library_id' && column.primary)) {
    await tx.execute('ALTER TABLE ink_strokes_local RENAME TO ink_strokes_legacy');
    await tx.execute(CREATE_INK_SQL);
    await tx.execute('INSERT INTO ink_strokes_local SELECT * FROM ink_strokes_legacy');
    await tx.execute('DROP TABLE ink_strokes_legacy');
  }
}

export class RdbHelper implements SyncStorageAdapter {
  private store: relationalStore.RdbStore | undefined = undefined;

  private readonly checkWrite?: (library: ZoteroLibraryIdentity) => Promise<void>;

  constructor(checkWrite?: (library: ZoteroLibraryIdentity) => Promise<void>) {
    this.checkWrite = checkWrite;
  }

  async init(context: common.Context): Promise<void> {
    if (this.store !== undefined) {
      return;
    }
    const store: relationalStore.RdbStore = await relationalStore.getRdbStore(context, DB_CONFIG);
    await inTransaction(store, prepareSchema);
    this.store = store;
  }

  private requireStore(): relationalStore.RdbStore {
    if (this.store === undefined) {
      throw new Error('RdbHelper not initialized');
    }
    return this.store;
  }

  async createItemWithOutbox(item: ZoteroItemRecord, tasks: SyncOutboxTask[], file?: AttachmentFileRecord): Promise<void> {
    await this.insertLocalItem(item, tasks, [], file);
  }

  async saveAnnotationAtomically(library: ZoteroLibraryIdentity, attachmentKeyOrLocalUuid: string,
    annotationPayloadJson: string, strokes: LocalInkStroke[], writeToken: string): Promise<void> {
    if (!attachmentKeyOrLocalUuid || !writeToken || strokes.length === 0) {
      throw new Error('Missing annotation data');
    }
    const uuid: string = strokes[0].annotationLocalId || util.generateRandomUUID();
    const now: number = Date.now();
    const item: ZoteroItemRecord = {
      libraryType: library.libraryType, libraryId: library.libraryId, itemKey: uuid, localUuid: uuid,
      parentKey: attachmentKeyOrLocalUuid, itemType: 'annotation', title: '', version: 0,
      dataJson: annotationPayloadJson, deleted: false, dirty: true, updatedAt: now
    };
    const task: SyncOutboxTask = {
      taskId: util.generateRandomUUID(), opType: 'CREATE_ANNOTATION', targetLocalId: uuid,
      payloadJson: annotationPayloadJson, writeToken: writeToken, baseVersion: 0, retryCount: 0,
      nextRetryAt: 0, status: 'PENDING', lastError: '', createdAt: now, updatedAt: now
    };
    await this.insertLocalItem(item, [task], strokes);
  }

  private async insertLocalItem(item: ZoteroItemRecord, tasks: SyncOutboxTask[], strokes: LocalInkStroke[],
    file?: AttachmentFileRecord): Promise<void> {
    const library: ZoteroLibraryIdentity = { libraryType: item.libraryType, libraryId: item.libraryId };
    await this.checkWrite?.(library);
    await inTransaction(this.requireStore(), async (tx: relationalStore.Transaction): Promise<void> => {
      if (item.itemType === 'annotation') {
        // The reader may still hold the pre-sync UUID. Resolve under the same writer lock as rebind.
        const keys: string[] = rows<string>(await tx.querySql(
          `SELECT item_key FROM zotero_items WHERE library_type=? AND library_id=? AND item_type='attachment'
            AND deleted=0 AND (item_key=? OR local_uuid=?)`,
          [item.libraryType, item.libraryId, item.parentKey, item.parentKey]),
          (row: relationalStore.ResultSet): string => row.getString(0));
        const data: ItemData = JSON.parse(item.dataJson) as ItemData;
        if (keys.length !== 1 || !data || data.itemType !== 'annotation' || tasks.length !== 1 ||
          tasks[0].opType !== 'CREATE_ANNOTATION' || tasks[0].targetLocalId !== item.localUuid) {
          throw new Error('Invalid annotation or unavailable attachment');
        }
        data.parentItem = keys[0];
        item.parentKey = keys[0];
        item.dataJson = JSON.stringify(data);
        tasks[0].payloadJson = item.dataJson;
      }
      if (file !== undefined) {
        if (file.libraryType !== item.libraryType || file.libraryId !== item.libraryId || file.attachmentKey !== item.itemKey) {
          throw new Error('Attachment identity mismatch');
        }
        const parents: ZoteroItemRecord[] = rows<ZoteroItemRecord>(await tx.querySql(
          'SELECT * FROM zotero_items WHERE library_type=? AND library_id=? AND item_key=? AND deleted=0',
          [item.libraryType, item.libraryId, item.parentKey]), readItem);
        if (parents.length === 0) {
          throw new Error('Parent item not found in this library');
        }
        checkInsert(await tx.insert('attachment_files', fileValues(file)));
      }
      checkInsert(await tx.insert('zotero_items', itemValues(item)));
      for (let i: number = 0; i < strokes.length; i++) {
        const stroke: LocalInkStroke = strokes[i];
        if (!stroke.strokeId || (stroke.annotationLocalId && stroke.annotationLocalId !== item.localUuid)) {
          throw new Error('Mismatched annotation stroke');
        }
        checkInsert(await tx.insert('ink_strokes_local', strokeValues(library, stroke, item.localUuid, item.parentKey)));
      }
      for (let i: number = 0; i < tasks.length; i++) {
        checkInsert(await tx.insert('sync_outbox', taskValues(item.libraryType, item.libraryId, tasks[i])));
      }
    });
  }

  async enqueueOutbox(libraryType: ZoteroLibraryType, libraryId: string, task: SyncOutboxTask): Promise<void> {
    const library: ZoteroLibraryIdentity = { libraryType: libraryType, libraryId: libraryId };
    await this.checkWrite?.(library);
    checkInsert(await this.requireStore().insert('sync_outbox', taskValues(libraryType, libraryId, task)));
  }

  async recoverInFlightTasks(library: ZoteroLibraryIdentity, nowMs: number): Promise<number> {
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('sync_outbox');
    predicates.equalTo('library_type', library.libraryType).equalTo('library_id', library.libraryId)
      .equalTo('status', 'IN_FLIGHT');
    const values: relationalStore.ValuesBucket = {
      status: 'PENDING', next_retry_at: nowMs, updated_at: nowMs, last_error: ''
    };
    return await this.requireStore().update(values, predicates);
  }

  async listDueOutboxTasks(library: ZoteroLibraryIdentity, nowMs: number, limit: number): Promise<SyncOutboxTask[]> {
    if (!Number.isInteger(limit) || limit <= 0) {
      return [];
    }
    // Do not hand a worker a stale local key in the same batch as its prerequisite create.
    const sql: string = `SELECT q.* FROM sync_outbox q
      WHERE q.library_type=? AND q.library_id=? AND q.status IN ('PENDING','FAILED') AND q.next_retry_at<=?
      AND (q.op_type!='CREATE_ANNOTATION' OR EXISTS (
        SELECT 1 FROM zotero_items a JOIN attachment_files f
          ON f.library_type=a.library_type AND f.library_id=a.library_id AND f.attachment_key=a.parent_key
        WHERE a.library_type=q.library_type AND a.library_id=q.library_id AND a.local_uuid=q.target_local_id
          AND a.item_type='annotation' AND a.deleted=0 AND f.sync_state IN ('SYNCED','DOWNLOADED')
      ))
      AND NOT EXISTS (
        SELECT 1 FROM zotero_items target JOIN zotero_items dependency
          ON dependency.library_type=target.library_type AND dependency.library_id=target.library_id
          AND dependency.item_key=CASE WHEN q.op_type='UPLOAD_FILE' THEN target.item_key ELSE target.parent_key END
        WHERE target.library_type=q.library_type AND target.library_id=q.library_id
          AND target.local_uuid=q.target_local_id
          AND (target.deleted=1 OR dependency.deleted=1 OR (dependency.version=0 AND dependency.dirty=1))
      )
      ORDER BY q.created_at, q.rowid LIMIT ?`;
    return rows<SyncOutboxTask>(await this.requireStore().querySql(sql,
      [library.libraryType, library.libraryId, nowMs, limit]), readTask);
  }

  async updateOutboxStatus(taskId: string, status: OutboxStatus, retryCount: number,
    nextRetryAt: number, lastError: string): Promise<void> {
    await this.requireStore().executeSql(`UPDATE sync_outbox SET status=?, retry_count=?, next_retry_at=?,
      last_error=?, updated_at=? WHERE task_id=?`, [status, retryCount, nextRetryAt, lastError, Date.now(), taskId]);
  }

  async rebindLocalItemKey(library: ZoteroLibraryIdentity, localUuid: string, remoteItemKey: string,
    remoteVersion: number, outboxTaskId?: string): Promise<void> {
    const type: ZoteroLibraryType = library.libraryType;
    const id: string = library.libraryId;
    if (localUuid.length === 0 || remoteItemKey.length === 0) {
      throw new Error('Missing item identity');
    }
    await inTransaction(this.requireStore(), async (tx: relationalStore.Transaction): Promise<void> => {
      const keys: string[] = rows<string>(await tx.querySql(
        'SELECT item_key FROM zotero_items WHERE library_type=? AND library_id=? AND local_uuid=?',
        [type, id, localUuid]), (row: relationalStore.ResultSet): string => row.getString(0));
      if (keys.length !== 1) {
        throw new Error('Expected a unique local item in this library');
      }
      const oldKey: string = keys[0];
      await tx.execute(`UPDATE zotero_items SET item_key=?, version=?, dirty=0, updated_at=?
        WHERE library_type=? AND library_id=? AND item_key=?`,
        [remoteItemKey, remoteVersion, Date.now(), type, id, oldKey]);
      if (outboxTaskId !== undefined) {
        const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('sync_outbox');
        predicates.equalTo('task_id', outboxTaskId).equalTo('library_type', type).equalTo('library_id', id)
          .equalTo('target_local_id', localUuid).in('op_type', ['CREATE_ITEM', 'CREATE_ANNOTATION']);
        const values: relationalStore.ValuesBucket = {
          status: 'SYNCED', next_retry_at: 0, last_error: '', updated_at: Date.now()
        };
        if (await tx.update(values, predicates) !== 1) {
          throw new Error('Missing create task for item rebind');
        }
      }
      if (oldKey === remoteItemKey) {
        return;
      }
      await tx.execute(`UPDATE attachment_files SET attachment_key=?
        WHERE library_type=? AND library_id=? AND attachment_key=?`, [remoteItemKey, type, id, oldKey]);
      await tx.execute(`UPDATE ink_strokes_local SET attachment_key=?
        WHERE library_type=? AND library_id=? AND attachment_key=?`, [remoteItemKey, type, id, oldKey]);
      const children: ZoteroItemRecord[] = rows<ZoteroItemRecord>(await tx.querySql(
        'SELECT * FROM zotero_items WHERE library_type=? AND library_id=? AND parent_key=?',
        [type, id, oldKey]), readItem);
      for (let i: number = 0; i < children.length; i++) {
        const child: ZoteroItemRecord = children[i];
        const data: ItemData = JSON.parse(child.dataJson) as ItemData;
        data.parentItem = remoteItemKey;
        await tx.execute(`UPDATE zotero_items SET parent_key=?, data_json=?
          WHERE library_type=? AND library_id=? AND item_key=?`,
          [remoteItemKey, JSON.stringify(data), type, id, child.itemKey]);
      }

      // Rewrite only reference fields. Titles, comments and idempotency tokens must stay intact.
      const tasks: SyncOutboxTask[] = rows<SyncOutboxTask>(await tx.querySql(
        `SELECT * FROM sync_outbox WHERE library_type=? AND library_id=? AND status!='SYNCED'
          AND instr(payload_json,?)>0`, [type, id, oldKey]), readTask);
      for (let i: number = 0; i < tasks.length; i++) {
        const task: SyncOutboxTask = tasks[i];
        const payload: ItemData = JSON.parse(task.payloadJson) as ItemData;
        if (payload.parentItem !== oldKey && payload.attachmentKey !== oldKey) {
          continue;
        }
        if (payload.parentItem === oldKey) {
          payload.parentItem = remoteItemKey;
        }
        if (payload.attachmentKey === oldKey) {
          payload.attachmentKey = remoteItemKey;
        }
        await tx.execute(`UPDATE sync_outbox SET payload_json=?, updated_at=?
          WHERE library_type=? AND library_id=? AND task_id=?`,
          [JSON.stringify(payload), Date.now(), type, id, task.taskId]);
      }
    });
  }

  async upsertItem(record: ZoteroItemRecord): Promise<void> {
    // A pull may use the remote key as localUuid. Keep the original UUID on conflict.
    await inTransaction(this.requireStore(), async (tx: relationalStore.Transaction): Promise<void> => {
      await tx.execute(`INSERT INTO zotero_items
        (library_type,library_id,item_key,local_uuid,parent_key,item_type,title,version,data_json,deleted,dirty,updated_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(library_type,library_id,item_key) DO UPDATE SET
          parent_key=excluded.parent_key, item_type=excluded.item_type, title=excluded.title, version=excluded.version,
          data_json=excluded.data_json, deleted=excluded.deleted, dirty=excluded.dirty, updated_at=excluded.updated_at`,
        [record.libraryType, record.libraryId, record.itemKey, record.localUuid, record.parentKey, record.itemType,
          record.title, record.version, record.dataJson, record.deleted ? 1 : 0, record.dirty ? 1 : 0, record.updatedAt]);
      if (record.itemType === 'attachment' && !record.dirty) {
        const data: ItemData = JSON.parse(record.dataJson) as ItemData;
        if (typeof data.md5 === 'string' && data.md5.length > 0) {
          // A pending local upload is the user's source file, never invalidate it as a cache.
          await tx.execute(`UPDATE attachment_files SET sync_state='LOCAL_ONLY', local_path=''
            WHERE library_type=? AND library_id=? AND attachment_key=? AND lower(md5)<>lower(?)
              AND sync_state IN ('SYNCED','DOWNLOADED')`,
            [record.libraryType, record.libraryId, record.itemKey, data.md5]);
        }
      }
    });
  }

  async markItemsDeleted(library: ZoteroLibraryIdentity, itemKeys: string[]): Promise<void> {
    if (itemKeys.length === 0) {
      return;
    }
    await inTransaction(this.requireStore(), async (tx: relationalStore.Transaction): Promise<void> => {
      const now: number = Date.now();
      for (let i: number = 0; i < itemKeys.length; i += 500) {
        const batch: string[] = itemKeys.slice(i, i + 500);
        const placeholders: string = batch.map((): string => '?').join(',');
        const args: relationalStore.ValueType[] = [now, library.libraryType, library.libraryId];
        args.push(...batch);
        await tx.execute(`UPDATE zotero_items SET deleted=1, updated_at=?
          WHERE library_type=? AND library_id=? AND item_key IN (${placeholders})`, args);
      }
    });
  }

  async getAttachmentFile(library: ZoteroLibraryIdentity, attachmentKey: string): Promise<AttachmentFileRecord | undefined> {
    const files: AttachmentFileRecord[] = rows<AttachmentFileRecord>(await this.requireStore().querySql(
      'SELECT * FROM attachment_files WHERE library_type=? AND library_id=? AND attachment_key=?',
      [library.libraryType, library.libraryId, attachmentKey]), readFile);
    return files[0];
  }

  async upsertAttachmentFile(record: AttachmentFileRecord): Promise<void> {
    checkInsert(await this.requireStore().insert('attachment_files', fileValues(record),
      relationalStore.ConflictResolution.ON_CONFLICT_REPLACE));
  }

  async updateAttachmentSyncState(library: ZoteroLibraryIdentity, attachmentKey: string,
    syncState: AttachmentSyncState, md5?: string): Promise<void> {
    await this.requireStore().executeSql(`UPDATE attachment_files SET sync_state=?, md5=COALESCE(?,md5)
      WHERE library_type=? AND library_id=? AND attachment_key=?`,
      [syncState, md5 ?? null, library.libraryType, library.libraryId, attachmentKey]);
  }

  async getLastModifiedVersion(library: ZoteroLibraryIdentity): Promise<number> {
    const versions: number[] = rows<number>(await this.requireStore().querySql(
      'SELECT last_modified_version FROM sync_meta WHERE library_type=? AND library_id=?',
      [library.libraryType, library.libraryId]), (row: relationalStore.ResultSet): number => row.getLong(0));
    return versions.length === 0 ? 0 : versions[0];
  }

  async setLastModifiedVersion(library: ZoteroLibraryIdentity, version: number, syncTimeMs: number): Promise<void> {
    const values: relationalStore.ValuesBucket = {
      library_type: library.libraryType,
      library_id: library.libraryId,
      last_modified_version: version,
      last_sync_time: syncTimeMs
    };
    checkInsert(await this.requireStore().insert('sync_meta', values, relationalStore.ConflictResolution.ON_CONFLICT_REPLACE));
  }

  async listItems(library: ZoteroLibraryIdentity, keyword?: string,
    topLevelOnly: boolean = false): Promise<ZoteroItemRecord[]> {
    const search: string = keyword?.trim() ?? '';
    const scope: string = topLevelOnly ?
      " AND COALESCE(parent_key,'')='' AND item_type NOT IN ('attachment','annotation')" : '';
    return rows<ZoteroItemRecord>(await this.requireStore().querySql(
      `SELECT * FROM zotero_items WHERE library_type=? AND library_id=? AND deleted=0${scope}
        AND instr(lower(title), lower(?))>0 ORDER BY updated_at DESC, item_key`,
      [library.libraryType, library.libraryId, search]), readItem);
  }

  private async children(library: ZoteroLibraryIdentity, parentKey: string, type: string): Promise<ZoteroItemRecord[]> {
    return rows<ZoteroItemRecord>(await this.requireStore().querySql(
      `SELECT * FROM zotero_items WHERE library_type=? AND library_id=? AND parent_key=? AND item_type=?
        AND deleted=0 ORDER BY updated_at DESC, item_key`, [library.libraryType, library.libraryId, parentKey, type]),
      readItem);
  }

  async listAttachmentsForParent(library: ZoteroLibraryIdentity, parentKey: string): Promise<ZoteroItemRecord[]> {
    return this.children(library, parentKey, 'attachment');
  }

  async listAnnotationsForAttachment(library: ZoteroLibraryIdentity, attachmentKey: string): Promise<ZoteroItemRecord[]> {
    return this.children(library, attachmentKey, 'annotation');
  }

  async saveLocalInkStroke(library: ZoteroLibraryIdentity, stroke: LocalInkStroke): Promise<void> {
    await this.checkWrite?.(library);
    const values: relationalStore.ValuesBucket = strokeValues(library, stroke, stroke.annotationLocalId, stroke.attachmentKey);
    checkInsert(await this.requireStore().insert('ink_strokes_local', values,
      relationalStore.ConflictResolution.ON_CONFLICT_REPLACE));
  }

  async listLocalInkStrokes(library: ZoteroLibraryIdentity, attachmentKey: string,
    pageIndex?: number): Promise<LocalInkStroke[]> {
    return rows<LocalInkStroke>(await this.requireStore().querySql(
      `SELECT * FROM ink_strokes_local WHERE library_type=? AND library_id=? AND attachment_key=? AND deleted=0
        AND page_index=COALESCE(?,page_index) ORDER BY created_at, stroke_id`,
      [library.libraryType, library.libraryId, attachmentKey, pageIndex ?? null]), readStroke);
  }
}

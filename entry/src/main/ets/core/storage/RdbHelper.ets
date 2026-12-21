import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { OutboxStatus, SyncOutboxTask } from '../model/SyncOutboxModels';
import { ZoteroLibraryType } from '../model/ZoteroModels';

const DB_CONFIG: relationalStore.StoreConfig = {
  name: 'zoteropad.db',
  securityLevel: relationalStore.SecurityLevel.S2
};

const CREATE_SQLS: string[] = [
  `CREATE TABLE IF NOT EXISTS zotero_items (
    library_type TEXT NOT NULL,
    library_id TEXT NOT NULL,
    item_key TEXT NOT NULL,
    local_uuid TEXT NOT NULL,
    parent_key TEXT,
    item_type TEXT NOT NULL,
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
    md5 TEXT NOT NULL,
    filesize INTEGER NOT NULL,
    mtime INTEGER NOT NULL,
    sync_state TEXT NOT NULL,
    PRIMARY KEY (library_type, library_id, attachment_key)
  )`,
  `CREATE TABLE IF NOT EXISTS ink_strokes_local (
    stroke_id TEXT PRIMARY KEY,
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
    created_at INTEGER NOT NULL
  )`,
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
  )`
];

export class RdbHelper {
  private store: relationalStore.RdbStore | undefined = undefined;

  async init(context: common.Context): Promise<void> {
    if (this.store !== undefined) {
      return;
    }
    const rdb = await relationalStore.getRdbStore(context, DB_CONFIG);
    for (let i = 0; i < CREATE_SQLS.length; i++) {
      await rdb.executeSql(CREATE_SQLS[i]);
    }
    this.store = rdb;
  }

  private requireStore(): relationalStore.RdbStore {
    if (this.store === undefined) {
      throw new Error('RdbHelper not initialized');
    }
    return this.store;
  }

  async enqueueOutbox(libraryType: ZoteroLibraryType, libraryId: string, task: SyncOutboxTask): Promise<void> {
    const rdb = this.requireStore();
    const bucket: relationalStore.ValuesBucket = {
      task_id: task.taskId,
      library_type: libraryType,
      library_id: libraryId,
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
    await rdb.insert('sync_outbox', bucket);
  }

  async updateOutboxStatus(
    taskId: string,
    status: OutboxStatus,
    retryCount: number,
    nextRetryAt: number,
    lastError: string
  ): Promise<void> {
    const rdb = this.requireStore();
    const predicates = new relationalStore.RdbPredicates('sync_outbox');
    predicates.equalTo('task_id', taskId);
    const bucket: relationalStore.ValuesBucket = {
      status,
      retry_count: retryCount,
      next_retry_at: nextRetryAt,
      last_error: lastError,
      updated_at: Date.now()
    };
    await rdb.update(bucket, predicates);
  }
}

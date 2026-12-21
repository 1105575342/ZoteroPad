import { OutboxStatus, SyncOutboxTask } from './SyncOutboxModels';
import {
  AttachmentFileRecord,
  AttachmentSyncState,
  ZoteroItemRecord,
  ZoteroLibraryIdentity
} from './ZoteroModels';

export interface SyncRunSummary {
  pushedCount: number;
  pulledCount: number;
  conflictCount: number;
  failedCount: number;
  lastError: string;
}

/**
 * Storage contract consumed by SyncEngine and implemented by RdbHelper.
 * Keeps network/sync layer decoupled from SQLite details.
 */
export interface SyncStorageAdapter {
  recoverInFlightTasks(library: ZoteroLibraryIdentity, nowMs: number): Promise<number>;
  listDueOutboxTasks(library: ZoteroLibraryIdentity, nowMs: number, limit: number): Promise<SyncOutboxTask[]>;
  updateOutboxStatus(
    taskId: string,
    status: OutboxStatus,
    retryCount: number,
    nextRetryAt: number,
    lastError: string
  ): Promise<void>;
  rebindLocalItemKey(
    library: ZoteroLibraryIdentity,
    localUuid: string,
    remoteItemKey: string,
    remoteVersion: number,
    outboxTaskId?: string
  ): Promise<void>;
  upsertItem(record: ZoteroItemRecord): Promise<void>;
  markItemsDeleted(library: ZoteroLibraryIdentity, itemKeys: string[]): Promise<void>;
  getAttachmentFile(library: ZoteroLibraryIdentity, attachmentKey: string): Promise<AttachmentFileRecord | undefined>;
  upsertAttachmentFile(record: AttachmentFileRecord): Promise<void>;
  updateAttachmentSyncState(
    library: ZoteroLibraryIdentity,
    attachmentKey: string,
    syncState: AttachmentSyncState,
    md5?: string
  ): Promise<void>;
  getLastModifiedVersion(library: ZoteroLibraryIdentity): Promise<number>;
  setLastModifiedVersion(library: ZoteroLibraryIdentity, version: number, syncTimeMs: number): Promise<void>;
}

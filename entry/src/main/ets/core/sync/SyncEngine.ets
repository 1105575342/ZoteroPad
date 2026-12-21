import { SyncRunSummary, SyncStorageAdapter } from '../model/SyncContracts';
import { OutboxOpType, OutboxStatus, OutboxTokenHelper, SyncOutboxTask } from '../model/SyncOutboxModels';
import { AttachmentFileRecord, ZoteroItemRecord, ZoteroLibraryIdentity } from '../model/ZoteroModels';
import { ZoteroApiClient, ZoteroApiError, ZoteroCreatedItem, ZoteroPullResult } from '../network/ZoteroApiClient';

const PUSH_ORDER: OutboxOpType[] = ['CREATE_ITEM', 'UPLOAD_FILE', 'CREATE_ANNOTATION'];
const BATCH_LIMIT: number = 100;

interface ItemPayload {
  parentItem?: string;
}

interface UploadPayload {
  attachmentKey?: string;
}

function uploadKey(task: SyncOutboxTask): string {
  if (task.payloadJson.length > 0) {
    const payload: UploadPayload = JSON.parse(task.payloadJson) as UploadPayload;
    if (payload && typeof payload.attachmentKey === 'string' && payload.attachmentKey.length > 0) {
      return payload.attachmentKey;
    }
  }
  return task.targetLocalId;
}

function retryable(error: ZoteroApiError): boolean {
  return error.status === 0 || error.status === 408 || error.status === 409 ||
    error.status === 429 || error.status >= 500;
}

// A rebind in storage does not change the tasks already returned by listDueOutboxTasks.
class BatchKeys {
  readonly remote: Map<string, string> = new Map<string, string>();
  readonly local: Map<string, string> = new Map<string, string>();
  readonly blocked: Set<string> = new Set<string>();
  readonly conflicts: Set<string> = new Set<string>();

  bind(localId: string, key: string): void {
    this.remote.set(localId, key);
    this.local.set(key, localId);
  }

  resolve(key: string): string {
    return this.remote.get(key) ?? key;
  }
}

export class SyncEngine {
  private readonly client: ZoteroApiClient;
  private readonly storage: SyncStorageAdapter;

  constructor(client: ZoteroApiClient, storage: SyncStorageAdapter) {
    this.client = client;
    this.storage = storage;
  }

  async syncOnce(library: ZoteroLibraryIdentity, apiKey: string): Promise<SyncRunSummary> {
    return this.run(library, apiKey, true);
  }

  async pullOnly(library: ZoteroLibraryIdentity, apiKey: string): Promise<SyncRunSummary> {
    return this.run(library, apiKey, false);
  }

  private async run(library: ZoteroLibraryIdentity, apiKey: string, push: boolean): Promise<SyncRunSummary> {
    const summary: SyncRunSummary = {
      pushedCount: 0, pulledCount: 0, conflictCount: 0, failedCount: 0, lastError: ''
    };
    const keys: BatchKeys = new BatchKeys();
    try {
      // A read-only run must not even recover or enumerate pending uploads.
      if (!push) {
        await this.pull(library, apiKey, keys, summary);
        return summary;
      }
      const now: number = Date.now();
      await this.storage.recoverInFlightTasks(library, now);
      const attempted: Set<string> = new Set<string>();
      let tasks: SyncOutboxTask[] = await this.storage.listDueOutboxTasks(library, now, BATCH_LIMIT);
      let phase: number = 0;
      while (phase < PUSH_ORDER.length && attempted.size < BATCH_LIMIT) {
        const before: number = summary.pushedCount;
        for (let i: number = 0; i < tasks.length && attempted.size < BATCH_LIMIT; i++) {
          const task: SyncOutboxTask = tasks[i];
          if (task.opType !== PUSH_ORDER[phase] || attempted.has(task.taskId)) {
            continue;
          }
          attempted.add(task.taskId);
          const limited: boolean = await this.pushTask(library, apiKey, task, keys, summary);
          if (limited) {
            // Leave untouched tasks due and avoid another request during Retry-After.
            return summary;
          }
        }
        // Binding a parent unlocks its children. A confirmed upload unlocks its annotations.
        const op: OutboxOpType = PUSH_ORDER[phase];
        const progressed: boolean = summary.pushedCount > before;
        if (op !== 'CREATE_ITEM' || !progressed) {
          phase++;
        }
        if (progressed && phase < PUSH_ORDER.length && attempted.size < BATCH_LIMIT) {
          tasks = await this.storage.listDueOutboxTasks(library, now, BATCH_LIMIT);
        }
      }
      await this.pull(library, apiKey, keys, summary);
    } catch (error) {
      summary.failedCount++;
      summary.lastError = error instanceof ZoteroApiError ? error.message : 'Sync storage error';
    }
    return summary;
  }

  private async pushTask(library: ZoteroLibraryIdentity, apiKey: string, task: SyncOutboxTask,
    keys: BatchKeys, summary: SyncRunSummary): Promise<boolean> {
    await this.storage.updateOutboxStatus(task.taskId, 'IN_FLIGHT', task.retryCount, 0, '');
    let dependency: string = '';
    try {
      if (task.opType === 'UPLOAD_FILE') {
        dependency = keys.resolve(uploadKey(task));
        if (!keys.blocked.has(dependency)) {
          await this.upload(library, apiKey, dependency);
        }
      } else {
        const payload: ItemPayload = JSON.parse(task.payloadJson) as ItemPayload;
        if (payload.parentItem) {
          dependency = keys.resolve(payload.parentItem);
          payload.parentItem = dependency;
        }
        if (!keys.blocked.has(dependency)) {
          const data: string = dependency ? JSON.stringify(payload) : task.payloadJson;
          const created: ZoteroCreatedItem = await this.client.createItem(library, apiKey, data, task.writeToken);
          await this.storage.rebindLocalItemKey(library, task.targetLocalId, created.key, created.version, task.taskId);
          keys.bind(task.targetLocalId, created.key);
        }
      }
    } catch (error) {
      const target: string = task.opType === 'UPLOAD_FILE' && dependency ? dependency : task.targetLocalId;
      keys.blocked.add(target);
      const apiError: ZoteroApiError | undefined = error instanceof ZoteroApiError ? error : undefined;
      if (apiError?.status === 412) {
        keys.conflicts.add(target);
      }
      await this.recordFailure(task, apiError, summary);
      return apiError?.status === 429;
    }

    if (keys.blocked.has(dependency)) {
      keys.blocked.add(task.targetLocalId);
      await this.storage.updateOutboxStatus(task.taskId, 'PENDING', task.retryCount, task.nextRetryAt,
        'Waiting for parent sync');
    } else {
      if (task.opType === 'UPLOAD_FILE') {
        await this.storage.updateOutboxStatus(task.taskId, 'SYNCED', task.retryCount, 0, '');
      }
      summary.pushedCount++;
    }
    return false;
  }

  private async upload(library: ZoteroLibraryIdentity, apiKey: string, key: string): Promise<void> {
    const file: AttachmentFileRecord | undefined = await this.storage.getAttachmentFile(library, key);
    if (!file) {
      throw new Error('Missing local attachment metadata');
    }
    await this.client.uploadAttachmentFile(library, apiKey, key, file.localPath, file.filename,
      file.md5, file.filesize, file.mtime);
    await this.storage.updateAttachmentSyncState(library, key, 'SYNCED', file.md5);
  }

  private async recordFailure(task: SyncOutboxTask, error: ZoteroApiError | undefined,
    summary: SyncRunSummary): Promise<void> {
    let status: OutboxStatus = 'FAILED';
    let retryCount: number = task.retryCount;
    // FAILED is also eligible for listDueOutboxTasks. Permanent failures require explicit requeueing.
    let nextRetryAt: number = Number.MAX_SAFE_INTEGER;
    summary.lastError = error ? error.message : task.opType + ' local data or storage error';
    if (error?.status === 412) {
      status = 'CONFLICT';
      nextRetryAt = 0;
      summary.conflictCount++;
    } else {
      summary.failedCount++;
      if (error && retryable(error)) {
        status = 'PENDING';
        retryCount++;
        const delay: number = OutboxTokenHelper.computeNextRetryDelayMs(retryCount);
        nextRetryAt = Date.now() + Math.max(delay, error.retryAfterSec * 1000);
      }
    }
    await this.storage.updateOutboxStatus(task.taskId, status, retryCount, nextRetryAt, summary.lastError);
  }

  private async pull(library: ZoteroLibraryIdentity, apiKey: string, keys: BatchKeys,
    summary: SyncRunSummary): Promise<void> {
    const since: number = await this.storage.getLastModifiedVersion(library);
    const result: ZoteroPullResult = await this.client.pullItemsSince(library, apiKey, since);
    let skippedConflict: boolean = false;
    for (let i: number = 0; i < result.items.length; i++) {
      const item: ZoteroItemRecord = result.items[i];
      if (keys.conflicts.has(item.itemKey)) {
        skippedConflict = true;
        continue;
      }
      item.localUuid = keys.local.get(item.itemKey) ?? item.localUuid;
      await this.storage.upsertItem(item);
      summary.pulledCount++;
    }
    await this.storage.markItemsDeleted(library, result.deletedItemKeys);
    // Only checkpoint a complete page set, including all local writes.
    if (!skippedConflict) {
      await this.storage.setLastModifiedVersion(library, result.latestVersion, Date.now());
    }
  }
}

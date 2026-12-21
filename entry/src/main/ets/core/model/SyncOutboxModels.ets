export type OutboxOpType =
  | 'CREATE_ITEM'
  | 'UPDATE_ITEM'
  | 'UPLOAD_FILE'
  | 'CREATE_ANNOTATION'
  | 'DELETE_ITEM';

export type OutboxStatus = 'PENDING' | 'IN_FLIGHT' | 'SYNCED' | 'CONFLICT' | 'FAILED';

export interface SyncOutboxTask {
  taskId: string;
  opType: OutboxOpType;
  targetLocalId: string;
  payloadJson: string;
  writeToken: string;
  baseVersion: number;
  retryCount: number;
  nextRetryAt: number;
  status: OutboxStatus;
  lastError: string;
  createdAt: number;
  updatedAt: number;
}

export class OutboxTokenHelper {
  static generateWriteToken(): string {
    const hexChars = '0123456789abcdef';
    let token = '';
    for (let i = 0; i < 32; i++) {
      const idx = Math.floor(Math.random() * 16);
      token += hexChars.charAt(idx);
    }
    return token;
  }

  static computeNextRetryDelayMs(retryCount: number): number {
    const capped = Math.min(Math.max(retryCount, 0), 8);
    return Math.min(1000 * Math.pow(2, capped), 300000);
  }
}

import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import type { ZoteroInkPosition } from './coordinateMath.ts';

export interface ZoteroConfig {
  apiKey: string;
  userId?: string;
  groupId?: string;
  baseUrl?: string;
}

export interface ZoteroWriteResponse {
  successful: Record<string, { key: string; version: number; data: Record<string, unknown> }>;
  unchanged: Record<string, string>;
  failed: Record<string, { code: number; message: string }>;
}

export class ZoteroApiError extends Error {
  readonly stage: string;
  readonly status: number;
  readonly retryAfterSec?: number;

  constructor(stage: string, status: number, detail: string, retryAfterSec?: number) {
    super(`[${stage}] HTTP ${status}: ${detail}`);
    this.stage = stage;
    this.status = status;
    this.retryAfterSec = retryAfterSec;
  }
}

export function generateWriteToken(): string {
  return crypto.randomBytes(16).toString('hex');
}

function parseRetryAfter(res: Response): number | undefined {
  const raw = res.headers.get('Retry-After') ?? res.headers.get('Backoff');
  if (!raw) {
    return undefined;
  }
  const sec = Number(raw);
  return Number.isFinite(sec) && sec > 0 ? sec : undefined;
}

function parseNextLink(linkHeader: string | null): string | undefined {
  if (!linkHeader) {
    return undefined;
  }
  const parts = linkHeader.split(',');
  for (const part of parts) {
    const match = part.match(/<([^>]+)>\s*;\s*rel="next"/i);
    if (match && match[1]) {
      return match[1];
    }
  }
  return undefined;
}

export class ZoteroProbeClient {
  private readonly baseUrl: string;
  private readonly libraryPrefix: string;
  private readonly apiKey: string;

  constructor(config: ZoteroConfig) {
    this.baseUrl = (config.baseUrl ?? 'https://api.zotero.org').replace(/\/+$/, '');
    this.apiKey = config.apiKey;
    if (config.groupId) {
      this.libraryPrefix = `/groups/${config.groupId}`;
    } else if (config.userId) {
      this.libraryPrefix = `/users/${config.userId}`;
    } else {
      throw new Error('Either ZOTERO_TEST_USER_ID or ZOTERO_TEST_GROUP_ID must be set.');
    }
  }

  private headers(extra: Record<string, string> = {}): Record<string, string> {
    return {
      'Zotero-API-Version': '3',
      'Zotero-API-Key': this.apiKey,
      ...extra
    };
  }

  private async postItemCreate(
    stage: string,
    payload: Array<Record<string, unknown>>,
    writeToken: string
  ): Promise<{ key: string; version: number }> {
    const res = await fetch(`${this.baseUrl}${this.libraryPrefix}/items`, {
      method: 'POST',
      headers: this.headers({
        'Content-Type': 'application/json',
        'Zotero-Write-Token': writeToken
      }),
      body: JSON.stringify(payload)
    });

    if (res.status === 412) {
      throw new ZoteroApiError(stage, 412, 'Write token already processed or precondition failed; reconcile before retrying.');
    }
    if (res.status === 429) {
      throw new ZoteroApiError(stage, 429, 'Rate limited by Zotero API', parseRetryAfter(res));
    }
    if (!res.ok) {
      throw new ZoteroApiError(stage, res.status, 'Item creation rejected');
    }

    const body = (await res.json()) as ZoteroWriteResponse;
    const created = body.successful?.['0'];
    if (!created) {
      const failCode = body.failed?.['0']?.code ?? 0;
      throw new ZoteroApiError(stage, failCode || 500, 'Zotero returned failed entry in write response');
    }
    return { key: created.key, version: created.version };
  }

  async createTestJournalItem(title: string, writeToken: string): Promise<{ key: string; version: number }> {
    return this.postItemCreate(
      'createTestJournalItem',
      [
        {
          itemType: 'journalArticle',
          title,
          creators: [{ creatorType: 'author', firstName: 'ZoteroPad', lastName: 'Probe' }],
          tags: [{ tag: 'zoteropad-phase0-probe' }]
        }
      ],
      writeToken
    );
  }

  async createPdfAttachmentItem(
    parentItemKey: string,
    filename: string,
    writeToken: string
  ): Promise<{ key: string; version: number }> {
    return this.postItemCreate(
      'createPdfAttachmentItem',
      [
        {
          itemType: 'attachment',
          parentItem: parentItemKey,
          linkMode: 'imported_file',
          title: filename,
          contentType: 'application/pdf',
          filename,
          tags: []
        }
      ],
      writeToken
    );
  }

  async getItemData(itemKey: string): Promise<{ key: string; version: number; data: Record<string, unknown> }> {
    const res = await fetch(`${this.baseUrl}${this.libraryPrefix}/items/${itemKey}`, {
      method: 'GET',
      headers: this.headers()
    });
    if (!res.ok) {
      throw new ZoteroApiError('getItemData', res.status, 'Failed to fetch item metadata');
    }
    return (await res.json()) as { key: string; version: number; data: Record<string, unknown> };
  }

  async uploadPdfFile(attachmentKey: string, filePath: string): Promise<{ md5: string; status: 'exists' | 'uploaded' }> {
    const fileBuf = await fs.readFile(filePath);
    const stat = await fs.stat(filePath);
    const md5 = crypto.createHash('md5').update(fileBuf).digest('hex');
    const filename = path.basename(filePath);
    const mtime = Math.floor(stat.mtimeMs);

    const authParams = new URLSearchParams({
      md5,
      filename,
      filesize: String(fileBuf.byteLength),
      mtime: String(mtime)
    });

    const authRes = await fetch(`${this.baseUrl}${this.libraryPrefix}/items/${attachmentKey}/file`, {
      method: 'POST',
      headers: this.headers({
        'Content-Type': 'application/x-www-form-urlencoded',
        'If-None-Match': '*'
      }),
      body: authParams.toString()
    });

    if (authRes.status === 412) {
      const existing = await this.getItemData(attachmentKey);
      if (existing.data?.md5 === md5) {
        return { md5, status: 'exists' };
      }
      throw new ZoteroApiError('uploadAuth', 412, 'Attachment already has a different file hash on server');
    }
    if (authRes.status === 429) {
      throw new ZoteroApiError('uploadAuth', 429, 'Rate limited during upload authorization', parseRetryAfter(authRes));
    }
    if (!authRes.ok) {
      throw new ZoteroApiError('uploadAuth', authRes.status, 'Upload authorization failed');
    }

    const authJson = (await authRes.json()) as {
      exists?: number;
      url?: unknown;
      contentType?: unknown;
      prefix?: unknown;
      suffix?: unknown;
      uploadKey?: unknown;
    };

    if (authJson.exists === 1) {
      return { md5, status: 'exists' };
    }

    if (
      typeof authJson.url !== 'string' ||
      typeof authJson.uploadKey !== 'string' ||
      typeof authJson.contentType !== 'string' ||
      typeof authJson.prefix !== 'string' ||
      typeof authJson.suffix !== 'string'
    ) {
      throw new ZoteroApiError('uploadAuth', 502, 'Upload authorization response missing required multipart fields');
    }

    const uploadBody = Buffer.concat([
      Buffer.from(authJson.prefix, 'utf8'),
      fileBuf,
      Buffer.from(authJson.suffix, 'utf8')
    ]);

    const uploadRes = await fetch(authJson.url, {
      method: 'POST',
      headers: {
        'Content-Type': authJson.contentType
      },
      body: uploadBody
    });
    if (uploadRes.status !== 200 && uploadRes.status !== 201 && uploadRes.status !== 204) {
      throw new ZoteroApiError('binaryUpload', uploadRes.status, 'Storage binary upload rejected');
    }

    const regParams = new URLSearchParams({ upload: authJson.uploadKey });
    const regRes = await fetch(`${this.baseUrl}${this.libraryPrefix}/items/${attachmentKey}/file`, {
      method: 'POST',
      headers: this.headers({
        'Content-Type': 'application/x-www-form-urlencoded',
        'If-None-Match': '*'
      }),
      body: regParams.toString()
    });
    if (regRes.status === 429) {
      throw new ZoteroApiError('uploadRegister', 429, 'Rate limited during upload registration', parseRetryAfter(regRes));
    }
    if (regRes.status !== 204) {
      throw new ZoteroApiError('uploadRegister', regRes.status, 'Expected HTTP 204 on upload registration');
    }

    const verified = await this.getItemData(attachmentKey);
    if (verified.data?.md5 !== md5) {
      throw new ZoteroApiError('uploadVerify', 500, 'Registered attachment MD5 does not match local file MD5');
    }

    return { md5, status: 'uploaded' };
  }

  async createInkAnnotation(
    attachmentKey: string,
    position: ZoteroInkPosition,
    options: {
      colorHex: string;
      pageLabel: string;
      sortIndex: string;
      comment?: string;
      writeToken: string;
    }
  ): Promise<{ key: string; version: number }> {
    return this.postItemCreate(
      'createInkAnnotation',
      [
        {
          itemType: 'annotation',
          parentItem: attachmentKey,
          annotationType: 'ink',
          annotationColor: options.colorHex,
          annotationPageLabel: options.pageLabel,
          annotationSortIndex: options.sortIndex,
          annotationPosition: JSON.stringify(position),
          annotationComment: options.comment ?? '',
          tags: [{ tag: 'zoteropad-ink-probe' }]
        }
      ],
      options.writeToken
    );
  }

  async dumpAnnotations(attachmentKey: string): Promise<Array<Record<string, unknown>>> {
    const all: Array<Record<string, unknown>> = [];
    let nextUrl: string | undefined =
      `${this.baseUrl}${this.libraryPrefix}/items/${attachmentKey}/children?itemType=annotation&limit=100`;

    while (nextUrl) {
      const res = await fetch(nextUrl, {
        method: 'GET',
        headers: this.headers()
      });
      if (!res.ok) {
        throw new ZoteroApiError('dumpAnnotations', res.status, 'Failed to list annotations');
      }
      const pageItems = (await res.json()) as Array<Record<string, unknown>>;
      all.push(...pageItems);
      nextUrl = parseNextLink(res.headers.get('Link'));
    }
    return all;
  }
}

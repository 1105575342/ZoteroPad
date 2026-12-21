import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { rcp } from '@kit.RemoteCommunicationKit';
import { http } from '@kit.NetworkKit';
import { ZoteroItemRecord, ZoteroLibraryIdentity } from '../model/ZoteroModels';

const API_ROOT: string = 'https://api.zotero.org';
const FORM_TYPE: string = 'application/x-www-form-urlencoded';
const MAX_RESPONSE_BYTES: number = 100 * 1024 * 1024;

export interface ZoteroKeyIdentity {
  userID: number;
  username: string;
}

export interface ZoteroCreatedItem {
  key: string;
  version: number;
}

export interface ZoteroPullResult {
  items: ZoteroItemRecord[];
  latestVersion: number;
  deletedItemKeys: string[];
}

interface DeletedObjects {
  items: string[];
}

interface WriteFailure {
  code: number;
}

interface WriteResponse {
  successful?: Record<string, ZoteroCreatedItem>;
  failed?: Record<string, WriteFailure>;
}

interface UploadAuthorization {
  exists?: number;
  url: string;
  uploadKey: string;
  contentType: string;
  prefix: string;
  suffix: string;
}

interface ItemData {
  itemType: string;
  parentItem?: string;
  title?: string;
  deleted?: number;
  md5?: string;
}

interface RemoteItem extends ZoteroCreatedItem {
  data: ItemData;
}

// Only fixed stage names and numeric statuses may reach the outbox. Status 0 denotes transport failure.
export class ZoteroApiError extends Error {
  readonly stage: string;
  readonly status: number;
  readonly retryAfterSec: number;

  constructor(stage: string, status: number, retryAfterSec: number = 0) {
    super(status === 0 ? stage + ' network error' : stage + ' HTTP ' + status.toString());
    this.stage = stage;
    this.status = status;
    this.retryAfterSec = retryAfterSec;
  }
}

function itemsUrl(library: ZoteroLibraryIdentity): string {
  return API_ROOT + '/' + library.libraryType + '/' + encodeURIComponent(library.libraryId) + '/items';
}

function apiHeaders(apiKey: string): Record<string, string> {
  return { 'Zotero-API-Version': '3', 'Zotero-API-Key': apiKey };
}

function fileHeaders(apiKey: string): Record<string, string> {
  const headers: Record<string, string> = apiHeaders(apiKey);
  headers['Content-Type'] = FORM_TYPE;
  headers['If-None-Match'] = '*';
  return headers;
}

function header(source: Object, name: string): string {
  const headers: Record<string, string> = source as Record<string, string>;
  const keys: string[] = Object.keys(headers);
  for (let i: number = 0; i < keys.length; i++) {
    if (keys[i].toLowerCase() === name.toLowerCase()) {
      return String(headers[keys[i]]).trim();
    }
  }
  return '';
}

function delaySeconds(raw: string): number {
  const seconds: number = Number(raw);
  if (Number.isFinite(seconds)) {
    return Math.max(0, seconds);
  }
  const deadline: number = Date.parse(raw);
  return Number.isFinite(deadline) ? Math.max(0, Math.ceil((deadline - Date.now()) / 1000)) : 0;
}

function retryAfter(headers: Object): number {
  return Math.max(delaySeconds(header(headers, 'Retry-After')), delaySeconds(header(headers, 'Backoff')));
}

function expectStatus(stage: string, response: http.HttpResponse, allowed: number[]): void {
  if (allowed.indexOf(response.responseCode) < 0) {
    throw new ZoteroApiError(stage, response.responseCode, retryAfter(response.header));
  }
}

function jsonBody(stage: string, response: http.HttpResponse): Object {
  try {
    const value: Object = JSON.parse(response.result as string) as Object;
    if (value !== null && typeof value === 'object') {
      return value;
    }
  } catch {
    // Parser errors may quote sensitive parts of the response.
  }
  throw new ZoteroApiError(stage, 502);
}

function nextPage(response: http.HttpResponse, endpoint: string): string {
  const link: string = header(response.header, 'Link');
  const match: RegExpMatchArray | null = link.match(new RegExp('<([^>]+)>\\s*;\\s*rel="next"', 'i'));
  if (match === null) {
    return '';
  }
  const next: string = match[1].startsWith('/') ? API_ROOT + match[1] : match[1];
  if (!next.startsWith(endpoint + '?')) {
    throw new ZoteroApiError('pullLink', 502);
  }
  return next;
}

function toRecord(library: ZoteroLibraryIdentity, item: RemoteItem): ZoteroItemRecord {
  if (!item || typeof item.key !== 'string' || !item.key || !Number.isSafeInteger(item.version) ||
    item.version < 0 || !item.data || typeof item.data.itemType !== 'string') {
    throw new ZoteroApiError('pullItem', 502);
  }
  return {
    libraryType: library.libraryType,
    libraryId: library.libraryId,
    itemKey: item.key,
    localUuid: item.key,
    parentKey: item.data.parentItem || '',
    itemType: item.data.itemType,
    title: item.data.title || '',
    version: item.version,
    dataJson: JSON.stringify(item.data),
    deleted: item.data.deleted === 1,
    dirty: false,
    updatedAt: Date.now()
  };
}

async function multipartBody(auth: UploadAuthorization, path: string, filesize: number): Promise<ArrayBuffer> {
  const encoder: util.TextEncoder = new util.TextEncoder();
  const prefix: Uint8Array = encoder.encodeInto(auth.prefix);
  const suffix: Uint8Array = encoder.encodeInto(auth.suffix);
  try {
    const file: fs.File = await fs.open(path, fs.OpenMode.READ_ONLY);
    try {
      const stat: fs.Stat = await fs.stat(file.fd);
      if (stat.size !== filesize) {
        throw new Error('Attachment size changed');
      }
      const body: ArrayBuffer = new ArrayBuffer(prefix.length + filesize + suffix.length);
      const bytes: Uint8Array = new Uint8Array(body);
      bytes.set(prefix);
      let offset: number = 0;
      const chunk: ArrayBuffer = new ArrayBuffer(Math.min(filesize, 1024 * 1024));
      while (offset < filesize) {
        const length: number = Math.min(chunk.byteLength, filesize - offset);
        const count: number = await fs.read(file.fd, chunk, { length: length });
        if (count <= 0) {
          throw new Error('Incomplete attachment read');
        }
        bytes.set(new Uint8Array(chunk, 0, count), prefix.length + offset);
        offset += count;
      }
      bytes.set(suffix, prefix.length + filesize);
      return body;
    } finally {
      await fs.close(file.fd);
    }
  } catch {
    throw new Error('Cannot read local attachment');
  }
}

export interface ZoteroReadApi {
  validateApiKey(apiKey: string): Promise<ZoteroKeyIdentity>;
  downloadAttachmentFile(library: ZoteroLibraryIdentity, apiKey: string, attachmentKey: string,
    destPath: string): Promise<void>;
}

export class ZoteroApiClient implements ZoteroReadApi {
  private static rateLimitUntilMs: number = 0;

  private checkCooldown(stage: string): void {
    const remaining: number = ZoteroApiClient.rateLimitUntilMs - Date.now();
    if (remaining > 0) {
      throw new ZoteroApiError(stage, 429, Math.ceil(remaining / 1000));
    }
  }

  private observeHeaders(headers: Object): void {
    const seconds: number = retryAfter(headers);
    if (seconds > 0) {
      ZoteroApiClient.rateLimitUntilMs = Math.max(ZoteroApiClient.rateLimitUntilMs, Date.now() + seconds * 1000);
    }
  }

  private async request(stage: string, url: string, headers: Record<string, string>,
    body?: string | ArrayBuffer): Promise<http.HttpResponse> {
    this.checkCooldown(stage);
    const request: http.HttpRequest = http.createHttp();
    try {
      const options: http.HttpRequestOptions = {
        method: body === undefined ? http.RequestMethod.GET : http.RequestMethod.POST,
        header: headers,
        usingCache: false,
        maxRedirects: 0,
        maxLimit: MAX_RESPONSE_BYTES,
        expectDataType: http.HttpDataType.STRING
      };
      if (body !== undefined) {
        options.extraData = body;
      }
      const response: http.HttpResponse = await request.request(url, options);
      this.observeHeaders(response.header);
      return response;
    } catch {
      throw new ZoteroApiError(stage, 0);
    } finally {
      request.destroy();
    }
  }

  async validateApiKey(apiKey: string): Promise<ZoteroKeyIdentity> {
    const res: http.HttpResponse = await this.request('validateKey', API_ROOT + '/keys/current', apiHeaders(apiKey));
    expectStatus('validateKey', res, [200]);
    const identity: ZoteroKeyIdentity = jsonBody('validateKey', res) as ZoteroKeyIdentity;
    if (!Number.isSafeInteger(identity.userID) || identity.userID <= 0 || typeof identity.username !== 'string') {
      throw new ZoteroApiError('validateKey', 502);
    }
    return { userID: identity.userID, username: identity.username };
  }

  async createItem(library: ZoteroLibraryIdentity, apiKey: string, itemDataJson: string,
    writeToken: string): Promise<ZoteroCreatedItem> {
    const headers: Record<string, string> = apiHeaders(apiKey);
    headers['Content-Type'] = 'application/json';
    headers['Zotero-Write-Token'] = writeToken;
    const data: ItemData = JSON.parse(itemDataJson) as ItemData;
    if (!data || typeof data.itemType !== 'string' || !writeToken) {
      throw new Error('Invalid item or missing write token');
    }
    const res: http.HttpResponse = await this.request('createItem', itemsUrl(library), headers, JSON.stringify([data]));
    expectStatus('createItem', res, [200]);
    const result: WriteResponse = jsonBody('createItem', res) as WriteResponse;
    const created: ZoteroCreatedItem | undefined = result.successful?.['0'];
    if (!created) {
      const code: number = result.failed?.['0']?.code ?? 502;
      throw new ZoteroApiError('createItem', Number.isInteger(code) ? code : 502, retryAfter(res.header));
    }
    if (typeof created.key !== 'string' || !created.key || !Number.isSafeInteger(created.version) || created.version < 0) {
      throw new ZoteroApiError('createItem', 502);
    }
    return { key: created.key, version: created.version };
  }

  private async matchesHash(url: string, apiKey: string, md5: string): Promise<boolean> {
    const res: http.HttpResponse = await this.request('uploadVerify', url, apiHeaders(apiKey));
    expectStatus('uploadVerify', res, [200]);
    const item: RemoteItem = jsonBody('uploadVerify', res) as RemoteItem;
    return md5.length > 0 && typeof item.data?.md5 === 'string' && item.data.md5.toLowerCase() === md5.toLowerCase();
  }

  async uploadAttachmentFile(library: ZoteroLibraryIdentity, apiKey: string, attachmentKey: string,
    localPath: string, filename: string, md5: string, filesize: number, mtime: number): Promise<'exists' | 'uploaded'> {
    const itemUrl: string = itemsUrl(library) + '/' + encodeURIComponent(attachmentKey);
    const fileUrl: string = itemUrl + '/file';
    const params: string = 'md5=' + encodeURIComponent(md5) + '&filename=' + encodeURIComponent(filename) +
      '&filesize=' + filesize.toString() + '&mtime=' + Math.floor(mtime).toString();
    const res: http.HttpResponse = await this.request('uploadAuth', fileUrl, fileHeaders(apiKey), params);
    if (res.responseCode === 412 && await this.matchesHash(itemUrl, apiKey, md5)) {
      return 'exists';
    }
    expectStatus('uploadAuth', res, [200]);
    const auth: UploadAuthorization = jsonBody('uploadAuth', res) as UploadAuthorization;
    if (auth.exists === 1) {
      return 'exists';
    }
    if (typeof auth.url !== 'string' || !auth.url.startsWith('https://') ||
      typeof auth.uploadKey !== 'string' || !auth.uploadKey || typeof auth.contentType !== 'string' ||
      !auth.contentType || typeof auth.prefix !== 'string' || typeof auth.suffix !== 'string') {
      throw new ZoteroApiError('uploadAuth', 502);
    }

    const body: ArrayBuffer = await multipartBody(auth, localPath, filesize);
    const storageHeaders: Record<string, string> = { 'Content-Type': auth.contentType };
    const upload: http.HttpResponse = await this.request('binaryUpload', auth.url, storageHeaders, body);
    expectStatus('binaryUpload', upload, [200, 201, 204]);

    const registration: http.HttpResponse = await this.request('uploadRegister', fileUrl, fileHeaders(apiKey),
      'upload=' + encodeURIComponent(auth.uploadKey));
    if (registration.responseCode === 412 && await this.matchesHash(itemUrl, apiKey, md5)) {
      return 'exists';
    }
    expectStatus('uploadRegister', registration, [204]);
    if (!await this.matchesHash(itemUrl, apiKey, md5)) {
      throw new ZoteroApiError('uploadVerify', 500);
    }
    return 'uploaded';
  }

  // Use a fresh session for each hop. A redirect must never inherit headers or cookies.
  private async downloadHop(url: string, tempPath: string, apiKey?: string): Promise<rcp.Response> {
    this.checkCooldown('download');
    const session: rcp.Session = rcp.createSession();
    try {
      const request: rcp.Request = new rcp.Request(url);
      request.configuration = { transfer: { autoRedirect: false } };
      if (apiKey !== undefined) {
        request.headers = apiHeaders(apiKey);
      }
      request.destination = { kind: 'file', file: tempPath };
      const response: rcp.Response = await session.fetch(request);
      this.observeHeaders(response.headers);
      return response;
    } catch {
      throw new ZoteroApiError('download', 0);
    } finally {
      session.close();
    }
  }

  async downloadAttachmentFile(library: ZoteroLibraryIdentity, apiKey: string, attachmentKey: string,
    destPath: string): Promise<void> {
    let url: string = itemsUrl(library) + '/' + encodeURIComponent(attachmentKey) + '/file';
    for (let hop: number = 0; hop <= 5; hop++) {
      const tempPath: string = destPath + '.' + util.generateRandomUUID() + '.part';
      let published: boolean = false;
      try {
        const response: rcp.Response = await this.downloadHop(url, tempPath, hop === 0 ? apiKey : undefined);
        if ([301, 302, 303, 307, 308].indexOf(response.statusCode) >= 0) {
          url = header(response.headers, 'Location');
          if (!url.startsWith('https://')) {
            throw new ZoteroApiError('downloadRedirect', 502);
          }
          continue;
        }
        if (response.statusCode !== 200) {
          throw new ZoteroApiError('download', response.statusCode, retryAfter(response.headers));
        }
        const stat: fs.Stat = await fs.stat(tempPath);
        if (stat.size === 0 || stat.size > MAX_RESPONSE_BYTES) {
          throw new ZoteroApiError('downloadSize', 502);
        }
        await fs.rename(tempPath, destPath);
        published = true;
        return;
      } finally {
        if (!published) {
          try {
            await fs.unlink(tempPath);
          } catch {
            // Redirects and transport failures may not have created a file.
          }
        }
      }
    }
    throw new ZoteroApiError('downloadRedirect', 502);
  }

  private async pullDeleted(library: ZoteroLibraryIdentity, apiKey: string, since: number,
    latestVersion: number): Promise<string[]> {
    const url: string = API_ROOT + '/' + library.libraryType + '/' + encodeURIComponent(library.libraryId) +
      '/deleted?since=' + since.toString();
    const res: http.HttpResponse = await this.request('pullDeleted', url, apiHeaders(apiKey));
    expectStatus('pullDeleted', res, [200]);
    const version: string = header(res.header, 'Last-Modified-Version');
    if (version && Number(version) !== latestVersion) {
      throw new ZoteroApiError('pullVersionChanged', 409);
    }
    const deleted: DeletedObjects = jsonBody('pullDeleted', res) as DeletedObjects;
    if (!Array.isArray(deleted.items) || deleted.items.some((key: string): boolean =>
      typeof key !== 'string' || !key)) {
      throw new ZoteroApiError('pullDeleted', 502);
    }
    return deleted.items;
  }

  async pullItemsSince(library: ZoteroLibraryIdentity, apiKey: string, sinceVersion: number): Promise<ZoteroPullResult> {
    const endpoint: string = itemsUrl(library);
    let url: string = endpoint + '?since=' + sinceVersion.toString() + '&limit=100&includeTrashed=1';
    const seen: Set<string> = new Set<string>();
    const items: ZoteroItemRecord[] = [];
    let latestVersion: number = sinceVersion;
    while (url.length > 0) {
      if (seen.has(url)) {
        throw new ZoteroApiError('pullLink', 502);
      }
      seen.add(url);
      const res: http.HttpResponse = await this.request('pullItems', url, apiHeaders(apiKey));
      expectStatus('pullItems', res, [200]);
      const rawVersion: string = header(res.header, 'Last-Modified-Version');
      const version: number = Number(rawVersion);
      if (!rawVersion || !Number.isSafeInteger(version) || version < sinceVersion) {
        throw new ZoteroApiError('pullVersion', 502);
      }
      // A changed library may shift page offsets. Retry from the previous checkpoint.
      if (seen.size > 1 && version !== latestVersion) {
        throw new ZoteroApiError('pullVersionChanged', 409);
      }
      latestVersion = version;
      const page: RemoteItem[] = jsonBody('pullItems', res) as RemoteItem[];
      if (!Array.isArray(page)) {
        throw new ZoteroApiError('pullItems', 502);
      }
      for (let i: number = 0; i < page.length; i++) {
        items.push(toRecord(library, page[i]));
      }
      url = nextPage(res, endpoint);
    }
    const deleted: string[] = await this.pullDeleted(library, apiKey, sinceVersion, latestVersion);
    return { items: items, latestVersion: latestVersion, deletedItemKeys: deleted };
  }
}

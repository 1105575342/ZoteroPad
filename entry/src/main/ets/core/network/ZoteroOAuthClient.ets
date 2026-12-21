import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { http } from '@kit.NetworkKit';

const OAUTH_ROOT: string = 'https://www.zotero.org/oauth/';
export const OAUTH_CALLBACK: string = 'https://localhost/zoteropad/oauth/callback';

export interface ZoteroTemporaryToken {
  oauthToken: string;
  oauthTokenSecret: string;
}

export interface ZoteroAccessToken {
  apiKey: string;
  userID: number;
  username: string;
}

function encode(value: string): string {
  return encodeURIComponent(value).replace(/[!'()*]/g, (ch: string): string =>
    '%' + ch.charCodeAt(0).toString(16).toUpperCase());
}

function decode(value: string): string {
  return decodeURIComponent(value.replace(/\+/g, ' '));
}

// Reject ambiguous fields, including duplicates with differently escaped names.
function parseForm(body: string): Map<string, string> {
  const fields: Map<string, string> = new Map<string, string>();
  const pairs: string[] = body.split('&');
  for (let i: number = 0; i < pairs.length; i++) {
    const separator: number = pairs[i].indexOf('=');
    if (separator < 1) {
      throw new Error('Invalid OAuth parameter');
    }
    const name: string = decode(pairs[i].slice(0, separator));
    if (fields.has(name)) {
      throw new Error('Duplicate OAuth parameter');
    }
    fields.set(name, decode(pairs[i].slice(separator + 1)));
  }
  return fields;
}

export function callbackVerifier(url: string, requestToken: string): string {
  const prefix: string = OAUTH_CALLBACK + '?';
  if (!requestToken || !url.startsWith(prefix) || url.includes('#')) {
    return '';
  }
  try {
    const fields: Map<string, string> = parseForm(url.slice(prefix.length));
    if (fields.get('oauth_token') !== requestToken || fields.has('denied') || fields.has('oauth_problem')) {
      return '';
    }
    return fields.get('oauth_verifier') ?? '';
  } catch {
    return '';
  }
}

async function nonce(): Promise<string> {
  try {
    const random: cryptoFramework.DataBlob = await cryptoFramework.createRandom().generateRandom(16);
    let hex: string = '';
    for (let i: number = 0; i < random.data.length; i++) {
      hex += random.data[i].toString(16).padStart(2, '0');
    }
    return hex;
  } catch {
    throw new Error('OAuth nonce generation failed');
  }
}

async function sign(base: string, clientSecret: string, tokenSecret: string): Promise<string> {
  const encoder: util.TextEncoder = new util.TextEncoder();
  const bytes: Uint8Array = encoder.encodeInto(encode(clientSecret) + '&' + encode(tokenSecret));
  let key: cryptoFramework.SymKey | undefined = undefined;
  try {
    const generator: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('HMAC');
    key = await generator.convertKey({ data: bytes });
    const mac: cryptoFramework.Mac = cryptoFramework.createMac('SHA1');
    await mac.init(key);
    await mac.update({ data: encoder.encodeInto(base) });
    const digest: cryptoFramework.DataBlob = await mac.doFinal();
    return new util.Base64Helper().encodeToStringSync(digest.data);
  } catch {
    throw new Error('OAuth signature failed');
  } finally {
    bytes.fill(0);
    key?.clearMem();
  }
}

async function post(url: string, clientKey: string, clientSecret: string, tokenSecret: string,
  fields: Map<string, string>): Promise<Map<string, string>> {
  if (!clientKey.trim() || !clientSecret.trim()) {
    throw new Error('Missing OAuth configuration');
  }
  fields.set('oauth_consumer_key', clientKey);
  fields.set('oauth_nonce', await nonce());
  fields.set('oauth_signature_method', 'HMAC-SHA1');
  fields.set('oauth_timestamp', Math.floor(Date.now() / 1000).toString());
  fields.set('oauth_version', '1.0');

  // Both endpoints have no query or body. All parameter names are unique ASCII OAuth names.
  const normalized: string[] = [];
  const header: string[] = [];
  fields.forEach((value: string, name: string): void => {
    const encoded: string = encode(value);
    normalized.push(name + '=' + encoded);
    header.push(name + '="' + encoded + '"');
  });
  const base: string = 'POST&' + encode(url) + '&' + encode(normalized.sort().join('&'));
  const signature: string = await sign(base, clientSecret, tokenSecret);
  header.push('oauth_signature="' + encode(signature) + '"');

  const request: http.HttpRequest = http.createHttp();
  try {
    const headers: Record<string, string> = { 'Authorization': 'OAuth ' + header.join(', ') };
    const response: http.HttpResponse = await request.request(url, {
      method: http.RequestMethod.POST,
      header: headers,
      usingCache: false,
      maxRedirects: 0,
      expectDataType: http.HttpDataType.STRING
    });
    if (response.responseCode !== 200 || typeof response.result !== 'string') {
      throw new Error('OAuth request failed');
    }
    return parseForm(response.result);
  } catch {
    throw new Error('OAuth request failed');
  } finally {
    request.destroy();
  }
}

export class ZoteroOAuthClient {
  async requestTemporaryToken(clientKey: string, clientSecret: string): Promise<ZoteroTemporaryToken> {
    try {
      const fields: Map<string, string> = new Map<string, string>();
      fields.set('oauth_callback', OAUTH_CALLBACK);
      const reply: Map<string, string> = await post(OAUTH_ROOT + 'request', clientKey, clientSecret, '', fields);
      const token: string = reply.get('oauth_token') ?? '';
      const secret: string = reply.get('oauth_token_secret') ?? '';
      if (!token.trim() || !secret.trim() || reply.get('oauth_callback_confirmed') !== 'true') {
        throw new Error('Invalid temporary credentials');
      }
      return { oauthToken: token, oauthTokenSecret: secret };
    } catch {
      throw new Error('Zotero 临时授权请求失败。');
    }
  }

  buildAuthorizeUrl(oauthToken: string, writeAccess: boolean): string {
    return OAUTH_ROOT + 'authorize?oauth_token=' + encode(oauthToken) +
      '&library_access=1&notes_access=1&write_access=' + (writeAccess ? '1' : '0') +
      '&all_groups=' + (writeAccess ? 'write' : 'read');
  }

  async exchangeAccessToken(clientKey: string, clientSecret: string, oauthToken: string,
    oauthTokenSecret: string, oauthVerifier: string): Promise<ZoteroAccessToken> {
    try {
      if (!oauthToken.trim() || !oauthTokenSecret.trim() || !oauthVerifier.trim()) {
        throw new Error('Missing OAuth credentials');
      }
      const fields: Map<string, string> = new Map<string, string>();
      fields.set('oauth_token', oauthToken);
      fields.set('oauth_verifier', oauthVerifier);
      const reply: Map<string, string> = await post(OAUTH_ROOT + 'access', clientKey, clientSecret,
        oauthTokenSecret, fields);
      const apiKey: string = reply.get('oauth_token_secret') ?? '';
      const id: string = reply.get('userID') ?? '';
      const userID: number = Number(id);
      const username: string = (reply.get('username') ?? '').trim();
      if (!apiKey.trim() || !/^[1-9][0-9]*$/.test(id) || !Number.isSafeInteger(userID) || !username) {
        throw new Error('Invalid OAuth account');
      }
      return { apiKey: apiKey, userID: userID, username: username };
    } catch {
      throw new Error('Zotero 授权凭据交换失败。');
    }
  }

  async verifyKeyAccess(apiKey: string, expectedUserId: number, requireReadOnly: boolean): Promise<void> {
    const req: http.HttpRequest = http.createHttp();
    try {
      const res: http.HttpResponse = await req.request('https://api.zotero.org/keys/current', {
        method: http.RequestMethod.GET,
        header: {
          'Zotero-API-Version': '3',
          'Zotero-API-Key': apiKey
        },
        usingCache: false,
        maxRedirects: 0,
        expectDataType: http.HttpDataType.STRING
      });
      if (res.responseCode !== 200 || typeof res.result !== 'string') {
        throw new Error('Key verification failed');
      }
      const parsed: Record<string, Object> = JSON.parse(res.result) as Record<string, Object>;
      if (Number(parsed['userID']) !== expectedUserId) {
        throw new Error('Key user mismatch');
      }
      if (requireReadOnly) {
        const accessObj: Record<string, Object> | undefined = parsed['access'] as Record<string, Object> | undefined;
        const userAccess: Record<string, Object> | undefined =
          accessObj ? (accessObj['user'] as Record<string, Object> | undefined) : undefined;
        if (userAccess !== undefined && userAccess['write'] === true) {
          throw new Error('Read-only login rejected key with write permission');
        }
        const groupsAccess: Record<string, Object> | undefined =
          accessObj ? (accessObj['groups'] as Record<string, Object> | undefined) : undefined;
        if (groupsAccess !== undefined) {
          const groupKeys: string[] = Object.keys(groupsAccess);
          for (let i: number = 0; i < groupKeys.length; i++) {
            const g: Record<string, Object> | undefined = groupsAccess[groupKeys[i]] as Record<string, Object> | undefined;
            if (g !== undefined && g['write'] === true) {
              throw new Error('Read-only login rejected key with group write permission');
            }
          }
        }
      }
    } catch (err) {
      if (err instanceof Error && err.message.startsWith('Read-only login rejected')) {
        throw new Error('当前授权勾选了写权限，与所选“仅只读拉取”不一致，请重新授权并取消写权限。');
      }
      throw new Error('Zotero 授权权限核验失败。');
    } finally {
      req.destroy();
    }
  }
}

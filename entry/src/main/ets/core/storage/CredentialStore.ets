import { asset } from '@kit.AssetStoreKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';

/**
 * Secure credential storage backed by HarmonyOS Asset Store Kit.
 * Uses DEVICE_UNLOCKED accessibility and propagates non-NOT_FOUND errors.
 */
export class CredentialStore {
  private static stringToBytes(value: string): Uint8Array {
    const encoder = new util.TextEncoder();
    return encoder.encodeInto(value);
  }

  private static bytesToString(bytes: Uint8Array): string {
    const decoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(bytes);
  }

  static async saveSecret(alias: string, secretValue: string): Promise<void> {
    const attr: asset.AssetMap = new Map();
    attr.set(asset.Tag.ALIAS, CredentialStore.stringToBytes(alias));
    attr.set(asset.Tag.SECRET, CredentialStore.stringToBytes(secretValue));
    attr.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
    attr.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
    await asset.add(attr);
  }

  static async readSecret(alias: string): Promise<string | undefined> {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, CredentialStore.stringToBytes(alias));
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    try {
      const results = await asset.query(query);
      if (results.length === 0) {
        return undefined;
      }
      const secret = results[0].get(asset.Tag.SECRET) as Uint8Array | undefined;
      if (secret === undefined) {
        return undefined;
      }
      return CredentialStore.bytesToString(secret);
    } catch (err) {
      const bizErr = err as BusinessError;
      if (bizErr.code === asset.ErrorCode.NOT_FOUND) {
        return undefined;
      }
      throw new Error(`CredentialStore.readSecret failed (code=${bizErr.code})`);
    }
  }

  static async removeSecret(alias: string): Promise<void> {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, CredentialStore.stringToBytes(alias));
    try {
      await asset.remove(query);
    } catch (err) {
      const bizErr = err as BusinessError;
      if (bizErr.code === asset.ErrorCode.NOT_FOUND) {
        return;
      }
      throw new Error(`CredentialStore.removeSecret failed (code=${bizErr.code})`);
    }
  }
}

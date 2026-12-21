import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo, picker } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

export interface ImportedPdfFile {
  localPath: string;
  filename: string;
  md5: string;
  filesize: number;
  mtime: number;
}

export class PdfImportService {
  static async pickAndImport(ctx: common.UIAbilityContext): Promise<ImportedPdfFile | undefined> {
    const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(ctx);
    const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
    options.fileSuffixFilters = ['.pdf'];
    options.maxSelectNumber = 1;
    const uris: string[] = await documentPicker.select(options);
    if (uris.length === 0) {
      return undefined;
    }
    const directory: string = ctx.filesDir + '/attachments';
    if (!await fileIo.access(directory)) {
      await fileIo.mkdir(directory, true);
    }
    const path: string = directory + '/' + util.generateRandomUUID() + '.pdf';
    let created: boolean = false;
    try {
      const src: fileIo.File = await fileIo.open(uris[0], fileIo.OpenMode.READ_ONLY);
      let filename: string = '';
      try {
        filename = src.name;
        if (!filename.toLowerCase().endsWith('.pdf')) {
          throw new Error('Select a PDF file');
        }
        const dest: fileIo.File = await fileIo.open(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
        created = true;
        try {
          await fileIo.copyFile(src.fd, dest.fd);
        } finally {
          await fileIo.close(dest.fd);
        }
      } finally {
        await fileIo.close(src.fd);
      }
      const stat: fileIo.Stat = await fileIo.stat(path);
      if (stat.size === 0) {
        throw new Error('Empty PDF file');
      }
      const md5: string = await PdfImportService.fileMd5(path);
      const mtimeNs: bigint | undefined = stat.mtimeNs;
      return {
        localPath: path,
        filename: filename,
        md5: md5,
        filesize: stat.size,
        mtime: mtimeNs === undefined ? stat.mtime * 1000 : Number(mtimeNs / 1000000n)
      };
    } catch (error) {
      if (created) {
        await fileIo.unlink(path);
      }
      throw error as Error;
    }
  }

  private static async fileMd5(path: string): Promise<string> {
    const md: cryptoFramework.Md = cryptoFramework.createMd('MD5');
    const buffer: ArrayBuffer = new ArrayBuffer(256 * 1024);
    const file: fileIo.File = await fileIo.open(path, fileIo.OpenMode.READ_ONLY);
    try {
      let length: number = await fileIo.read(file.fd, buffer);
      while (length > 0) {
        const chunk: cryptoFramework.DataBlob = { data: new Uint8Array(buffer, 0, length) };
        await md.update(chunk);
        length = await fileIo.read(file.fd, buffer);
      }
    } finally {
      await fileIo.close(file.fd);
    }
    const result: cryptoFramework.DataBlob = await md.digest();
    let hex: string = '';
    for (let i: number = 0; i < result.data.length; i++) {
      hex += result.data[i].toString(16).padStart(2, '0');
    }
    return hex;
  }
}

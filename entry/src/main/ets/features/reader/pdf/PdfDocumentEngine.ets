import { image } from '@kit.ImageKit';
import { pdfService } from '@kit.PDFKit';
import { PdfCoordinateMapper, PdfCropBox, PdfPageGeometry } from './PdfCoordinateMapper';

export interface PdfDocumentMeta {
  pageCount: number;
  getPageGeometry: (pageIndex: number) => PdfPageGeometry;
}

interface CachedPage {
  pageIndex: number;
  pixelMap: image.PixelMap;
}

const MAX_CACHED_PAGES: number = 5;

function readBox(page: pdfService.PdfPage, type: pdfService.BoxType): PdfCropBox | undefined {
  try {
    const box: pdfService.PdfRect = page.getBox(type);
    const x0: number = Math.min(box.left, box.right);
    const x1: number = Math.max(box.left, box.right);
    const y0: number = Math.min(box.bottom, box.top);
    const y1: number = Math.max(box.bottom, box.top);
    if (x1 > x0 && y1 > y0 && Number.isFinite(x1 - x0) && Number.isFinite(y1 - y0)) {
      return { x0, y0, x1, y1 };
    }
  } catch {
    // CropBox is optional. Try the enclosing MediaBox before using page dimensions.
  }
  return undefined;
}

function releasePixelMap(pixelMap: image.PixelMap): void {
  try {
    pixelMap.release().catch((): void => {
      // The entry has already been detached from the cache.
    });
  } catch {
    // Continue releasing the remaining pages even if a native handle is invalid.
  }
}

export class PdfDocumentEngine {
  private document: pdfService.PdfDocument | undefined = undefined;
  private pageCount: number = 0;
  private cache: CachedPage[] = [];

  open(filePath: string): PdfDocumentMeta {
    this.close();
    const doc: pdfService.PdfDocument = new pdfService.PdfDocument();
    try {
      const result: pdfService.ParseResult = doc.loadDocument(filePath, '');
      if (result !== pdfService.ParseResult.PARSE_SUCCESS) {
        throw new Error(`Failed to open PDF (ParseResult=${result})`);
      }
      const pageCount: number = doc.getPageCount();
      if (!Number.isInteger(pageCount) || pageCount <= 0) {
        throw new Error('Empty PDF');
      }
      this.document = doc;
      this.pageCount = pageCount;
      return {
        pageCount,
        getPageGeometry: (pageIndex: number): PdfPageGeometry => {
          if (this.document !== doc) {
            throw new Error('PDF metadata belongs to a closed document');
          }
          return this.getPageGeometry(pageIndex);
        }
      };
    } finally {
      if (this.document !== doc) {
        doc.releaseDocument();
      }
    }
  }

  private requireDocument(pageIndex: number): pdfService.PdfDocument {
    if (this.document === undefined) {
      throw new Error('No PDF is open');
    }
    if (!Number.isInteger(pageIndex) || pageIndex < 0 || pageIndex >= this.pageCount) {
      throw new RangeError(`Invalid PDF page index: ${pageIndex}`);
    }
    return this.document;
  }

  getPageGeometry(pageIndex: number): PdfPageGeometry {
    const page: pdfService.PdfPage = this.requireDocument(pageIndex).getPage(pageIndex);
    try {
      const cropBox: PdfCropBox = readBox(page, pdfService.BoxType.BOX_CROP) ??
        readBox(page, pdfService.BoxType.BOX_MEDIA) ??
        { x0: 0, y0: 0, x1: Math.max(1, page.getWidth()), y1: Math.max(1, page.getHeight()) };
      return {
        pageIndex,
        cropBox,
        rotation: PdfCoordinateMapper.normalizeRotation(Number(page.getRotation()))
      };
    } finally {
      page.release();
    }
  }

  // The caller borrows the bitmap until eviction or close. Only the engine releases it.
  renderPage(pageIndex: number): image.PixelMap {
    const doc: pdfService.PdfDocument = this.requireDocument(pageIndex);
    for (let i: number = 0; i < this.cache.length; i++) {
      if (this.cache[i].pageIndex === pageIndex) {
        const hit: CachedPage = this.cache.splice(i, 1)[0];
        this.cache.push(hit);
        return hit.pixelMap;
      }
    }

    const page: pdfService.PdfPage = doc.getPage(pageIndex);
    try {
      const pixelMap: image.PixelMap = page.getPagePixelMap();
      if (this.cache.length === MAX_CACHED_PAGES) {
        const oldest: CachedPage = this.cache.splice(0, 1)[0];
        releasePixelMap(oldest.pixelMap);
      }
      this.cache.push({ pageIndex, pixelMap });
      return pixelMap;
    } finally {
      page.release();
    }
  }

  close(): void {
    const doc: pdfService.PdfDocument | undefined = this.document;
    this.document = undefined;
    this.pageCount = 0;
    for (let i: number = 0; i < this.cache.length; i++) {
      releasePixelMap(this.cache[i].pixelMap);
    }
    this.cache = [];
    if (doc !== undefined) {
      doc.releaseDocument();
    }
  }
}

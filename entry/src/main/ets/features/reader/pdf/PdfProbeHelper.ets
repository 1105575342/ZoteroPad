import { pdfService } from '@kit.PDFKit';
import { image } from '@kit.ImageKit';
import { PageRotation, PdfCoordinateMapper, PdfCropBox } from './PdfCoordinateMapper';

export interface PdfProbeResult {
  success: boolean;
  pageCount: number;
  page0WidthPt: number;
  page0HeightPt: number;
  page0CropBox: PdfCropBox;
  page0Rotation: PageRotation;
  page0AnnotationCount: number;
  renderMs: number;
  pixelMap?: image.PixelMap;
  errorMessage: string;
}

const DEFAULT_CROP_BOX: PdfCropBox = { x0: 0, y0: 0, x1: 595, y1: 842 };

export class PdfProbeHelper {
  static probeLocalPdf(sandboxFilePath: string): PdfProbeResult {
    const doc = new pdfService.PdfDocument();
    let page0: pdfService.PdfPage | undefined = undefined;
    const startMs = Date.now();
    try {
      const parseResult = doc.loadDocument(sandboxFilePath, '');
      if (parseResult !== pdfService.ParseResult.PARSE_SUCCESS) {
        return {
          success: false,
          pageCount: 0,
          page0WidthPt: 0,
          page0HeightPt: 0,
          page0CropBox: DEFAULT_CROP_BOX,
          page0Rotation: 0,
          page0AnnotationCount: 0,
          renderMs: Date.now() - startMs,
          errorMessage: `ParseResult=${parseResult}`
        };
      }
      const pageCount = doc.getPageCount();
      if (pageCount <= 0) {
        return {
          success: false,
          pageCount: 0,
          page0WidthPt: 0,
          page0HeightPt: 0,
          page0CropBox: DEFAULT_CROP_BOX,
          page0Rotation: 0,
          page0AnnotationCount: 0,
          renderMs: Date.now() - startMs,
          errorMessage: 'Empty PDF (0 pages)'
        };
      }

      page0 = doc.getPage(0);
      const widthPt = page0.getWidth();
      const heightPt = page0.getHeight();
      const rotation = PdfCoordinateMapper.normalizeRotation(Number(page0.getRotation()));
      let cropBox: PdfCropBox = { x0: 0, y0: 0, x1: Math.max(widthPt, 1), y1: Math.max(heightPt, 1) };
      try {
        const box = page0.getBox(pdfService.BoxType.BOX_CROP);
        const x0 = Math.min(box.left, box.right);
        const x1 = Math.max(box.left, box.right);
        const y0 = Math.min(box.bottom, box.top);
        const y1 = Math.max(box.bottom, box.top);
        if (x1 > x0 && y1 > y0) {
          cropBox = { x0, y0, x1, y1 };
        }
      } catch {
        // Fallback to page width/height if CropBox query is unsupported.
      }

      const annotations = page0.getAnnotations();
      const pixelMap = page0.getPagePixelMap();
      const renderMs = Date.now() - startMs;

      return {
        success: true,
        pageCount,
        page0WidthPt: widthPt,
        page0HeightPt: heightPt,
        page0CropBox: cropBox,
        page0Rotation: rotation,
        page0AnnotationCount: annotations.length,
        renderMs,
        pixelMap,
        errorMessage: ''
      };
    } catch (err) {
      return {
        success: false,
        pageCount: 0,
        page0WidthPt: 0,
        page0HeightPt: 0,
        page0CropBox: DEFAULT_CROP_BOX,
        page0Rotation: 0,
        page0AnnotationCount: 0,
        renderMs: Date.now() - startMs,
        errorMessage: `${err}`
      };
    } finally {
      if (page0 !== undefined) {
        try {
          page0.release();
        } catch {
          // Ignore page release error.
        }
      }
      try {
        doc.releaseDocument();
      } catch {
        // Ignore document release error.
      }
    }
  }
}

import { image } from '@kit.ImageKit';
import { Point2D } from '../pdf/PdfCoordinateMapper';
import { StrokeCompressor } from './StrokeCompressor';

export type BeautifyResultKind = 'editable_paths' | 'raster_or_text' | 'unavailable';

export interface BeautifyInput {
  pageIndex: number;
  rawStrokes: Point2D[][];
  strokeWidthPt: number;
  locale?: string;
}

export interface BeautifyResult {
  kind: BeautifyResultKind;
  adjustedStrokes?: Point2D[][];
  strokeWidthPt?: number;
  previewPixelMap?: image.PixelMap;
  recognizedText?: string;
  reason?: string;
}

/**
 * Pluggable real-time handwriting adjustment contract.
 * Guarantees raw strokes are preserved and undoable; OCR text is never disguised as stroke beautification.
 */
export interface HandwritingBeautifierProvider {
  readonly id: string;
  isAvailable(): Promise<boolean>;
  beautify(input: BeautifyInput): Promise<BeautifyResult>;
}

/**
 * Default local fallback when no system vector handwriting beautification API is publicly exposed.
 * Applies light midpoint smoothing + DP simplification while preserving raw strokes for undo.
 */
export class LocalSmoothBeautifier implements HandwritingBeautifierProvider {
  readonly id: string = 'local-smooth-v1';

  async isAvailable(): Promise<boolean> {
    return true;
  }

  async beautify(input: BeautifyInput): Promise<BeautifyResult> {
    const smoothed: Point2D[][] = [];
    for (let s = 0; s < input.rawStrokes.length; s++) {
      const stroke = input.rawStrokes[s];
      if (stroke.length <= 2) {
        smoothed.push(stroke.slice());
        continue;
      }
      const next: Point2D[] = [stroke[0]];
      for (let i = 1; i < stroke.length - 1; i++) {
        next.push({
          x: (stroke[i - 1].x + 2 * stroke[i].x + stroke[i + 1].x) / 4,
          y: (stroke[i - 1].y + 2 * stroke[i].y + stroke[i + 1].y) / 4
        });
      }
      next.push(stroke[stroke.length - 1]);
      smoothed.push(StrokeCompressor.simplifyPathDP(next, 0.25));
    }
    return {
      kind: 'editable_paths',
      adjustedStrokes: smoothed,
      strokeWidthPt: input.strokeWidthPt
    };
  }
}

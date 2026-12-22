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

  // InkCanvasLayer already owns this adapter. Keep its original DP path as a fallback.
  private spline: TokenMeanSplineBeautifier = new TokenMeanSplineBeautifier();

  async beautify(input: BeautifyInput): Promise<BeautifyResult> {
    try {
      return await this.spline.beautify(input);
    } catch {
      return this.midpointFallback(input);
    }
  }

  private midpointFallback(input: BeautifyInput): BeautifyResult {
    const smoothed: Point2D[][] = [];
    for (let s: number = 0; s < input.rawStrokes.length; s++) {
      const stroke: Point2D[] = input.rawStrokes[s].map(copyPoint);
      if (stroke.length <= 2) {
        smoothed.push(stroke.slice());
        continue;
      }
      const next: Point2D[] = [stroke[0]];
      for (let i: number = 1; i < stroke.length - 1; i++) {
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

function copyPoint(p: Point2D): Point2D {
  return { x: p.x, y: p.y };
}

function chord(a: Point2D, b: Point2D): number {
  return Math.hypot(b.x - a.x, b.y - a.y);
}

class TokenCluster {
  sum: number = 0;
  count: number = 0;
}

// Lightweight, stroke-local variant of Zitnick's Token Means (SIGGRAPH 2013).
// Align triples to their chord, then group similar length ratios and signed bends.
// Never learn across documents or retain a reference to an input point.
function tokenMeans(path: Point2D[], width: number): Point2D[] {
  const result: Point2D[] = path.map(copyPoint);
  const groups: Map<string, TokenCluster> = new Map<string, TokenCluster>();
  for (let pass: number = 0; pass < 2; pass++) {
    for (let i: number = 1; i < path.length - 1; i++) {
      const a: Point2D = path[i - 1];
      const b: Point2D = path[i];
      const c: Point2D = path[i + 1];
      const length: number = chord(a, c);
      if (length < 0.001) {
        continue;
      }
      const dx: number = (c.x - a.x) / length;
      const dy: number = (c.y - a.y) / length;
      const along: number = ((b.x - a.x) * dx + (b.y - a.y) * dy) / length;
      const bend: number = ((b.y - a.y) * dx - (b.x - a.x) * dy) / length;
      if (along < 0.12 || along > 0.88 || Math.abs(bend) > 0.24) {
        continue;
      }
      const key: string = `${Math.round(along * 5)}/${Math.round(bend * 6)}`;
      const group: TokenCluster = groups.get(key) ?? new TokenCluster();
      if (pass === 0) {
        group.count++;
        group.sum += bend;
        groups.set(key, group);
      } else {
        // One straight reference token regularizes sparse groups. Limit displacement in PDF pt.
        const delta: number = (group.sum / (group.count + 1) - bend) * length * 0.3;
        const shift: number = Math.max(-width * 0.15, Math.min(width * 0.15, delta));
        result[i] = { x: b.x - dy * shift, y: b.y + dx * shift };
      }
    }
  }
  return result;
}

// Uniform cubic B-spline basis, evaluated per span with chord-adaptive subdivision.
function cubic(a: Point2D, b: Point2D, c: Point2D, d: Point2D, t: number): Point2D {
  const u: number = 1 - t;
  const wa: number = u * u * u / 6;
  const wb: number = (4 - 6 * t * t + 3 * t * t * t) / 6;
  const wc: number = (4 - 6 * u * u + 3 * u * u * u) / 6;
  const wd: number = t * t * t / 6;
  return {
    x: wa * a.x + wb * b.x + wc * c.x + wd * d.x,
    y: wa * a.y + wb * b.y + wc * c.y + wd * d.y
  };
}

const MAX_STROKE_POINTS: number = 4000;
const MAX_TOTAL_POINTS: number = 12000;

function splinePath(raw: Point2D[], width: number): Point2D[] {
  const path: Point2D[] = [];
  for (let i: number = 0; i < raw.length; i++) {
    const pt: Point2D = raw[i];
    if (!Number.isFinite(pt.x) || !Number.isFinite(pt.y)) {
      continue;
    }
    if (path.length === 0 || chord(path[path.length - 1], pt) > 0) {
      path.push(pt);
    }
  }
  if (path.length < 3) {
    return path.map(copyPoint);
  }
  if (path.length > MAX_STROKE_POINTS) {
    return StrokeCompressor.simplifyPathDP(path, Math.max(0.35, width * 0.2));
  }
  const controls: Point2D[] = tokenMeans(path, width);
  const output: Point2D[] = [copyPoint(path[0])];
  for (let i: number = 0; i < controls.length - 1; i++) {
    const b: Point2D = controls[i];
    const c: Point2D = controls[i + 1];
    const a: Point2D = i > 0 ? controls[i - 1] : { x: 2 * b.x - c.x, y: 2 * b.y - c.y };
    const d: Point2D = i + 2 < controls.length ? controls[i + 2] : { x: 2 * c.x - b.x, y: 2 * c.y - b.y };
    const steps: number = Math.max(1, Math.min(8, Math.ceil(chord(b, c) / Math.max(0.75, width * 0.6))));
    for (let j: number = 0; j < steps; j++) {
      if (i === 0 && j === 0) {
        continue;
      }
      const t: number = j / steps;
      const sample: Point2D = cubic(a, b, c, d, t);
      const line: Point2D = { x: b.x + t * (c.x - b.x), y: b.y + t * (c.y - b.y) };
      // Bound corner rounding, even on sparse or unevenly sampled strokes.
      const mix: number = Math.min(1, width * 0.25 / Math.max(0.001, chord(sample, line)));
      output.push({ x: line.x + mix * (sample.x - line.x), y: line.y + mix * (sample.y - line.y) });
    }
  }
  output.push(copyPoint(path[path.length - 1]));
  return output;
}

export class TokenMeanSplineBeautifier implements HandwritingBeautifierProvider {
  readonly id: string = 'token-mean-spline-l1';

  async isAvailable(): Promise<boolean> {
    return true;
  }

  async beautify(input: BeautifyInput): Promise<BeautifyResult> {
    const safeWidth: number = Number.isFinite(input.strokeWidthPt) && input.strokeWidthPt > 0
      ? Math.max(0.5, input.strokeWidthPt)
      : 2.0;
    let totalPoints: number = 0;
    for (let i: number = 0; i < input.rawStrokes.length; i++) {
      totalPoints += input.rawStrokes[i].length;
    }
    const adjusted: Point2D[][] = totalPoints > MAX_TOTAL_POINTS
      ? input.rawStrokes.map((raw: Point2D[]): Point2D[] =>
          StrokeCompressor.simplifyPathDP(raw.filter((pt: Point2D): boolean =>
            Number.isFinite(pt.x) && Number.isFinite(pt.y)), Math.max(0.35, safeWidth * 0.2)))
      : input.rawStrokes.map((raw: Point2D[]): Point2D[] => splinePath(raw, safeWidth));
    return {
      kind: 'editable_paths',
      adjustedStrokes: adjusted,
      strokeWidthPt: safeWidth
    };
  }
}

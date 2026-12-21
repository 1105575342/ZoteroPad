import { PdfCoordinateMapper, Point2D } from '../pdf/PdfCoordinateMapper';
import { ZoteroInkPosition } from '../../../core/model/ZoteroModels';

export class StrokeCompressor {
  private static perpendicularDistance(pt: Point2D, lineStart: Point2D, lineEnd: Point2D): number {
    const dx = lineEnd.x - lineStart.x;
    const dy = lineEnd.y - lineStart.y;
    const lenSq = dx * dx + dy * dy;
    if (lenSq === 0) {
      return Math.hypot(pt.x - lineStart.x, pt.y - lineStart.y);
    }
    const rawT = ((pt.x - lineStart.x) * dx + (pt.y - lineStart.y) * dy) / lenSq;
    const t = Math.max(0, Math.min(1, rawT));
    const projX = lineStart.x + t * dx;
    const projY = lineStart.y + t * dy;
    return Math.hypot(pt.x - projX, pt.y - projY);
  }

  static simplifyPathDP(points: Point2D[], epsilon: number = 0.35): Point2D[] {
    if (points.length <= 2) {
      return points.slice();
    }
    let maxDist = -1;
    let splitIdx = 0;
    const first = points[0];
    const last = points[points.length - 1];

    for (let i = 1; i < points.length - 1; i++) {
      const dist = StrokeCompressor.perpendicularDistance(points[i], first, last);
      if (dist > maxDist) {
        maxDist = dist;
        splitIdx = i;
      }
    }

    if (maxDist > epsilon) {
      const left = StrokeCompressor.simplifyPathDP(points.slice(0, splitIdx + 1), epsilon);
      const right = StrokeCompressor.simplifyPathDP(points.slice(splitIdx), epsilon);
      return left.slice(0, left.length - 1).concat(right);
    }
    return [first, last];
  }

  static flatten(points: Point2D[]): number[] {
    const flat: number[] = [];
    for (let i = 0; i < points.length; i++) {
      flat.push(PdfCoordinateMapper.roundCoord(points[i].x, 3));
      flat.push(PdfCoordinateMapper.roundCoord(points[i].y, 3));
    }
    return flat;
  }

  static buildInkPosition(
    pageIndex: number,
    strokes: Point2D[][],
    widthPt: number,
    epsilon: number = 0.35
  ): ZoteroInkPosition {
    const paths: number[][] = [];
    for (let i = 0; i < strokes.length; i++) {
      if (strokes[i].length >= 2) {
        const simplified = StrokeCompressor.simplifyPathDP(strokes[i], epsilon);
        paths.push(StrokeCompressor.flatten(simplified));
      }
    }
    return {
      pageIndex,
      paths,
      width: PdfCoordinateMapper.roundCoord(widthPt, 2)
    };
  }
}

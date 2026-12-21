import { Point2D } from '../pdf/PdfCoordinateMapper';

export class HitTestHelper {
  static pointToSegmentDistance(pt: Point2D, a: Point2D, b: Point2D): number {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const lenSq = dx * dx + dy * dy;
    if (lenSq === 0) {
      return Math.hypot(pt.x - a.x, pt.y - a.y);
    }
    const t = Math.max(0, Math.min(1, ((pt.x - a.x) * dx + (pt.y - a.y) * dy) / lenSq));
    const projX = a.x + t * dx;
    const projY = a.y + t * dy;
    return Math.hypot(pt.x - projX, pt.y - projY);
  }

  static hitsStroke(pt: Point2D, strokePoints: Point2D[], tolerance: number): boolean {
    if (strokePoints.length === 0) {
      return false;
    }
    if (strokePoints.length === 1) {
      return Math.hypot(pt.x - strokePoints[0].x, pt.y - strokePoints[0].y) <= tolerance;
    }
    for (let i = 0; i < strokePoints.length - 1; i++) {
      if (HitTestHelper.pointToSegmentDistance(pt, strokePoints[i], strokePoints[i + 1]) <= tolerance) {
        return true;
      }
    }
    return false;
  }
}

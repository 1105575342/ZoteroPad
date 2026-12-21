export type PageRotation = 0 | 90 | 180 | 270;

export interface Point2D {
  x: number;
  y: number;
}

export interface Rect2D {
  left: number;
  top: number;
  width: number;
  height: number;
}

export interface PdfCropBox {
  x0: number;
  y0: number;
  x1: number;
  y1: number;
}

export interface PdfPageGeometry {
  pageIndex: number;
  cropBox: PdfCropBox;
  rotation: PageRotation;
}

export interface ZoteroInkPosition {
  pageIndex: number;
  paths: number[][];
  width: number;
}

export function parseStrictRotation(deg: number): PageRotation {
  if (!Number.isFinite(deg) || !Number.isInteger(deg)) {
    throw new Error(`Invalid rotation value: ${deg}. Expected 0, 90, 180, or 270.`);
  }
  const normalized = ((deg % 360) + 360) % 360;
  if (normalized === 0 || normalized === 90 || normalized === 180 || normalized === 270) {
    return normalized;
  }
  throw new Error(`Unsupported rotation angle: ${deg}. Expected 0, 90, 180, or 270.`);
}

export function validateCropBox(cropBox: PdfCropBox): void {
  const vals = [cropBox.x0, cropBox.y0, cropBox.x1, cropBox.y1];
  if (!vals.every((v) => Number.isFinite(v))) {
    throw new Error('CropBox coordinates must all be finite numbers.');
  }
  if (cropBox.x1 <= cropBox.x0 || cropBox.y1 <= cropBox.y0) {
    throw new Error('CropBox must have positive width (x1 > x0) and height (y1 > y0).');
  }
}

/**
 * Computes the fitted ImageFit.Contain display rectangle inside a container,
 * swapping visual width/height when page rotation is 90° or 270°.
 */
export function computeDisplayRectForContainer(
  containerWidth: number,
  containerHeight: number,
  cropBox: PdfCropBox,
  rotation: PageRotation
): Rect2D {
  validateCropBox(cropBox);
  if (!Number.isFinite(containerWidth) || !Number.isFinite(containerHeight) || containerWidth <= 0 || containerHeight <= 0) {
    throw new Error('Container dimensions must be positive finite numbers.');
  }
  const rawW = cropBox.x1 - cropBox.x0;
  const rawH = cropBox.y1 - cropBox.y0;
  const visualW = rotation === 90 || rotation === 270 ? rawH : rawW;
  const visualH = rotation === 90 || rotation === 270 ? rawW : rawH;

  const scale = Math.min(containerWidth / visualW, containerHeight / visualH);
  const drawW = visualW * scale;
  const drawH = visualH * scale;
  return {
    left: roundCoord((containerWidth - drawW) / 2, 3),
    top: roundCoord((containerHeight - drawH) / 2, 3),
    width: roundCoord(drawW, 3),
    height: roundCoord(drawH, 3)
  };
}

export function clampToPageRect(point: Point2D, pageRect: Rect2D): Point2D {
  const clampedX = Math.min(Math.max(point.x, pageRect.left), pageRect.left + pageRect.width);
  const clampedY = Math.min(Math.max(point.y, pageRect.top), pageRect.top + pageRect.height);
  return { x: clampedX, y: clampedY };
}

function roundCoord(value: number, digits = 3): number {
  const factor = Math.pow(10, digits);
  return Math.round(value * factor) / factor;
}

export function screenToPdfPoint(
  screenPt: Point2D,
  pageRect: Rect2D,
  geom: PdfPageGeometry
): Point2D {
  validateCropBox(geom.cropBox);
  if (pageRect.width <= 0 || pageRect.height <= 0) {
    throw new Error('pageRect width and height must be positive');
  }
  const clamped = clampToPageRect(screenPt, pageRect);
  const u = (clamped.x - pageRect.left) / pageRect.width;
  const v = (clamped.y - pageRect.top) / pageRect.height;

  const w = geom.cropBox.x1 - geom.cropBox.x0;
  const h = geom.cropBox.y1 - geom.cropBox.y0;

  let px: number;
  let py: number;
  switch (geom.rotation) {
    case 90:
      px = geom.cropBox.x0 + v * w;
      py = geom.cropBox.y0 + u * h;
      break;
    case 180:
      px = geom.cropBox.x0 + (1 - u) * w;
      py = geom.cropBox.y0 + v * h;
      break;
    case 270:
      px = geom.cropBox.x0 + (1 - v) * w;
      py = geom.cropBox.y0 + (1 - u) * h;
      break;
    case 0:
    default:
      px = geom.cropBox.x0 + u * w;
      py = geom.cropBox.y0 + (1 - v) * h;
      break;
  }

  return { x: roundCoord(px), y: roundCoord(py) };
}

export function pdfToScreenPoint(
  pdfPt: Point2D,
  pageRect: Rect2D,
  geom: PdfPageGeometry
): Point2D {
  validateCropBox(geom.cropBox);
  const w = geom.cropBox.x1 - geom.cropBox.x0;
  const h = geom.cropBox.y1 - geom.cropBox.y0;
  const nx = (pdfPt.x - geom.cropBox.x0) / w;
  const ny = (pdfPt.y - geom.cropBox.y0) / h;

  let u: number;
  let v: number;
  switch (geom.rotation) {
    case 90:
      u = ny;
      v = nx;
      break;
    case 180:
      u = 1 - nx;
      v = ny;
      break;
    case 270:
      u = 1 - ny;
      v = 1 - nx;
      break;
    case 0:
    default:
      u = nx;
      v = 1 - ny;
      break;
  }

  return {
    x: roundCoord(pageRect.left + u * pageRect.width),
    y: roundCoord(pageRect.top + v * pageRect.height)
  };
}

function perpendicularDistance(pt: Point2D, lineStart: Point2D, lineEnd: Point2D): number {
  const dx = lineEnd.x - lineStart.x;
  const dy = lineEnd.y - lineStart.y;
  const lenSq = dx * dx + dy * dy;
  if (lenSq === 0) {
    return Math.hypot(pt.x - lineStart.x, pt.y - lineStart.y);
  }
  const t = Math.max(0, Math.min(1, ((pt.x - lineStart.x) * dx + (pt.y - lineStart.y) * dy) / lenSq));
  const projX = lineStart.x + t * dx;
  const projY = lineStart.y + t * dy;
  return Math.hypot(pt.x - projX, pt.y - projY);
}

export function simplifyPathDP(points: Point2D[], epsilon = 0.35): Point2D[] {
  if (points.length <= 2) {
    return points.slice();
  }
  let maxDist = -1;
  let splitIdx = 0;
  const first = points[0];
  const last = points[points.length - 1];

  for (let i = 1; i < points.length - 1; i++) {
    const d = perpendicularDistance(points[i], first, last);
    if (d > maxDist) {
      maxDist = d;
      splitIdx = i;
    }
  }

  if (maxDist > epsilon) {
    const left = simplifyPathDP(points.slice(0, splitIdx + 1), epsilon);
    const right = simplifyPathDP(points.slice(splitIdx), epsilon);
    return left.slice(0, -1).concat(right);
  }
  return [first, last];
}

export function flattenStrokePoints(points: Point2D[]): number[] {
  const flat: number[] = [];
  for (const p of points) {
    flat.push(roundCoord(p.x, 3), roundCoord(p.y, 3));
  }
  return flat;
}

/**
 * Matches Zotero Reader official sortIndex ordering:
 *   pageIndex(5 digits) | charOffset(6 digits) | topOffsetPt(5 digits)
 */
export function formatSortIndex(pageIndex: number, charOffset = 0, topOffsetPt = 0): string {
  const p = String(Math.max(0, Math.floor(pageIndex))).padStart(5, '0');
  const c = String(Math.max(0, Math.floor(charOffset))).padStart(6, '0');
  const t = String(Math.max(0, Math.floor(topOffsetPt))).padStart(5, '0');
  return `${p}|${c}|${t}`;
}

export function buildInkAnnotationPosition(
  pageIndex: number,
  pdfStrokes: Point2D[][],
  widthPt: number,
  epsilon = 0.35
): ZoteroInkPosition {
  if (!Number.isFinite(widthPt) || widthPt <= 0) {
    throw new Error(`Invalid ink stroke widthPt: ${widthPt}`);
  }
  const paths = pdfStrokes
    .filter((s) => s.length >= 2)
    .map((s) => flattenStrokePoints(simplifyPathDP(s, epsilon)));
  if (paths.length === 0) {
    throw new Error('Cannot build ink annotation with zero valid strokes.');
  }
  return {
    pageIndex,
    paths,
    width: roundCoord(widthPt, 2)
  };
}

import { util } from '@kit.ArkTS';
import { LocalInkStroke, ZoteroInkPosition, ZoteroItemRecord } from '../../../core/model/ZoteroModels';
import { PdfCoordinateMapper, PdfPageGeometry, Point2D, Rect2D } from '../pdf/PdfCoordinateMapper';
import { CanvasStroke } from './InkCanvasLayer';
import { StrokeCompressor } from './StrokeCompressor';

const POSITION_LIMIT: number = 48000;
const encoder: util.TextEncoder = new util.TextEncoder();

function utf8Bytes(text: string): number {
  return encoder.encodeInto(text).byteLength;
}

export interface ZoteroInkPayload {
  itemType: 'annotation';
  parentItem: string;
  annotationType: 'ink';
  annotationColor: string;
  annotationPageLabel: string;
  annotationSortIndex: string;
  annotationPosition: string;
  annotationComment: string;
}

// Local dataJson may contain either item data or the enclosing Web API item.
interface AnnotationJson {
  itemType?: string;
  annotationType?: string;
  annotationColor?: string;
  annotationPosition?: string;
  data?: AnnotationJson;
}

function validColor(color: string): boolean {
  return /^#[0-9a-fA-F]{6}$/.test(color);
}

// Project into a 1:1 visual page so the sort offset stays in pt for all four rotations.
function topOffsetPt(position: ZoteroInkPosition, geometry: PdfPageGeometry): number {
  const width: number = geometry.cropBox.x1 - geometry.cropBox.x0;
  const height: number = geometry.cropBox.y1 - geometry.cropBox.y0;
  const rotated: boolean = geometry.rotation === 90 || geometry.rotation === 270;
  const rect: Rect2D = {
    left: 0, top: 0, width: rotated ? height : width, height: rotated ? width : height
  };
  let top: number = rect.height;
  for (let i: number = 0; i < position.paths.length; i++) {
    const path: number[] = position.paths[i];
    for (let j: number = 0; j < path.length; j += 2) {
      const point: Point2D = { x: path[j], y: path[j + 1] };
      top = Math.min(top, PdfCoordinateMapper.pdfToScreenPoint(point, rect, geometry).y);
    }
  }
  return top;
}

// Bound recursion in the Douglas-Peucker compressor even for a very long zigzag.
function compressPath(points: Point2D[]): number[] {
  const flat: number[] = [];
  for (let start: number = 0; start < points.length - 1; start += 512) {
    const part: Point2D[] = StrokeCompressor.simplifyPathDP(points.slice(start, start + 513));
    const values: number[] = StrokeCompressor.flatten(part);
    for (let i: number = start === 0 ? 0 : 2; i < values.length; i++) {
      if (!Number.isFinite(values[i])) {
        throw new Error('Invalid ink coordinates');
      }
      flat.push(values[i]);
    }
  }
  return flat;
}

interface InkPath {
  flat: number[];
  bytes: number;
  stroke: CanvasStroke;
}

function splitPath(stroke: CanvasStroke, capacity: number, paths: InkPath[]): void {
  const points: Point2D[] = stroke.displayPdfPoints;
  const flat: number[] = compressPath(points);
  const bytes: number = utf8Bytes(JSON.stringify(flat));
  if (bytes <= capacity) {
    paths.push({ flat: flat, bytes: bytes, stroke: stroke });
    return;
  }
  if (points.length <= 2) {
    throw new Error('Ink segment exceeds position limit');
  }
  // Both pieces keep the joint. Smoothing may have reduced the display sample count.
  const mid: number = Math.floor(points.length / 2);
  const raw: Point2D[] = stroke.rawPdfPoints;
  const rawMid: number = Math.max(1, Math.min(raw.length - 2,
    Math.round(mid * (raw.length - 1) / (points.length - 1))));
  for (let side: number = 0; side < 2; side++) {
    const part: CanvasStroke = {
      id: stroke.id + '_' + side, pageIndex: stroke.pageIndex,
      colorHex: stroke.colorHex, widthPt: stroke.widthPt,
      rawPdfPoints: side === 0 ? raw.slice(0, rawMid + 1) :
        raw.length === 2 ? [raw[1], raw[1]] : raw.slice(rawMid),
      displayPdfPoints: side === 0 ? points.slice(0, mid + 1) : points.slice(mid)
    };
    splitPath(part, capacity, paths);
  }
}

function makePayload(attachmentKey: string, color: string, position: ZoteroInkPosition,
  geometry: PdfPageGeometry): ZoteroInkPayload {
  const json: string = JSON.stringify(position);
  if (utf8Bytes(json) > POSITION_LIMIT) {
    throw new Error('Ink position exceeds byte limit');
  }
  return {
    itemType: 'annotation',
    parentItem: attachmentKey,
    annotationType: 'ink',
    annotationColor: color,
    annotationPageLabel: String(position.pageIndex + 1),
    annotationSortIndex: PdfCoordinateMapper.formatSortIndex(position.pageIndex, 0, topOffsetPt(position, geometry)),
    annotationPosition: json,
    annotationComment: ''
  };
}

// Keep local samples out of the wire payload. Each optional local batch corresponds to one create.
export function strokesToZoteroInkPayload(
  attachmentKey: string,
  pageIndex: number,
  strokes: CanvasStroke[],
  pageGeometry: PdfPageGeometry,
  localBatches?: CanvasStroke[][]
): ZoteroInkPayload[] {
  if (attachmentKey.trim().length === 0 || !Number.isInteger(pageIndex) || pageIndex < 0 ||
    pageGeometry.pageIndex !== pageIndex || strokes.length === 0) {
    throw new Error('Expected a parent attachment, matching PDF page and at least one stroke');
  }
  const first: CanvasStroke = strokes[0];
  const width: number = PdfCoordinateMapper.roundCoord(first.widthPt, 2);
  if (!validColor(first.colorHex) || !Number.isFinite(width) || width <= 0) {
    throw new Error('Invalid ink color or width');
  }
  const position: ZoteroInkPosition = { pageIndex: pageIndex, paths: [], width: width };
  const capacity: number = POSITION_LIMIT - utf8Bytes(JSON.stringify(position));
  const payloads: ZoteroInkPayload[] = [];
  let local: CanvasStroke[] = [];
  let used: number = 0;
  for (let i: number = 0; i < strokes.length; i++) {
    const stroke: CanvasStroke = strokes[i];
    if (stroke.pageIndex !== pageIndex || stroke.widthPt !== first.widthPt ||
      stroke.colorHex.toLowerCase() !== first.colorHex.toLowerCase()) {
      throw new Error('One ink annotation requires a single page, color and width');
    }
    if (stroke.displayPdfPoints.length < 2 || stroke.rawPdfPoints.length < 2) {
      throw new Error('An ink path requires at least two points');
    }
    validatePoints(stroke.displayPdfPoints);
    validatePoints(stroke.rawPdfPoints);
    const paths: InkPath[] = [];
    splitPath(stroke, capacity, paths);
    for (let j: number = 0; j < paths.length; j++) {
      const path: InkPath = paths[j];
      // Empty paths brackets are counted in the envelope, each subsequent path adds one comma.
      if (used > 0 && used + 1 + path.bytes > capacity) {
        payloads.push(makePayload(attachmentKey, first.colorHex, position, pageGeometry));
        localBatches?.push(local);
        position.paths = [];
        local = [];
        used = 0;
      }
      used += path.bytes + (used > 0 ? 1 : 0);
      position.paths.push(path.flat);
      local.push(path.stroke);
    }
  }
  payloads.push(makePayload(attachmentKey, first.colorHex, position, pageGeometry));
  localBatches?.push(local);
  return payloads;
}

function validatePoints(points: Point2D[]): void {
  for (let i: number = 0; i < points.length; i++) {
    if (!Number.isFinite(points[i].x) || !Number.isFinite(points[i].y)) {
      throw new Error('Invalid ink coordinates');
    }
  }
}

function samples(points: Point2D[]): number[] {
  const flat: number[] = [];
  for (let i: number = 0; i < points.length; i++) {
    flat.push(points[i].x, points[i].y);
  }
  return flat;
}

export function hasAdjustedPath(stroke: CanvasStroke): boolean {
  const raw: Point2D[] = stroke.rawPdfPoints;
  const display: Point2D[] = stroke.displayPdfPoints;
  if (raw.length !== display.length) {
    return true;
  }
  return raw.some((point: Point2D, index: number): boolean =>
    point.x !== display[index].x || point.y !== display[index].y);
}

export function toLocalInkStroke(stroke: CanvasStroke, annotationId: string, attachmentKey: string,
  createdAt: number): LocalInkStroke {
  return {
    strokeId: stroke.id, annotationLocalId: annotationId, attachmentKey: attachmentKey,
    pageIndex: stroke.pageIndex, rawPointsFlat: samples(stroke.rawPdfPoints),
    adjustedPointsFlat: samples(stroke.displayPdfPoints), widthPt: stroke.widthPt, colorHex: stroke.colorHex,
    isBeautified: hasAdjustedPath(stroke), deleted: false, createdAt: createdAt
  };
}

function decodePath(path: number[]): Point2D[] {
  if (!Array.isArray(path) || path.length < 4 || path.length % 2 !== 0) {
    return [];
  }
  const points: Point2D[] = [];
  for (let i: number = 0; i < path.length; i += 2) {
    if (!Number.isFinite(path[i]) || !Number.isFinite(path[i + 1])) {
      return [];
    }
    points.push({ x: path[i], y: path[i + 1] });
  }
  return points;
}

export function zoteroAnnotationsToCanvasStrokes(annotations: ZoteroItemRecord[],
  local: LocalInkStroke[] = []): CanvasStroke[] {
  const byAnnotation: Map<string, CanvasStroke[]> = new Map<string, CanvasStroke[]>();
  for (let i: number = 0; i < local.length; i++) {
    const row: LocalInkStroke = local[i];
    if (row.deleted || !validColor(row.colorHex) || !Number.isFinite(row.widthPt) || row.widthPt <= 0) {
      continue;
    }
    const raw: Point2D[] = decodePath(row.rawPointsFlat);
    const display: Point2D[] = decodePath(row.adjustedPointsFlat);
    if (raw.length < 2 || display.length < 2) {
      continue;
    }
    const group: CanvasStroke[] = byAnnotation.get(row.annotationLocalId) ?? [];
    group.push({
      id: row.strokeId, pageIndex: row.pageIndex, colorHex: row.colorHex, widthPt: row.widthPt,
      rawPdfPoints: raw, displayPdfPoints: display
    });
    byAnnotation.set(row.annotationLocalId, group);
  }
  const strokes: CanvasStroke[] = [];
  for (let i: number = 0; i < annotations.length; i++) {
    const record: ZoteroItemRecord = annotations[i];
    if (record.deleted || record.itemType !== 'annotation') {
      continue;
    }
    try {
      const json: AnnotationJson = JSON.parse(record.dataJson) as AnnotationJson;
      const data: AnnotationJson = json.data ?? json;
      if ((data.itemType !== undefined && data.itemType !== 'annotation') || data.annotationType !== 'ink' ||
        typeof data.annotationPosition !== 'string' || typeof data.annotationColor !== 'string' ||
        !validColor(data.annotationColor)) {
        continue;
      }
      const position: ZoteroInkPosition = JSON.parse(data.annotationPosition) as ZoteroInkPosition;
      if (!Number.isInteger(position.pageIndex) || position.pageIndex < 0 ||
        !Number.isFinite(position.width) || position.width <= 0 || !Array.isArray(position.paths)) {
        continue;
      }
      // Ignore orphaned rows and fall back to the full remote annotation for incomplete local groups.
      const group: CanvasStroke[] | undefined = byAnnotation.get(record.localUuid);
      if (group && group.length === position.paths.length &&
        group.every((stroke: CanvasStroke): boolean => stroke.pageIndex === position.pageIndex)) {
        for (let j: number = 0; j < group.length; j++) {
          strokes.push(group[j]);
        }
        continue;
      }
      const key: string = record.itemKey.length > 0 ? record.itemKey : record.localUuid;
      for (let j: number = 0; j < position.paths.length; j++) {
        const points: Point2D[] = decodePath(position.paths[j]);
        if (points.length < 2) {
          continue;
        }
        // Zotero only stores the rendered path. Keep the imported baseline independent of edits.
        strokes.push({
          id: `ink_${record.libraryType}_${record.libraryId}_${key}_${j}`,
          pageIndex: position.pageIndex,
          colorHex: data.annotationColor,
          widthPt: position.width,
          rawPdfPoints: points,
          displayPdfPoints: points.map((point: Point2D): Point2D => ({ x: point.x, y: point.y }))
        });
      }
    } catch {
      // A malformed item or annotationPosition must not prevent loading the next annotation.
      continue;
    }
  }
  return strokes;
}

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

export class PdfCoordinateMapper {
  static normalizeRotation(deg: number): PageRotation {
    const normalized = ((Math.round(deg) % 360) + 360) % 360;
    if (normalized === 90) {
      return 90;
    }
    if (normalized === 180) {
      return 180;
    }
    if (normalized === 270) {
      return 270;
    }
    return 0;
  }

  static computeDisplayRectForContainer(
    containerWidth: number,
    containerHeight: number,
    cropBox: PdfCropBox,
    rotation: PageRotation
  ): Rect2D {
    const rawW = Math.max(cropBox.x1 - cropBox.x0, 1);
    const rawH = Math.max(cropBox.y1 - cropBox.y0, 1);
    const visualW = (rotation === 90 || rotation === 270) ? rawH : rawW;
    const visualH = (rotation === 90 || rotation === 270) ? rawW : rawH;

    const safeContainerW = Math.max(containerWidth, 1);
    const safeContainerH = Math.max(containerHeight, 1);
    const scale = Math.min(safeContainerW / visualW, safeContainerH / visualH);
    const drawW = visualW * scale;
    const drawH = visualH * scale;
    return {
      left: PdfCoordinateMapper.roundCoord((safeContainerW - drawW) / 2, 3),
      top: PdfCoordinateMapper.roundCoord((safeContainerH - drawH) / 2, 3),
      width: PdfCoordinateMapper.roundCoord(drawW, 3),
      height: PdfCoordinateMapper.roundCoord(drawH, 3)
    };
  }

  static isPointInsideRect(point: Point2D, rect: Rect2D): boolean {
    return point.x >= rect.left &&
      point.x <= rect.left + rect.width &&
      point.y >= rect.top &&
      point.y <= rect.top + rect.height;
  }

  static clampToPageRect(point: Point2D, pageRect: Rect2D): Point2D {
    const x = Math.min(Math.max(point.x, pageRect.left), pageRect.left + pageRect.width);
    const y = Math.min(Math.max(point.y, pageRect.top), pageRect.top + pageRect.height);
    return { x, y };
  }

  static roundCoord(value: number, digits: number = 3): number {
    const factor = Math.pow(10, digits);
    return Math.round(value * factor) / factor;
  }

  static screenToPdfPoint(screenPt: Point2D, pageRect: Rect2D, geom: PdfPageGeometry): Point2D {
    if (pageRect.width <= 0 || pageRect.height <= 0) {
      throw new Error('pageRect width and height must be positive');
    }
    const clamped = PdfCoordinateMapper.clampToPageRect(screenPt, pageRect);
    const u = (clamped.x - pageRect.left) / pageRect.width;
    const v = (clamped.y - pageRect.top) / pageRect.height;

    const w = geom.cropBox.x1 - geom.cropBox.x0;
    const h = geom.cropBox.y1 - geom.cropBox.y0;
    if (w <= 0 || h <= 0) {
      throw new Error('cropBox width and height must be positive');
    }

    let px: number = 0;
    let py: number = 0;
    if (geom.rotation === 90) {
      px = geom.cropBox.x0 + v * w;
      py = geom.cropBox.y0 + u * h;
    } else if (geom.rotation === 180) {
      px = geom.cropBox.x0 + (1 - u) * w;
      py = geom.cropBox.y0 + v * h;
    } else if (geom.rotation === 270) {
      px = geom.cropBox.x0 + (1 - v) * w;
      py = geom.cropBox.y0 + (1 - u) * h;
    } else {
      px = geom.cropBox.x0 + u * w;
      py = geom.cropBox.y0 + (1 - v) * h;
    }

    return {
      x: PdfCoordinateMapper.roundCoord(px, 3),
      y: PdfCoordinateMapper.roundCoord(py, 3)
    };
  }

  static pdfToScreenPoint(pdfPt: Point2D, pageRect: Rect2D, geom: PdfPageGeometry): Point2D {
    const w = geom.cropBox.x1 - geom.cropBox.x0;
    const h = geom.cropBox.y1 - geom.cropBox.y0;
    if (w <= 0 || h <= 0) {
      throw new Error('cropBox width and height must be positive');
    }
    const nx = (pdfPt.x - geom.cropBox.x0) / w;
    const ny = (pdfPt.y - geom.cropBox.y0) / h;

    let u: number = 0;
    let v: number = 0;
    if (geom.rotation === 90) {
      u = ny;
      v = nx;
    } else if (geom.rotation === 180) {
      u = 1 - nx;
      v = ny;
    } else if (geom.rotation === 270) {
      u = 1 - ny;
      v = 1 - nx;
    } else {
      u = nx;
      v = 1 - ny;
    }

    return {
      x: PdfCoordinateMapper.roundCoord(pageRect.left + u * pageRect.width, 3),
      y: PdfCoordinateMapper.roundCoord(pageRect.top + v * pageRect.height, 3)
    };
  }

  static formatSortIndex(pageIndex: number, charOffset: number = 0, topOffsetPt: number = 0): string {
    const p = Math.max(0, Math.floor(pageIndex)).toString().padStart(5, '0');
    const c = Math.max(0, Math.floor(charOffset)).toString().padStart(6, '0');
    const t = Math.max(0, Math.floor(topOffsetPt)).toString().padStart(5, '0');
    return `${p}|${c}|${t}`;
  }
}

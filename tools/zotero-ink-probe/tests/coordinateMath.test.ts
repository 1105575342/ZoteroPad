import test from 'node:test';
import assert from 'node:assert/strict';
import {
  buildInkAnnotationPosition,
  clampToPageRect,
  computeDisplayRectForContainer,
  formatSortIndex,
  parseStrictRotation,
  pdfToScreenPoint,
  screenToPdfPoint,
  simplifyPathDP,
  type PageRotation,
  type PdfCropBox,
  type PdfPageGeometry,
  type Point2D,
  type Rect2D
} from '../src/coordinateMath.ts';

const PAGE_RECT: Rect2D = { left: 40, top: 80, width: 600, height: 800 };

test('screenToPdfPoint and pdfToScreenPoint round-trip across all rotations and non-zero CropBox', () => {
  const rotations: PageRotation[] = [0, 90, 180, 270];
  const samplePoints: Point2D[] = [
    { x: 40, y: 80 },
    { x: 640, y: 880 },
    { x: 220, y: 310 },
    { x: 510, y: 690 }
  ];

  for (const rotation of rotations) {
    const geom: PdfPageGeometry = {
      pageIndex: 2,
      cropBox: { x0: 36, y0: 48, x1: 576, y1: 756 },
      rotation
    };
    for (const pt of samplePoints) {
      const pdf = screenToPdfPoint(pt, PAGE_RECT, geom);
      assert.ok(pdf.x >= geom.cropBox.x0 - 0.01 && pdf.x <= geom.cropBox.x1 + 0.01);
      assert.ok(pdf.y >= geom.cropBox.y0 - 0.01 && pdf.y <= geom.cropBox.y1 + 0.01);

      const roundTrip = pdfToScreenPoint(pdf, PAGE_RECT, geom);
      assert.ok(Math.abs(roundTrip.x - pt.x) < 0.05, `rot=${rotation} x mismatch: ${roundTrip.x} vs ${pt.x}`);
      assert.ok(Math.abs(roundTrip.y - pt.y) < 0.05, `rot=${rotation} y mismatch: ${roundTrip.y} vs ${pt.y}`);
    }
  }
});

test('computeDisplayRectForContainer preserves true circle aspect ratio on 90/270 rotated A4 page', () => {
  const a4: PdfCropBox = { x0: 0, y0: 0, x1: 595, y1: 842 };
  const rotations: PageRotation[] = [0, 90, 180, 270];

  for (const rotation of rotations) {
    const rect = computeDisplayRectForContainer(1000, 1000, a4, rotation);
    const cx = rect.left + rect.width / 2;
    const cy = rect.top + rect.height / 2;
    const r = 60;
    const leftPt = screenToPdfPoint({ x: cx - r, y: cy }, rect, { pageIndex: 0, cropBox: a4, rotation });
    const rightPt = screenToPdfPoint({ x: cx + r, y: cy }, rect, { pageIndex: 0, cropBox: a4, rotation });
    const topPt = screenToPdfPoint({ x: cx, y: cy - r }, rect, { pageIndex: 0, cropBox: a4, rotation });
    const bottomPt = screenToPdfPoint({ x: cx, y: cy + r }, rect, { pageIndex: 0, cropBox: a4, rotation });

    const horizDist = Math.hypot(rightPt.x - leftPt.x, rightPt.y - leftPt.y);
    const vertDist = Math.hypot(bottomPt.x - topPt.x, bottomPt.y - topPt.y);
    assert.ok(Math.abs(horizDist - vertDist) < 0.5, `rot=${rotation}: circle distorted (${horizDist} vs ${vertDist})`);
  }
});

test('strict validation rejects invalid rotation, cropBox, and empty ink strokes', () => {
  assert.throws(() => parseStrictRotation(45));
  assert.throws(() => computeDisplayRectForContainer(1000, 1000, { x0: 100, y0: 0, x1: 50, y1: 100 }, 0));
  assert.throws(() => buildInkAnnotationPosition(0, [], 2.0));
  assert.throws(() => buildInkAnnotationPosition(0, [[{ x: 1, y: 1 }, { x: 2, y: 2 }]], 0));
});

test('clampToPageRect prevents cross-page coordinate leakage', () => {
  const clamped = clampToPageRect({ x: -120, y: 1200 }, PAGE_RECT);
  assert.deepEqual(clamped, { x: 40, y: 880 });
});

test('simplifyPathDP preserves endpoints and reduces collinear dense points', () => {
  const dense: Point2D[] = [];
  for (let i = 0; i <= 100; i++) {
    dense.push({ x: i * 2, y: 100 + Math.sin(i * 0.01) * 0.05 });
  }
  const simplified = simplifyPathDP(dense, 0.35);
  assert.equal(simplified[0].x, dense[0].x);
  assert.equal(simplified[simplified.length - 1].x, dense[dense.length - 1].x);
  assert.ok(simplified.length < dense.length / 2);
});

test('buildInkAnnotationPosition outputs flat paths and formatSortIndex matches official page|char|top order', () => {
  const pos = buildInkAnnotationPosition(
    3,
    [
      [
        { x: 10, y: 20 },
        { x: 20, y: 30 },
        { x: 30, y: 40 }
      ]
    ],
    2.25
  );
  assert.equal(pos.pageIndex, 3);
  assert.equal(pos.width, 2.25);
  assert.equal(pos.paths.length, 1);
  assert.equal(pos.paths[0].length % 2, 0);
  assert.equal(formatSortIndex(3, 0, 125), '00003|000000|00125');
});

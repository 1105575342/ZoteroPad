import fs from 'node:fs/promises';
import path from 'node:path';
import {
  buildInkAnnotationPosition,
  computeDisplayRectForContainer,
  formatSortIndex,
  parseStrictRotation,
  screenToPdfPoint,
  validateCropBox,
  type PdfCropBox,
  type Point2D,
  type Rect2D
} from './coordinateMath.ts';
import { generateWriteToken, ZoteroProbeClient } from './zoteroClient.ts';

interface ProbeRunState {
  parentWriteToken: string;
  attachmentWriteToken: string;
  inkWriteToken: string;
  parentItemKey?: string;
  attachmentItemKey?: string;
  fileUploaded?: boolean;
  md5?: string;
  inkAnnotationKey?: string;
}

function parseArg(args: string[], flag: string): string | undefined {
  const idx = args.indexOf(flag);
  if (idx >= 0 && idx + 1 < args.length) {
    return args[idx + 1];
  }
  return undefined;
}

async function loadOrInitState(statePath?: string): Promise<ProbeRunState> {
  if (statePath) {
    try {
      const raw = await fs.readFile(statePath, 'utf8');
      return JSON.parse(raw) as ProbeRunState;
    } catch {
      // Create new state below.
    }
  }
  return {
    parentWriteToken: generateWriteToken(),
    attachmentWriteToken: generateWriteToken(),
    inkWriteToken: generateWriteToken()
  };
}

async function saveState(statePath: string | undefined, state: ProbeRunState): Promise<void> {
  if (!statePath) {
    return;
  }
  await fs.writeFile(statePath, JSON.stringify(state, null, 2), 'utf8');
}

function buildSampleScreenStrokes(pageRect: Rect2D): Point2D[][] {
  const cx = pageRect.left + pageRect.width * 0.5;
  const cy = pageRect.top + pageRect.height * 0.35;
  const radius = Math.min(pageRect.width, pageRect.height) * 0.08;

  const circle: Point2D[] = [];
  for (let i = 0; i <= 24; i++) {
    const theta = (i / 24) * Math.PI * 2;
    circle.push({
      x: cx + Math.cos(theta) * radius,
      y: cy + Math.sin(theta) * radius
    });
  }

  const check: Point2D[] = [
    { x: cx + radius * 1.4, y: cy },
    { x: cx + radius * 1.7, y: cy + radius * 0.45 },
    { x: cx + radius * 2.4, y: cy - radius * 0.55 }
  ];

  return [circle, check];
}

async function main(): Promise<void> {
  const args = process.argv.slice(2);
  const cmd = args[0];

  const apiKey = process.env.ZOTERO_TEST_API_KEY;
  const userId = process.env.ZOTERO_TEST_USER_ID;
  const groupId = process.env.ZOTERO_TEST_GROUP_ID;

  if (!apiKey || (!userId && !groupId)) {
    console.error('Missing env vars. Set ZOTERO_TEST_API_KEY and ZOTERO_TEST_USER_ID (or ZOTERO_TEST_GROUP_ID).');
    process.exit(1);
  }

  const client = new ZoteroProbeClient({ apiKey, userId, groupId });

  if (cmd === 'upload-and-ink') {
    const pdfPath = parseArg(args, '--pdf');
    if (!pdfPath) {
      console.error('Usage: node src/index.ts upload-and-ink --pdf <path> [--rotation 0|90|180|270] [--cropbox x0,y0,x1,y1] [--state-file <json>]');
      process.exit(1);
    }
    await fs.access(pdfPath);

    const rotation = parseStrictRotation(Number(parseArg(args, '--rotation') ?? '0'));
    const cropArg = parseArg(args, '--cropbox');
    const cropVals = cropArg ? cropArg.split(',').map(Number) : [0, 0, 595, 842];
    if (cropVals.length !== 4) {
      throw new Error('--cropbox must have exactly 4 comma-separated numbers: x0,y0,x1,y1');
    }
    const cropBox: PdfCropBox = {
      x0: cropVals[0],
      y0: cropVals[1],
      x1: cropVals[2],
      y1: cropVals[3]
    };
    validateCropBox(cropBox);

    const statePath = parseArg(args, '--state-file');
    const state = await loadOrInitState(statePath);
    await saveState(statePath, state);

    const filename = path.basename(pdfPath);
    if (!state.parentItemKey) {
      const parent = await client.createTestJournalItem(
        `[Phase0 Probe] ${filename} (${new Date().toISOString()})`,
        state.parentWriteToken
      );
      state.parentItemKey = parent.key;
      await saveState(statePath, state);
    }

    if (!state.attachmentItemKey) {
      const attachment = await client.createPdfAttachmentItem(
        state.parentItemKey,
        filename,
        state.attachmentWriteToken
      );
      state.attachmentItemKey = attachment.key;
      await saveState(statePath, state);
    }

    if (!state.fileUploaded) {
      const upload = await client.uploadPdfFile(state.attachmentItemKey, pdfPath);
      state.fileUploaded = true;
      state.md5 = upload.md5;
      await saveState(statePath, state);
    }

    // Compute aspect-correct display rect (swapping visual W/H for 90°/270°)
    const screenRect = computeDisplayRectForContainer(1000, 1000, cropBox, rotation);
    const screenStrokes = buildSampleScreenStrokes(screenRect);
    const pdfStrokes = screenStrokes.map((stroke) =>
      stroke.map((pt) => screenToPdfPoint(pt, screenRect, { pageIndex: 0, cropBox, rotation }))
    );

    const visualH = rotation === 90 || rotation === 270 ? cropBox.x1 - cropBox.x0 : cropBox.y1 - cropBox.y0;
    const topOffsetPt = Math.round(visualH * 0.35);
    const inkPosition = buildInkAnnotationPosition(0, pdfStrokes, 2.0);

    if (!state.inkAnnotationKey) {
      const ink = await client.createInkAnnotation(state.attachmentItemKey, inkPosition, {
        colorHex: '#e53935',
        pageLabel: '1',
        sortIndex: formatSortIndex(0, 0, topOffsetPt),
        comment: `ZoteroPad Phase0 probe (rot=${rotation})`,
        writeToken: state.inkWriteToken
      });
      state.inkAnnotationKey = ink.key;
      await saveState(statePath, state);
    }

    console.log(JSON.stringify({
      parentItemKey: state.parentItemKey,
      attachmentItemKey: state.attachmentItemKey,
      md5: state.md5,
      inkAnnotationKey: state.inkAnnotationKey,
      strokeCount: inkPosition.paths.length
    }, null, 2));
    return;
  }

  if (cmd === 'dump-annotations') {
    const attachmentKey = parseArg(args, '--attachment');
    if (!attachmentKey) {
      console.error('Usage: node src/index.ts dump-annotations --attachment <attachmentKey>');
      process.exit(1);
    }
    const items = await client.dumpAnnotations(attachmentKey);
    console.log(JSON.stringify(items, null, 2));
    return;
  }

  console.error('Unknown command. Available commands: upload-and-ink, dump-annotations');
  process.exit(1);
}

main().catch((err: unknown) => {
  console.error(err instanceof Error ? err.message : 'Unexpected probe error');
  process.exit(1);
});

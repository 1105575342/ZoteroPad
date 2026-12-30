import { curves, uiMaterial } from '@kit.ArkUI';
import { createImmersiveGlass, NativeGlassModifier } from '../core/ui/MaterialEffects';
import { ThoughtNotebook, ThoughtNotePanel } from '../features/reader/ink/ThoughtNotePanel';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { image } from '@kit.ImageKit';
import { ShapeInfo } from '@kit.Penkit';
import { AppServices, describeSync } from '../core/AppServices';
import { OutboxTokenHelper } from '../core/model/SyncOutboxModels';
import { AttachmentFileRecord, LocalInkStroke, ZoteroItemRecord, ZoteroLibraryIdentity } from '../core/model/ZoteroModels';
import { AccountConfig, libraryKey } from '../core/storage/AccountConfigStore';
import { CanvasStroke, InkCanvasLayer } from '../features/reader/ink/InkCanvasLayer';
import {
  hasAdjustedPath, strokesToZoteroInkPayload, toLocalInkStroke,
  ZoteroInkPayload, zoteroAnnotationsToCanvasStrokes
} from '../features/reader/ink/InkSyncMapper';
import { ToolConfigSnapshot, ToolStateMachine } from '../features/reader/ink/ToolStateMachine';
import { PdfCoordinateMapper, PdfPageGeometry, Point2D, Rect2D } from '../features/reader/pdf/PdfCoordinateMapper';
import { PdfDocumentEngine, PdfDocumentMeta } from '../features/reader/pdf/PdfDocumentEngine';
import { StylusEventBridge } from '../features/reader/stylus/StylusEventBridge';

interface ReaderParams {
  attachmentParentKey?: string;
  attachmentLocalUuid?: string;
  attachmentKey: string;
  localPath: string;
  title: string;
}

function groupStrokes(strokes: CanvasStroke[]): CanvasStroke[][] {
  const groups: Map<string, CanvasStroke[]> = new Map<string, CanvasStroke[]>();
  const batches: CanvasStroke[][] = [];
  for (let i: number = 0; i < strokes.length; i++) {
    const stroke: CanvasStroke = strokes[i];
    const key: string = `${stroke.pageIndex}/${stroke.colorHex.toLowerCase()}/${stroke.widthPt}`;
    let batch: CanvasStroke[] | undefined = groups.get(key);
    if (batch === undefined) {
      batch = [];
      groups.set(key, batch);
      batches.push(batch);
    }
    batch.push(stroke);
  }
  return batches;
}

async function enqueueInk(services: AppServices, library: ZoteroLibraryIdentity,
  attachmentLocalUuid: string, payload: ZoteroInkPayload, strokes: CanvasStroke[]): Promise<void> {
  const uuid: string = util.generateRandomUUID();
  const now: number = Date.now();
  const rows: LocalInkStroke[] = strokes.map((stroke: CanvasStroke): LocalInkStroke =>
    toLocalInkStroke(stroke, uuid, payload.parentItem, now));
  // Re-resolve the UUID inside each write transaction, together with the outbox and raw paths.
  await services.rdb.saveAnnotationAtomically(library, attachmentLocalUuid, JSON.stringify(payload), rows,
    OutboxTokenHelper.generateWriteToken());
}

@Entry
@Component
struct ReaderPage {
  private engine: PdfDocumentEngine = new PdfDocumentEngine();
  private stylus: StylusEventBridge = new StylusEventBridge();
  private tools: ToolStateMachine = new ToolStateMachine();
  private account: AccountConfig | undefined = undefined;
  private attachmentKey: string = '';
  private localPath: string = '';
  private attachmentLocalUuid: string = '';
  private attachmentParentKey: string = '';
  private pageAlive: boolean = false;
  private loadGeneration: number = 0;
  private discardConfirmed: boolean = false;
  @State private penActive: boolean = false;
  @State private noteActive: boolean = false;
  @State private boxOpen: boolean = false;
  @State private notesOpen: boolean = false;
  @State private markdownPreview: boolean = false;
  @State private preview: string = '';
  @State private headerWidth: number = 960;
  @State private viewWidth: number = 1;
  @State private viewHeight: number = 1;
  @State private highlightColor: string = '#FEF08A';
  @State private notesAvailable: boolean = true;
  private notebook: ThoughtNotebook = new ThoughtNotebook();
  private palette: string[] = ['#1C1E21', '#C83E37', '#FEF08A', '#40745D', '#87668A'];
  private glass: NativeGlassModifier = new NativeGlassModifier(
    createImmersiveGlass(uiMaterial.ImmersiveStyle.THIN, '#CCFFFFFF', '#E6FFFFFF', true, true),
    '#CCFFFFFF', BlurStyle.Thin);
  private pinchAllowed: boolean = false;
  private panAllowed: boolean = false;
  private startScale: number = 1;
  private startX: number = 0;
  private readonly paperScroll: Scroller = new Scroller();
  private swipeAllowed: boolean = false;
  private verticalSwipeAllowed: boolean = false;
  private touchStartedAtTop: boolean = false;
  private touchStartedAtBottom: boolean = false;
  private scrollContentHeight: number = 0;
  private zoomAnchor: number | undefined = undefined;
  @State private fitWidth: boolean = true;

  @State private title: string = '';
  @State private message: string = '正在打开 PDF…';
  @State private saving: boolean = false;
  @State private pageCount: number = 0;
  @State private bitmap: image.PixelMap | undefined = undefined;
  @State private geometry: PdfPageGeometry = {
    pageIndex: 0, cropBox: { x0: 0, y0: 0, x1: 595, y1: 842 }, rotation: 0
  };
  @State private tool: ToolConfigSnapshot = this.tools.setPenColorHex('#1C1E21');
  @State private enableLocalSmooth: boolean = false;
  @State private enableInstantShape: boolean = false;
  @State private saved: CanvasStroke[] = [];
  @State private drafts: CanvasStroke[] = [];
  @State private redrawVersion: number = 0;
  @State private zoom: number = 1;
  @State private offsetX: number = 0;

  aboutToAppear(): void {
    this.pageAlive = true;
    const generation: number = ++this.loadGeneration;
    this.account = undefined;
    this.bitmap = undefined;
    this.saving = false;
    this.penActive = false;
    this.noteActive = false;
    this.notesAvailable = true;
    this.notebook = new ThoughtNotebook();
    this.notesOpen = false;
    this.boxOpen = false;
    this.preview = '';
    this.stylus.subscribe((_timestamp: number): void => {
      if (this.isCurrent(generation) && !this.saving && !this.penActive && !this.noteActive && !this.preview) {
        this.tool = this.tools.toggleLastUsedTool();
      }
    }, (_timestamp: number): void => {});
    void this.openDocument(generation);
  }

  onPageHide(): void {
    this.notesOpen = false;
    if (!this.notebook.flush()) {
      this.message = '想法未写入本机，请检查存储空间。';
    }
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    this.loadGeneration++;
    this.notebook.flush();
    this.stylus.unsubscribe();
    this.engine.close();
  }

  private isCurrent(generation: number): boolean {
    return this.pageAlive && generation === this.loadGeneration;
  }

  onBackPress(): boolean {
    if (this.preview) {
      this.preview = '';
      return true;
    }
    if (this.saving || this.penActive) {
      return true;
    }
    if (this.drafts.length > 0 && !this.discardConfirmed) {
      this.discardConfirmed = true;
      this.message = '本页有未保存笔迹，再次返回将放弃未保存内容。';
      return true;
    }
    return false;
  }

  private services(): Promise<AppServices> {
    return AppServices.getInstance(this.getUIContext().getHostContext() as common.UIAbilityContext);
  }

  private async openDocument(generation: number): Promise<void> {
    try {
      const params: ReaderParams = this.getUIContext().getRouter().getParams() as ReaderParams;
      if (!params || !params.attachmentKey || !params.localPath) {
        throw new Error('Missing PDF parameters');
      }
      this.title = params.title || 'PDF';
      this.attachmentKey = params.attachmentKey;
      this.attachmentLocalUuid = params.attachmentLocalUuid ?? '';
      this.attachmentParentKey = params.attachmentParentKey ?? '';
      this.localPath = params.localPath;
      const services: AppServices = await this.services();
      const account: AccountConfig | undefined = await services.accountStore.load();
      if (!account) {
        throw new Error('Missing account');
      }
      await services.runExclusiveSync<void>(async (): Promise<void> => {
        if (this.isCurrent(generation)) {
          await this.loadInk(services, account, generation);
        }
      });
      if (!this.isCurrent(generation)) {
        return;
      }
      const meta: PdfDocumentMeta = this.engine.open(params.localPath);
      let notesAvailable: boolean = true;
      try {
        const context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
        await this.notebook.open(
          context.filesDir,
          account.username + ':' + libraryKey(account) + ':' + this.attachmentLocalUuid
        );
      } catch {
        notesAvailable = false;
      }
      if (!this.isCurrent(generation)) {
        return;
      }
      this.account = account;
      this.pageCount = meta.pageCount;
      this.notesAvailable = notesAvailable;
      this.message = notesAvailable ? '' : '本机想法无法读取，已保护原文件。';
      this.showPage(0);
    } catch {
      if (this.isCurrent(generation)) {
        this.message = '无法打开文档或读取批注，请返回文献库重试。';
      }
    }
  }

  private resetView(): void {
    this.zoom = 1;
    this.offsetX = 0;
    this.cancelGestures();
    this.zoomAnchor = undefined;
    if (this.viewHeight > 1) {
      this.paperScroll.scrollTo({ xOffset: 0, yOffset: 0, animation: false });
    }
  }

  private showPage(index: number): void {
    if (!this.pageAlive || this.preview || this.saving || this.penActive || this.noteActive ||
      index < 0 || index >= this.pageCount) {
      return;
    }
    try {
      const geometry: PdfPageGeometry = this.engine.getPageGeometry(index);
      const bitmap: image.PixelMap = this.engine.renderPage(index);
      this.bitmap = bitmap;
      this.geometry = geometry;
      this.resetView();
      this.redrawVersion++;
    } catch {
      this.message = `第 ${index + 1} 页渲染失败。`;
    }
  }

  private undo(): void {
    if (this.penActive || this.saving) {
      return;
    }
    for (let i: number = this.drafts.length - 1; i >= 0; i--) {
      if (this.drafts[i].pageIndex === this.geometry.pageIndex) {
        this.drafts.splice(i, 1);
        this.redrawVersion++;
        return;
      }
    }
    this.message = '本页没有可撤销的新笔迹。';
  }

  // Resolve by the immutable UUID, never by a stale file row or the previous remote key alone.
  private async resolveKey(services: AppServices, account: AccountConfig, generation: number): Promise<string> {
    const matchesIdentity: (item: ZoteroItemRecord) => boolean = (item: ZoteroItemRecord): boolean =>
      !item.deleted && item.itemType === 'attachment' && (this.attachmentLocalUuid.length > 0 ?
        item.localUuid === this.attachmentLocalUuid :
        item.itemKey === this.attachmentKey || item.localUuid === this.attachmentKey);
    let matches: ZoteroItemRecord[] = [];
    if (this.attachmentParentKey) {
      const siblings: ZoteroItemRecord[] = await services.rdb.listAttachmentsForParent(account, this.attachmentParentKey);
      matches = siblings.filter(matchesIdentity);
    }
    // Only scan the library for legacy links or when the parent itself has been rebound.
    if (matches.length === 0) {
      const items: ZoteroItemRecord[] = await services.rdb.listItems(account);
      matches = items.filter(matchesIdentity);
    }
    if (matches.length !== 1 || !matches[0].localUuid || !matches[0].itemKey) {
      throw new Error('Attachment no longer available');
    }
    const current: ZoteroItemRecord = matches[0];
    const file: AttachmentFileRecord | undefined = await services.rdb.getAttachmentFile(account, current.itemKey);
    if (!this.isCurrent(generation) || !file || file.localPath !== this.localPath) {
      throw new Error('Attachment file changed');
    }
    this.attachmentLocalUuid = current.localUuid;
    this.attachmentParentKey = current.parentKey;
    this.attachmentKey = current.itemKey;
    return current.itemKey;
  }

  private async loadInk(services: AppServices, account: AccountConfig, generation: number): Promise<void> {
    const key: string = await this.resolveKey(services, account, generation);
    const local: LocalInkStroke[] = await services.rdb.listLocalInkStrokes(account, key);
    const records: ZoteroItemRecord[] = await services.rdb.listAnnotationsForAttachment(account, key);
    if (this.isCurrent(generation)) {
      this.saved = zoteroAnnotationsToCanvasStrokes(records, local);
      this.redrawVersion++;
    }
  }

  private restoreStroke(stroke: CanvasStroke): void {
    stroke.displayPdfPoints = stroke.rawPdfPoints.map((point: Point2D): Point2D => ({ x: point.x, y: point.y }));
  }

  private async restoreOriginal(): Promise<void> {
    const account: AccountConfig | undefined = this.account;
    if (!account || this.saving || this.penActive || !this.pageAlive) {
      return;
    }
    const generation: number = this.loadGeneration;
    const page: number = this.geometry.pageIndex;
    const adjusted: CanvasStroke[] = this.saved.filter((stroke: CanvasStroke): boolean =>
      stroke.pageIndex === page && hasAdjustedPath(stroke));
    let count: number = 0;
    for (let i: number = 0; i < this.drafts.length; i++) {
      const stroke: CanvasStroke = this.drafts[i];
      if (stroke.pageIndex === page && hasAdjustedPath(stroke)) {
        this.restoreStroke(stroke);
        count++;
      }
    }
    this.redrawVersion++;
    if (adjusted.length === 0) {
      this.message = count > 0 ? '已恢复本页草稿原迹。' : '本页没有可恢复的平滑笔迹。';
      return;
    }
    this.saving = true;
    try {
      const services: AppServices = await this.services();
      await services.runExclusiveSync<void>(async (): Promise<void> => {
        const key: string = await this.resolveKey(services, account, generation);
        const rows: LocalInkStroke[] = await services.rdb.listLocalInkStrokes(account, key, page);
        const byId: Map<string, LocalInkStroke> = new Map<string, LocalInkStroke>();
        for (let i: number = 0; i < rows.length; i++) {
          byId.set(rows[i].strokeId, rows[i]);
        }
        for (let i: number = 0; i < adjusted.length; i++) {
          if (!this.isCurrent(generation)) {
            return;
          }
          const row: LocalInkStroke | undefined = byId.get(adjusted[i].id);
          if (!row) {
            throw new Error('Missing original stroke');
          }
          row.adjustedPointsFlat = row.rawPointsFlat.slice();
          row.isBeautified = false;
          await services.rdb.saveLocalInkStroke(account, row);
          if (!this.isCurrent(generation)) {
            return;
          }
          this.restoreStroke(adjusted[i]);
        }
      });
      if (this.isCurrent(generation)) {
        this.message = '已恢复本页原迹。已保存批注仅更新本机显示。';
      }
    } catch {
      if (this.isCurrent(generation)) {
        this.message = '原迹未全部恢复，请重试。';
      }
    } finally {
      if (this.isCurrent(generation)) {
        this.redrawVersion++;
        this.saving = false;
      }
    }
  }

  private async saveDrafts(services: AppServices, account: AccountConfig, generation: number): Promise<void> {
    const key: string = await this.resolveKey(services, account, generation);
    if (!this.isCurrent(generation)) {
      return;
    }
    const groups: CanvasStroke[][] = groupStrokes(this.drafts);
    for (let i: number = 0; i < groups.length; i++) {
      const group: CanvasStroke[] = groups[i];
      const page: number = group[0].pageIndex;
      const local: CanvasStroke[][] = [];
      const payloads: ZoteroInkPayload[] = strokesToZoteroInkPayload(key, page, group,
        this.engine.getPageGeometry(page), local);
      // Replace a split stroke with its pieces before moving successful batches out of drafts.
      const pieces: CanvasStroke[] = [];
      for (let j: number = 0; j < local.length; j++) {
        for (let k: number = 0; k < local[j].length; k++) {
          pieces.push(local[j][k]);
        }
      }
      if (pieces.length !== group.length) {
        const original: Set<string> = new Set<string>(group.map((stroke: CanvasStroke): string => stroke.id));
        this.drafts = this.drafts.filter((stroke: CanvasStroke): boolean => !original.has(stroke.id)).concat(pieces);
      }
      for (let j: number = 0; j < payloads.length; j++) {
        await enqueueInk(services, account, this.attachmentLocalUuid, payloads[j], local[j]);
        if (!this.isCurrent(generation)) {
          return;
        }
        const ids: Set<string> = new Set<string>(local[j].map((stroke: CanvasStroke): string => stroke.id));
        this.drafts = this.drafts.filter((stroke: CanvasStroke): boolean => !ids.has(stroke.id));
        if (this.drafts.length === 0) {
          this.discardConfirmed = false;
        }
        this.saved = this.saved.concat(local[j]);
        this.redrawVersion++;
      }
    }
  }

  private async save(sync: boolean): Promise<void> {
    const account: AccountConfig | undefined = this.account;
    if (!account || this.saving || this.penActive || !this.bitmap || !this.pageAlive) {
      return;
    }
    const generation: number = this.loadGeneration;
    this.saving = true;
    const notesSaved: boolean = this.notebook.flush();
    this.message = '正在保存批注…';
    let localComplete: boolean = false;
    let synced: string = '';
    try {
      const services: AppServices = await this.services();
      if (!this.isCurrent(generation)) {
        return;
      }
      try {
        services.assertWriteAllowed(account);
      } catch {
        this.message = '请先在设置中确认测试库。未保存的笔迹仍在本页。';
        return;
      }
      await services.runExclusiveSync<void>(async (): Promise<void> => {
        await this.saveDrafts(services, account, generation);
      });
      if (!this.isCurrent(generation)) {
        return;
      }
      localComplete = true;
      if (!sync) {
        this.message = '已保存到本机，等待同步。';
        return;
      }
      // sync() acquires the same exclusive guard internally.
      this.message = '已保存到本机，正在同步…';
      synced = describeSync(await services.sync(account));
      if (this.isCurrent(generation)) {
        await this.loadInk(services, account, generation);
      }
      if (this.isCurrent(generation)) {
        this.message = synced;
      }
    } catch {
      if (this.isCurrent(generation)) {
        if (synced) {
          this.message = synced + ' 批注刷新失败，请重新打开文档。';
        } else {
          this.message = localComplete ? '已保存到本机，同步未启动，请稍后重试。' : '保存未完成，剩余笔迹可重新保存。';
        }
      }
    } finally {
      if (this.isCurrent(generation)) {
        if (!notesSaved) {
          this.message += ' 想法尚未写入本机。';
        }
        this.saving = false;
      }
    }
  }

  private pageRect(): Rect2D {
    const box: PdfPageGeometry = this.geometry;
    const width: number = Math.max(1, box.cropBox.x1 - box.cropBox.x0);
    const height: number = Math.max(1, box.cropBox.y1 - box.cropBox.y0);
    const rotated: boolean = box.rotation === 90 || box.rotation === 270;
    const aspect: number = rotated ? height / width : width / height;
    const target: number = this.viewWidth * 0.8;
    if (this.fitWidth) {
      return { left: 0, top: 0, width: target, height: target / aspect };
    }
    return PdfCoordinateMapper.computeDisplayRectForContainer(this.viewWidth - 24, this.viewHeight - 24,
      box.cropBox, box.rotation);
  }

  private cancelGestures(): void {
    this.pinchAllowed = false;
    this.panAllowed = false;
    this.swipeAllowed = false;
    this.verticalSwipeAllowed = false;
  }

  private canNavigate(): boolean {
    return this.pageAlive && !this.saving && !this.preview && !this.penActive && !this.noteActive &&
      this.bitmap !== undefined;
  }

  private moveView(x: number): void {
    const limit: number = Math.max(0, (this.pageRect().width * this.zoom - this.viewWidth) / 2);
    this.offsetX = Math.max(-limit, Math.min(limit, x));
  }

  private paperTopOffset(): number {
    return this.geometry.pageIndex > 0 ? 56 : 0;
  }

  private paperWrapperHeight(scale: number): number {
    return Math.max(this.viewHeight - 20, this.pageRect().height * scale);
  }

  private setZoom(value: number): void {
    if (!this.canNavigate()) {
      return;
    }
    const next: number = Math.max(0.5, Math.min(8, value));
    const ratio: number = next / this.zoom;
    if (this.viewHeight > 1 && next !== this.zoom) {
      const current: number = this.paperWrapperHeight(this.zoom);
      const target: number = this.paperWrapperHeight(next);
      if (current !== target && this.zoomAnchor === undefined) {
        const topOffset: number = this.paperTopOffset();
        const centerInPaper: number = this.paperScroll.currentOffset().yOffset - topOffset + this.viewHeight / 2;
        this.zoomAnchor = Math.max(0, Math.min(1, centerInPaper / current));
      }
    }
    this.zoom = next;
    this.moveView(this.offsetX * ratio);
  }

  private setBoxOpen(open: boolean): void {
    if (open !== this.boxOpen) {
      this.getUIContext().animateTo({ curve: curves.springMotion(0.3, 0.86) }, (): void => {
        this.boxOpen = open;
      });
    }
  }

  private selectColor(color: string): void {
    if (this.tool.activeTool === 'highlighter') {
      this.highlightColor = color;
    } else {
      this.tools.selectTool('pen');
      this.tool = this.tools.setPenColorHex(color);
    }
  }

  @Builder
  private chip(label: string, selected: boolean, action: () => void): void {
    Button(label).height(36).borderRadius(999).fontSize(14).fontWeight(FontWeight.Medium)
      .padding({ left: 10, right: 10 }).constraintSize({ minWidth: 32 })
      .backgroundColor(selected ? '#1F2024' : '#EAFFFFFF')
      .fontColor(selected ? Color.White : '#1F2024')
      .onClick(action)
  }

  @Builder
  private topBar(): void {
    Scroll() {
      Row({ space: 5 }) {
        this.chip('返回', false, (): void => {
          if (!this.onBackPress()) {
            this.getUIContext().getRouter().back();
          }
        })
        Text(this.title).layoutWeight(1).fontSize(16).fontColor('#1C1E21').fontWeight(FontWeight.Medium)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).margin({ left: 4, right: 4 })
        if (this.drafts.length > 0) {
          Text(`${this.drafts.length} 笔未保存`).fontSize(12).fontColor('#C83E37').accessibilityText('未保存笔迹')
        }
        this.chip('‹', false, (): void => { this.showPage(this.geometry.pageIndex - 1); })
        Text(`${this.bitmap ? this.geometry.pageIndex + 1 : 0} / ${this.pageCount}`).fontSize(14)
          .fontColor('#1C1E21').fontWeight(FontWeight.Medium)
        this.chip('›', false, (): void => { this.showPage(this.geometry.pageIndex + 1); })
        Divider().vertical(true).height(18).color('#E4E6EB')
        this.chip('−', false, (): void => { this.setZoom(this.zoom - 0.25); })
        this.chip(`${Math.round(this.zoom * 100)}%`, false, (): void => { this.resetView(); })
        this.chip('+', false, (): void => { this.setZoom(this.zoom + 0.25); })
        this.chip(this.fitWidth ? '适页' : '适宽', false, (): void => {
          if (this.canNavigate()) {
            this.fitWidth = !this.fitWidth;
            this.resetView();
          }
        })
        this.chip('400%', this.zoom === 4, (): void => { this.setZoom(4); })
        this.chip('批注笔', this.boxOpen, (): void => { this.setBoxOpen(!this.boxOpen); })
        this.chip('想法栏', this.notesOpen, (): void => {
          if (this.notesAvailable && this.bitmap) {
            this.notesOpen = !this.notesOpen;
          } else if (!this.notesAvailable) {
            this.message = '本机想法无法读取，已保护原文件。';
          }
        })
        this.chip('保存并同步', true, (): void => { void this.save(true); })
      }.width(Math.max(900, this.headerWidth)).padding({ left: 10, right: 10 })
    }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
    .width('calc(100% - 24vp)').height(56).margin(12)
    .attributeModifier(this.glass).borderRadius(24).clip(true)
    .border({ width: 1, color: '#E6FFFFFF' })
    .shadow({ radius: 16, offsetY: 4, color: '#141F2024' })
    .enabled(!this.penActive && !this.noteActive)
    .onAreaChange((_old: Area, area: Area): void => { this.headerWidth = Number(area.width); })
  }

  @Builder
  private inkToolbar(): void {
    Scroll() {
      Row({ space: 6 }) {
        this.chip('钢笔', this.tool.activeTool === 'pen', (): void => { this.tool = this.tools.selectTool('pen'); })
        this.chip('荧光高亮·Zotero', this.tool.activeTool === 'highlighter', (): void => {
          this.tool = this.tools.selectTool('highlighter');
        })
        this.chip('橡皮', this.tool.activeTool === 'eraser', (): void => { this.tool = this.tools.selectTool('eraser'); })
        this.chip('一笔成形', this.enableInstantShape, (): void => { this.enableInstantShape = !this.enableInstantShape; })
        this.chip('平滑', this.enableLocalSmooth, (): void => { this.enableLocalSmooth = !this.enableLocalSmooth; })
        this.chip('恢复原迹', false, (): void => { void this.restoreOriginal(); })
        ForEach(this.palette, (color: string): void => {
          Button({ type: ButtonType.Circle }).width(24).height(24).borderRadius(999).backgroundColor(color)
            .accessibilityText('墨色 ' + color)
            .border({ width: (this.tool.activeTool === 'highlighter' ? this.highlightColor : this.tool.penColorHex)
              === color ? 3 : 0, color: Color.White })
            .onClick((): void => { this.selectColor(color); })
        }, (color: string): string => color)
        this.chip(`${this.tool.activeTool === 'highlighter' ? this.tool.penWidthPt * 4 : this.tool.penWidthPt} pt`,
          false, (): void => {
            this.tool = this.tools.setPenWidthPt(this.tool.penWidthPt >= 4 ? 1 : this.tool.penWidthPt + 1);
          })
        this.chip('撤销', false, (): void => { this.undo(); })
        this.chip('仅保存', false, (): void => { void this.save(false); })
        this.chip('收起', false, (): void => { this.setBoxOpen(false); })
      }.padding({ left: 9, right: 9 })
    }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off)
    .constraintSize({ maxWidth: '96%' }).height(56).margin({ bottom: 12 })
    .attributeModifier(this.glass).borderRadius(28).clip(true)
    .border({ width: 1, color: '#E6FFFFFF' })
    .shadow({ radius: 18, offsetY: 4, color: '#201F2024' })
    .transition(TransitionEffect.OPACITY.combine(TransitionEffect.translate({ y: 24 })))
    .enabled(!this.penActive && !this.noteActive)
  }

  @Builder
  private paper(generation: number): void {
    Stack() {
      if (this.bitmap !== undefined) {
        Image(this.bitmap).width('100%').height('100%').objectFit(ImageFit.Fill).draggable(false)
          .interpolation(ImageInterpolation.High)
      }
      // Erasing is limited to drafts. Restoring saved samples changes only local rendering.
      Stack() {
        InkCanvasLayer({
          strokes: $saved, pageGeometry: this.geometry, redrawVersion: this.redrawVersion
        })
      }
      .width('100%').height('100%')
      .hitTestBehavior(HitTestMode.None)
      .blendMode(BlendMode.MULTIPLY, BlendApplyType.OFFSCREEN)

      // InkCanvasLayer accepts pen/eraser contacts. Multiply keeps text visible under yellow ink.
      Stack() {
        InkCanvasLayer({
          activeTool: this.tool.activeTool === 'highlighter' ? 'pen' : this.tool.activeTool,
          penColorHex: this.tool.activeTool === 'highlighter' ? this.highlightColor : this.tool.penColorHex,
          penWidthPt: this.tool.activeTool === 'highlighter' ? this.tool.penWidthPt * 4 : this.tool.penWidthPt,
          pageGeometry: this.geometry,
          redrawVersion: this.redrawVersion,
          enableLocalSmooth: this.enableLocalSmooth,
          enableInstantShape: this.enableInstantShape,
          strokes: $drafts,
          onPenActiveChanged: (active: boolean): void => {
            if (this.isCurrent(generation)) {
              this.penActive = active;
              if (active) {
                this.discardConfirmed = false;
                this.cancelGestures();
                this.setBoxOpen(true);
              }
            }
          },
          onInstantShape: (_id: string, shape: ShapeInfo): void => {
            if (!this.isCurrent(generation)) {
              return;
            }
            this.message = shape.shapeType === 1 ? '识别到直线，保留手写笔迹。' : '识别到椭圆，保留手写笔迹。';
          }
        })
      }
      .width('100%').height('100%')
      .blendMode(BlendMode.MULTIPLY, BlendApplyType.OFFSCREEN)
    }
    .width(this.pageRect().width).height(this.pageRect().height)
    .backgroundColor(Color.White)
    .shadow({ radius: 10, offsetY: 3, color: '#161F2024' })
    .blendMode(BlendMode.SRC_OVER, BlendApplyType.OFFSCREEN)
    .scale({ x: this.zoom, y: this.zoom })
    .translate({ x: this.offsetX })
  }

  @Builder
  private pageTurnPill(delta: number): void {
    Button(delta < 0 ? `↑ 上一页 · 第 ${this.geometry.pageIndex} 页` : `↓ 下一页 · 第 ${this.geometry.pageIndex + 2} 页`)
      .height(38).borderRadius(999).padding({ left: 18, right: 18 })
      .fontSize(13).fontWeight(FontWeight.Medium).fontColor('#3A3D44')
      .backgroundColor('#D8FFFFFF').border({ width: 1, color: '#E6FFFFFF' })
      .shadow({ radius: 10, offsetY: 2, color: '#101F2024' })
      .margin({ top: delta < 0 ? 10 : 14, bottom: delta < 0 ? 8 : 20 })
      .onClick((): void => { this.showPage(this.geometry.pageIndex + delta); })
  }

  @Builder
  private documentView(generation: number): void {
    Scroll(this.paperScroll) {
      Column() {
        if (this.geometry.pageIndex > 0) {
          this.pageTurnPill(-1)
        }
        // Reserve the transformed height in layout without allocating two 8x canvases.
        Stack() {
          this.paper(generation)
        }
        .width('100%').height(this.paperWrapperHeight(this.zoom))
        .onAreaChange((old: Area, area: Area): void => {
          const before: number = Number(old.height);
          const after: number = Number(area.height);
          if (before > 0 && before !== after && this.zoomAnchor !== undefined && this.isCurrent(generation)) {
            const center: number = this.viewHeight / 2;
            const y: number = this.paperTopOffset() + this.zoomAnchor * after - center;
            this.zoomAnchor = undefined;
            this.paperScroll.scrollTo({ xOffset: 0, yOffset: Math.max(0, y), animation: false });
          }
        })
        if (this.geometry.pageIndex + 1 < this.pageCount) {
          this.pageTurnPill(1)
        }
        if (this.boxOpen) {
          Row() {}.width('100%').height(76)
        }
      }
      .width('100%')
      .onAreaChange((_old: Area, area: Area): void => {
        this.scrollContentHeight = Number(area.height);
      })
    }
    .width('100%').height('100%').clip(true)
    .scrollable(ScrollDirection.Vertical).scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)
    .enableScrollInteraction(!this.penActive && !this.noteActive)
    .onGestureJudgeBegin((_info: GestureInfo, event: BaseGestureEvent): GestureJudgeResult => {
      return event.sourceTool === SourceTool.Pen || this.penActive || this.noteActive ?
        GestureJudgeResult.REJECT : GestureJudgeResult.CONTINUE;
    })
    .onScrollFrameBegin((offset: number, _state: ScrollState): OnScrollFrameBeginHandlerResult => {
      return { offsetRemain: this.penActive || this.noteActive || this.pinchAllowed ? 0 : offset };
    })
    .onAreaChange((_old: Area, area: Area): void => {
      this.viewWidth = Number(area.width);
      this.viewHeight = Number(area.height);
      this.moveView(this.offsetX);
    })
    .onTouch((event: TouchEvent): void => {
      if (event.type === TouchType.Cancel) {
        this.cancelGestures();
      } else if (event.type === TouchType.Down) {
        const touch: TouchObject | undefined = event.touches[0];
        const isSingleFinger: boolean = event.sourceTool === SourceTool.Finger && event.touches.length === 1 &&
          touch !== undefined && this.zoom <= 1.05 && this.canNavigate();
        // Leave edge-origin swipes to system navigation, even if the page gesture also fires.
        this.swipeAllowed = isSingleFinger && touch.x > 24 && touch.x < this.viewWidth - 24;
        const yOffset: number = this.paperScroll.currentOffset().yOffset;
        const maxScroll: number = Math.max(0, this.scrollContentHeight - this.viewHeight);
        this.touchStartedAtTop = yOffset <= 8;
        this.touchStartedAtBottom = maxScroll <= 8 || yOffset >= maxScroll - 8;
        this.verticalSwipeAllowed = isSingleFinger;
      }
    })
    .parallelGesture(
      GestureGroup(GestureMode.Parallel,
        SwipeGesture({ fingers: 1, direction: SwipeDirection.Vertical, speed: 180 })
          .allowedTypes([SourceTool.Finger])
          .onAction((event: GestureEvent): void => {
            if (!this.verticalSwipeAllowed || this.zoom > 1.05 || !this.canNavigate() || !this.isCurrent(generation)) {
              return;
            }
            if (event.angle < -30 && event.angle > -150 && this.touchStartedAtBottom) {
              this.verticalSwipeAllowed = false;
              this.showPage(this.geometry.pageIndex + 1);
            } else if (event.angle > 30 && event.angle < 150 && this.touchStartedAtTop) {
              this.verticalSwipeAllowed = false;
              this.showPage(this.geometry.pageIndex - 1);
            }
          }),
        SwipeGesture({ fingers: 1, direction: SwipeDirection.Horizontal, speed: 240 })
          .allowedTypes([SourceTool.Finger])
          .onAction((event: GestureEvent): void => {
            if (this.swipeAllowed && this.zoom <= 1.05 && this.canNavigate() && this.isCurrent(generation)) {
              this.swipeAllowed = false;
              this.showPage(this.geometry.pageIndex + (Math.abs(event.angle) > 90 ? 1 : -1));
            }
          }),
        PinchGesture({ fingers: 2 })
          .allowedTypes([SourceTool.Finger])
          .onActionStart((): void => {
            this.cancelGestures();
            this.pinchAllowed = this.canNavigate();
            this.startScale = this.zoom;
          })
          .onActionUpdate((event: GestureEvent): void => {
            if (this.pinchAllowed && this.isCurrent(generation)) {
              this.setZoom(this.startScale * event.scale);
            }
          })
          .onActionEnd((): void => { this.pinchAllowed = false; })
          .onActionCancel((): void => { this.pinchAllowed = false; }),
        PanGesture({ fingers: 1, direction: PanDirection.Horizontal })
          .allowedTypes([SourceTool.Finger])
          .onActionStart((): void => {
            this.panAllowed = this.zoom > 1.05 && this.canNavigate() && !this.pinchAllowed;
            this.startX = this.offsetX;
          })
          .onActionUpdate((event: GestureEvent): void => {
            if (this.panAllowed && this.canNavigate() && this.isCurrent(generation)) {
              this.moveView(this.startX + event.offsetX);
            }
          })
      )
    )
  }

  @Builder
  private pageHint(delta: number): void {
    Button(delta < 0 ? '↑' : '↓').width(40).height(40).padding(0).borderRadius(999)
      .fontSize(20).fontWeight(FontWeight.Medium).fontColor('#3A3D44')
      .backgroundColor('#CCFFFFFF').attributeModifier(this.glass)
      .border({ width: 1, color: '#E6FFFFFF' })
      .shadow({ radius: 10, offsetY: 3, color: '#141F2024' })
      .accessibilityText(delta < 0 ? '上一页' : '下一页')
      .position({ x: Math.max(16, this.viewWidth - 56), y: '50%' })
      .markAnchor({ y: delta < 0 ? 48 : -8 })
      .onClick((): void => { this.showPage(this.geometry.pageIndex + delta); })
  }

  private showPreview(markdown: boolean): void {
    this.markdownPreview = markdown;
    this.preview = markdown ? this.notebook.markdown(this.title, this.saved, this.drafts) :
      this.notebook.preview(this.title, this.saved, this.drafts);
  }

  @Builder
  private previewDialog(): void {
    Stack() {
      Column({ space: 12 }) {
        Row() {
          Text('结构化笔记').fontWeight(FontWeight.Bold).fontSize(18).fontColor('#1C1E21')
          Blank()
          this.chip('JSON', !this.markdownPreview, (): void => { this.showPreview(false); })
          this.chip('Markdown', this.markdownPreview, (): void => { this.showPreview(true); })
          this.chip('关闭', true, (): void => { this.preview = ''; })
        }.width('100%')
        Text('仅在本机预览，长按可复制。页码从 1 开始，批注坐标单位为 PDF 点。')
          .width('100%').fontSize(13).fontColor('#565A60')
        Scroll() {
          Text(this.preview).width('100%').fontSize(14).fontColor('#1C1E21')
            .copyOption(CopyOptions.InApp).fontFamily('monospace')
        }.width('100%').layoutWeight(1)
      }.width('78%').height('80%').padding(22).backgroundColor(Color.White).borderRadius(18)
    }.width('100%').height('100%').backgroundColor('#661C1E21').hitTestBehavior(HitTestMode.Block)
  }

  build(): void {
    Stack() {
      Column() {
        this.topBar()
        Row() {
          Stack({ alignContent: Alignment.Bottom }) {
            if (this.bitmap !== undefined) {
              this.documentView(this.loadGeneration)
              if (this.zoom <= 1.05 && !this.penActive && !this.noteActive) {
                if (this.geometry.pageIndex > 0) {
                  this.pageHint(-1)
                }
                if (this.geometry.pageIndex + 1 < this.pageCount) {
                  this.pageHint(1)
                }
              }
              if (this.boxOpen) {
                this.inkToolbar()
              }
            }
            if (this.message) {
              Text(this.message).fontSize(14).fontColor('#1C1E21').backgroundColor('#F5FAFAFA')
                .padding(10).borderRadius(12).constraintSize({ maxWidth: '90%' })
                .margin({ bottom: this.boxOpen ? 80 : 16 })
                .onClick((): void => { if (this.bitmap) { this.message = ''; } })
            }
          }.layoutWeight(1).height('100%').clip(true)
          if (this.bitmap && this.notesAvailable) {
            Stack() {
              ThoughtNotePanel({
                notebook: this.notebook, page: this.geometry.pageIndex + 1, panelVisible: this.notesOpen,
                onCollapse: (): void => { if (!this.penActive) { this.notesOpen = false; } },
                onPreview: (): void => {
                  if (!this.penActive) {
                    this.showPreview(false);
                  }
                },
                onContact: (active: boolean): void => {
                  this.noteActive = active;
                  if (active) {
                    this.cancelGestures();
                  }
                },
                onFailure: (): void => { this.message = '想法未写入本机，请检查存储空间。'; }
              })
            }.width(324).height('calc(100% - 12vp)').margin({ right: 12, bottom: 12 })
            .attributeModifier(this.glass).borderRadius(24).clip(true)
            .border({ width: 1, color: '#E6FFFFFF' })
            .shadow({ radius: 16, offsetY: 4, color: '#141F2024' })
            .visibility(this.notesOpen ? Visibility.Visible : Visibility.None)
          }
        }.width('100%').layoutWeight(1)
      }.width('100%').height('100%').enabled(!this.saving && !this.preview)
      if (this.preview) {
        this.previewDialog()
      }
    }.width('100%').height('100%')
    .backgroundColor('#EAECEF')
    .linearGradient({ direction: GradientDirection.Bottom, colors: [['#70FFFFFF', 0], ['#00FFFFFF', 0.38]] })
  }
}

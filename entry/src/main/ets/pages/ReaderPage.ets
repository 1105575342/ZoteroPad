import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { image } from '@kit.ImageKit';
import { ShapeInfo } from '@kit.Penkit';
import { AppServices, describeSync } from '../core/AppServices';
import { OutboxTokenHelper } from '../core/model/SyncOutboxModels';
import { AttachmentFileRecord, LocalInkStroke, ZoteroItemRecord, ZoteroLibraryIdentity } from '../core/model/ZoteroModels';
import { AccountConfig } from '../core/storage/AccountConfigStore';
import { CanvasStroke, InkCanvasLayer } from '../features/reader/ink/InkCanvasLayer';
import {
  hasAdjustedPath, strokesToZoteroInkPayload, toLocalInkStroke,
  ZoteroInkPayload, zoteroAnnotationsToCanvasStrokes
} from '../features/reader/ink/InkSyncMapper';
import { ReaderToolKind, ToolConfigSnapshot, ToolStateMachine } from '../features/reader/ink/ToolStateMachine';
import { PdfPageGeometry, Point2D } from '../features/reader/pdf/PdfCoordinateMapper';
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
  private penActive: boolean = false;
  private pinchAllowed: boolean = false;
  private panAllowed: boolean = false;
  private startScale: number = 1;
  private startX: number = 0;
  private startY: number = 0;

  @State private title: string = '';
  @State private message: string = '正在打开 PDF…';
  @State private saving: boolean = false;
  @State private pageCount: number = 0;
  @State private bitmap: image.PixelMap | undefined = undefined;
  @State private geometry: PdfPageGeometry = {
    pageIndex: 0, cropBox: { x0: 0, y0: 0, x1: 595, y1: 842 }, rotation: 0
  };
  @State private tool: ToolConfigSnapshot = this.tools.getSnapshot();
  @State private enableLocalSmooth: boolean = false;
  @State private enableInstantShape: boolean = false;
  @State private saved: CanvasStroke[] = [];
  @State private drafts: CanvasStroke[] = [];
  @State private redrawVersion: number = 0;
  @State private zoom: number = 1;
  @State private offsetX: number = 0;
  @State private offsetY: number = 0;

  aboutToAppear(): void {
    this.pageAlive = true;
    const generation: number = ++this.loadGeneration;
    this.account = undefined;
    this.bitmap = undefined;
    this.saving = false;
    this.penActive = false;
    this.stylus.subscribe((_timestamp: number): void => {
      if (this.isCurrent(generation) && !this.saving && !this.penActive) {
        this.tool = this.tools.toggleLastUsedTool();
      }
    }, (_timestamp: number): void => {});
    void this.openDocument(generation);
  }

  aboutToDisappear(): void {
    this.pageAlive = false;
    this.loadGeneration++;
    this.stylus.unsubscribe();
    this.engine.close();
  }

  private isCurrent(generation: number): boolean {
    return this.pageAlive && generation === this.loadGeneration;
  }

  onBackPress(): boolean {
    const generation: number = this.loadGeneration;
    if (this.saving || this.penActive) {
      return true;
    }
    if (this.drafts.length === 0) {
      return false;
    }
    this.getUIContext().showAlertDialog({
      title: '还有未保存的笔迹',
      message: '直接离开会丢失未保存的笔迹。',
      primaryButton: { value: '继续编辑', action: (): void => {} },
      secondaryButton: { value: '放弃并离开', action: (): void => {
        if (this.isCurrent(generation) && !this.saving) {
          this.getUIContext().getRouter().back();
        }
      } }
    });
    return true;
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
      this.account = account;
      const meta: PdfDocumentMeta = this.engine.open(params.localPath);
      this.pageCount = meta.pageCount;
      this.message = '';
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
    this.offsetY = 0;
  }

  private showPage(index: number): void {
    if (this.saving || this.penActive || index < 0 || index >= this.pageCount) {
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
    const matchesIdentity = (item: ZoteroItemRecord): boolean =>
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
        this.saving = false;
      }
    }
  }

  @Builder
  private toolButton(label: string, kind: ReaderToolKind): void {
    Button(label)
      .backgroundColor(this.tool.activeTool === kind ? '#146762' : '#E2EDEE')
      .fontColor(this.tool.activeTool === kind ? Color.White : '#145754')
      .onClick((): void => { this.tool = this.tools.selectTool(kind); })
  }

  @Builder
  private inkToolbar(): void {
    Scroll() {
      Row({ space: 10 }) {
        this.toolButton('钢笔', 'pen')
        this.toolButton('橡皮', 'eraser')
        this.toolButton('高亮', 'highlighter')
        Button(`笔宽 ${this.tool.activeTool === 'highlighter' ? this.tool.penWidthPt * 4 : this.tool.penWidthPt} pt`)
          .onClick((): void => {
            this.tool = this.tools.setPenWidthPt(this.tool.penWidthPt >= 4 ? 1 : this.tool.penWidthPt + 1);
          })
        Button('撤销').enabled(this.drafts.length > 0).onClick((): void => { this.undo(); })
        Button('恢复原迹').onClick((): void => { void this.restoreOriginal(); })
        Text('平滑')
        Toggle({ type: ToggleType.Switch, isOn: this.enableLocalSmooth })
          .onChange((value: boolean): void => { this.enableLocalSmooth = value; })
        Text('图形识别')
        Toggle({ type: ToggleType.Switch, isOn: this.enableInstantShape })
          .onChange((value: boolean): void => { this.enableInstantShape = value; })
      }
    }
    .scrollable(ScrollDirection.Horizontal)
    .scrollBar(BarState.Off)
    .width('100%')
  }

  @Builder
  private documentView(generation: number): void {
    Stack() {
      Stack() {
        if (this.bitmap !== undefined) {
          Image(this.bitmap)
            .width('100%').height('100%').objectFit(ImageFit.Contain).draggable(false)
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
            penColorHex: this.tool.activeTool === 'highlighter' ? this.tool.highlightColorHex : this.tool.penColorHex,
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
                  this.pinchAllowed = false;
                  this.panAllowed = false;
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
      .width('100%').height('100%')
      .blendMode(BlendMode.SRC_OVER, BlendApplyType.OFFSCREEN)
      .scale({ x: this.zoom, y: this.zoom })
      .translate({ x: this.offsetX, y: this.offsetY })
    }
    .width('100%')
    .layoutWeight(1)
    .backgroundColor('#E4EBF0')
    .clip(true)
    .gesture(
      GestureGroup(GestureMode.Parallel,
        PinchGesture({ fingers: 2 })
          .allowedTypes([SourceTool.Finger])
          .onActionStart((): void => {
            this.pinchAllowed = !this.penActive;
            this.startScale = this.zoom;
          })
          .onActionUpdate((event: GestureEvent): void => {
            if (this.penActive || !this.pinchAllowed || !this.isCurrent(generation)) {
              return;
            }
            this.zoom = Math.max(1, Math.min(5, this.startScale * event.scale));
            if (this.zoom === 1) {
              this.resetView();
            }
          }),
        PanGesture({ fingers: 1 })
          .allowedTypes([SourceTool.Finger])
          .onActionStart((): void => {
            this.panAllowed = !this.penActive;
            this.startX = this.offsetX;
            this.startY = this.offsetY;
          })
          .onActionUpdate((event: GestureEvent): void => {
            if (this.penActive || !this.panAllowed || !this.isCurrent(generation)) {
              return;
            }
            this.offsetX = this.startX + event.offsetX;
            this.offsetY = this.startY + event.offsetY;
          })
      )
    )
  }

  build(): void {
    Column({ space: 10 }) {
      Row({ space: 12 }) {
        Button('返回')
          .onClick((): void => {
            if (!this.onBackPress()) {
              this.getUIContext().getRouter().back();
            }
          })
        Text(this.title)
          .fontSize(18).fontWeight(FontWeight.Medium).layoutWeight(1)
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Button('仅保存')
          .enabled(this.drafts.length > 0)
          .onClick((): void => { void this.save(false); })
        Button('保存并同步批注')
          .backgroundColor('#146762')
          .enabled(this.bitmap !== undefined)
          .onClick((): void => { void this.save(true); })
      }
      .width('100%')
      if (this.bitmap !== undefined) {
        this.inkToolbar()
        this.documentView(this.loadGeneration)
        Row({ space: 12 }) {
          Button('上一页')
            .enabled(this.geometry.pageIndex > 0)
            .onClick((): void => { this.showPage(this.geometry.pageIndex - 1); })
          Text(`${this.geometry.pageIndex + 1} / ${this.pageCount}`).fontWeight(FontWeight.Medium)
          Button('下一页')
            .enabled(this.geometry.pageIndex + 1 < this.pageCount)
            .onClick((): void => { this.showPage(this.geometry.pageIndex + 1); })
          Button(`${Math.round(this.zoom * 100)}% · 复位`)
            .onClick((): void => {
              if (!this.penActive) {
                this.resetView();
              }
            })
          Text(`未保存 ${this.drafts.length} 笔`).fontSize(14).fontColor('#315670')
        }
        .width('100%').justifyContent(FlexAlign.Center)
      }
      Text(this.message || '橡皮和撤销仅作用于本页未保存的笔迹。')
        .fontSize(14).fontColor('#516578').maxLines(2)
    }
    .width('100%').height('100%').padding(12)
    .enabled(!this.saving)
  }
}

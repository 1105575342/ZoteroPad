import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { picker, fileIo } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { CanvasStroke, InkCanvasLayer, InkCanvasStats } from '../features/reader/ink/InkCanvasLayer';
import { ReaderToolKind, ToolStateMachine } from '../features/reader/ink/ToolStateMachine';
import { StylusEventBridge } from '../features/reader/stylus/StylusEventBridge';
import { PdfProbeHelper, PdfProbeResult } from '../features/reader/pdf/PdfProbeHelper';
import { PdfPageGeometry } from '../features/reader/pdf/PdfCoordinateMapper';

@Entry
@Component
struct ProbeStylusPage {
  private toolState: ToolStateMachine = new ToolStateMachine();
  private stylusBridge: StylusEventBridge = new StylusEventBridge();
  private isDisappeared: boolean = false;

  @State private probing: boolean = false;
  @State activeTool: ReaderToolKind = 'pen';
  @State previousTool: ReaderToolKind = 'eraser';
  @State penColorHex: string = '#E53935';
  @State penWidthPt: number = 2.0;
  @State strokes: CanvasStroke[] = [];
  @State redrawVersion: number = 0;
  @State pageGeometry: PdfPageGeometry = {
    pageIndex: 0,
    cropBox: { x0: 0, y0: 0, x1: 595, y1: 842 },
    rotation: 0
  };
  @State zoomScale: number = 1.0;
  @State panOffsetX: number = 0;
  @State panOffsetY: number = 0;
  @State pdfPixelMap: image.PixelMap | undefined = undefined;
  @State pdfSummary: string = '未加载 PDF（默认按 A4 595x842pt 坐标网格；点击“选择PDF”加载真实文档）';
  @State deviceSummary: string = '';
  @State stylusStatusText: string = '';
  @State statsText: string = 'Pen:0 | Hist:0 | Pred:false(0) | FingerIgnored:0';
  @State eventLogs: string[] = [];

  private baseScale: number = 1.0;
  private baseOffsetX: number = 0;
  private baseOffsetY: number = 0;

  aboutToAppear(): void {
    this.isDisappeared = false;
    this.deviceSummary =
      `型号:${deviceInfo.productModel} (${deviceInfo.marketName}) | OS:${deviceInfo.osFullName} | API:${deviceInfo.sdkApiVersion}`;

    const status = this.stylusBridge.subscribe(
      (timestamp: number) => {
        const snap = this.toolState.toggleLastUsedTool();
        this.activeTool = snap.activeTool;
        this.previousTool = snap.previousTool;
        this.pushLog(`[doubleTap] ts=${timestamp} -> active=${snap.activeTool}, prev=${snap.previousTool}`);
      },
      (timestamp: number) => {
        this.pushLog(`[squeeze] ts=${timestamp} (M-Pencil Pro 轻捏事件触发)`);
      }
    );
    this.stylusStatusText =
      `doubleTap=${status.doubleTapSubscribed} | squeeze=${status.squeezeSubscribed}` +
      (status.errorMessage.length > 0 ? ` | ${status.errorMessage}` : '');
  }

  aboutToDisappear(): void {
    this.isDisappeared = true;
    this.stylusBridge.unsubscribe();
    this.releasePixelMapSafely(this.pdfPixelMap);
    this.pdfPixelMap = undefined;
  }

  private releasePixelMapSafely(pm: image.PixelMap | undefined): void {
    if (pm !== undefined) {
      pm.release().catch(() => {
        // Ignore async release error during teardown.
      });
    }
  }

  private pushLog(line: string): void {
    const next = [`${new Date().toTimeString().slice(0, 8)} ${line}`].concat(this.eventLogs);
    this.eventLogs = next.slice(0, 30);
  }

  private selectTool(tool: ReaderToolKind): void {
    const snap = this.toolState.selectTool(tool);
    this.activeTool = snap.activeTool;
    this.previousTool = snap.previousTool;
    this.pushLog(`[tool] active=${snap.activeTool}, prev=${snap.previousTool}`);
  }

  private async pickAndProbePdf(): Promise<void> {
    if (this.probing) {
      return;
    }
    this.probing = true;
    let destPath: string = '';
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const docPicker = new picker.DocumentViewPicker(ctx);
      const selectOpts = new picker.DocumentSelectOptions();
      selectOpts.maxSelectNumber = 1;
      selectOpts.fileSuffixFilters = ['.pdf'];
      const uris = await docPicker.select(selectOpts);
      if (this.isDisappeared || uris.length === 0) {
        return;
      }

      const srcFile: fileIo.File = await fileIo.open(uris[0], fileIo.OpenMode.READ_ONLY);
      try {
        destPath = ctx.cacheDir + '/' + util.generateRandomUUID() + '.pdf';
        const destFile: fileIo.File = await fileIo.open(destPath, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE);
        try {
          await fileIo.copyFile(srcFile.fd, destFile.fd);
        } finally {
          await fileIo.close(destFile.fd);
        }
      } finally {
        await fileIo.close(srcFile.fd);
      }
      if (this.isDisappeared) {
        return;
      }

      const res: PdfProbeResult = PdfProbeHelper.probeLocalPdf(destPath);
      if (res.success) {
        const oldPm = this.pdfPixelMap;
        this.pdfPixelMap = res.pixelMap;
        this.releasePixelMapSafely(oldPm);
        this.pageGeometry = {
          pageIndex: 0,
          cropBox: res.page0CropBox,
          rotation: res.page0Rotation
        };
        this.strokes = [];
        this.zoomScale = 1.0;
        this.panOffsetX = 0;
        this.panOffsetY = 0;
        this.redrawVersion += 1;
        this.pdfSummary =
          `PDF OK: ${res.pageCount}页 | Crop=[${res.page0CropBox.x0.toFixed(0)},${res.page0CropBox.y0.toFixed(0)},${res.page0CropBox.x1.toFixed(0)},${res.page0CropBox.y1.toFixed(0)}] | rot=${res.page0Rotation}° | annots=${res.page0AnnotationCount} | ${res.renderMs}ms`;
        this.pushLog(`[pdf] ${this.pdfSummary}`);
      } else {
        this.releasePixelMapSafely(res.pixelMap);
        this.pdfSummary = `PDF 失败: ${res.errorMessage}`;
        this.pushLog(`[pdf-err] ${res.errorMessage}`);
      }
    } catch (err) {
      if (!this.isDisappeared) {
        this.pdfSummary = `选择/解析PDF异常: ${err}`;
        this.pushLog(`[pdf-exc] ${err}`);
      }
    } finally {
      if (destPath) {
        try {
          await fileIo.unlink(destPath);
        } catch {
          // The temporary copy may not have been created.
        }
      }
      if (!this.isDisappeared) {
        this.probing = false;
      }
    }
  }

  build() {
    Column({ space: 8 }) {
      Column({ space: 4 }) {
        Text(this.deviceSummary)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
        Text(`笔事件订阅: ${this.stylusStatusText}`)
          .fontSize(11)
          .fontColor('#555555')
        Text(this.pdfSummary)
          .fontSize(11)
          .fontColor('#1565C0')
      }
      .width('100%')
      .padding(10)
      .backgroundColor('#F5F7FA')
      .borderRadius(8)

      Row({ space: 8 }) {
        Button(this.activeTool === 'pen' ? '● 钢笔' : '钢笔')
          .onClick(() => this.selectTool('pen'))
        Button(this.activeTool === 'eraser' ? '● 橡皮' : '橡皮')
          .onClick(() => this.selectTool('eraser'))
        Button(this.activeTool === 'highlighter' ? '● 高亮' : '高亮')
          .onClick(() => this.selectTool('highlighter'))
        Button(`粗细 ${this.penWidthPt}pt`)
          .onClick(() => {
            this.penWidthPt = this.penWidthPt >= 6.0 ? 1.5 : this.penWidthPt + 1.5;
          })
        Button('撤销')
          .onClick(() => {
            if (this.strokes.length > 0) {
              this.strokes.pop();
              this.redrawVersion += 1;
              this.pushLog('[undo] popped last stroke & redrew');
            }
          })
        Button('清空')
          .onClick(() => {
            this.strokes = [];
            this.zoomScale = 1.0;
            this.panOffsetX = 0;
            this.panOffsetY = 0;
            this.redrawVersion += 1;
            this.pushLog('[clear] cleared strokes & reset viewport');
          })
        Button('选择PDF')
          .enabled(!this.probing)
          .onClick(() => {
            void this.pickAndProbePdf();
          })
      }
      .width('100%')

      Stack() {
        if (this.pdfPixelMap !== undefined) {
          Image(this.pdfPixelMap)
            .width('100%')
            .height('100%')
            .objectFit(ImageFit.Contain)
        } else {
          Column() {
            Text('使用 M-Pencil 在页面区域书写/画圈；用手指双指缩放/拖动测试笔手隔离')
              .fontSize(14)
              .fontColor('#888888')
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .backgroundColor('#FFFFFF')
        }

        InkCanvasLayer({
          activeTool: this.activeTool,
          penColorHex: this.penColorHex,
          penWidthPt: this.penWidthPt,
          pageGeometry: this.pageGeometry,
          redrawVersion: this.redrawVersion,
          strokes: $strokes,
          onStatsUpdated: (stats: InkCanvasStats) => {
            this.statsText =
              `Pen:${stats.totalPenEvents} | Hist:${stats.totalHistoricalPoints} | Pred:${stats.predictionAvailable}(${stats.predictionHits}) | FingerIgnored:${stats.ignoredFingerEvents}`;
          },
          onStrokeCommitted: (stroke: CanvasStroke) => {
            this.pushLog(`[stroke] id=${stroke.id} pdfPts=${stroke.rawPdfPoints.length} w=${stroke.widthPt}pt`);
          },
          onStrokeErased: (strokeId: string) => {
            this.pushLog(`[erase] removed=${strokeId}`);
          }
        })
      }
      .width('100%')
      .layoutWeight(1)
      .border({ width: 1, color: '#CFD8DC', radius: 8 })
      .clip(true)
      .scale({ x: this.zoomScale, y: this.zoomScale })
      .translate({ x: this.panOffsetX, y: this.panOffsetY })
      .gesture(
        GestureGroup(GestureMode.Parallel,
          PinchGesture({ fingers: 2 })
            .allowedTypes([SourceTool.Finger])
            .onActionStart(() => {
              this.baseScale = this.zoomScale;
            })
            .onActionUpdate((event: GestureEvent) => {
              this.zoomScale = Math.min(Math.max(this.baseScale * event.scale, 0.5), 4.0);
            }),
          PanGesture({ fingers: 1 })
            .allowedTypes([SourceTool.Finger])
            .onActionStart(() => {
              this.baseOffsetX = this.panOffsetX;
              this.baseOffsetY = this.panOffsetY;
            })
            .onActionUpdate((event: GestureEvent) => {
              this.panOffsetX = this.baseOffsetX + event.offsetX;
              this.panOffsetY = this.baseOffsetY + event.offsetY;
            })
        )
      )

      Column({ space: 4 }) {
        Text(`实时遥测: ${this.statsText} | Zoom:${this.zoomScale.toFixed(2)}x | 笔画数:${this.strokes.length}`)
          .fontSize(11)
          .fontColor('#2E7D32')
        List() {
          ForEach(this.eventLogs, (item: string) => {
            ListItem() {
              Text(item)
                .fontSize(11)
                .fontFamily('monospace')
            }
          })
        }
        .width('100%')
        .height(110)
      }
      .width('100%')
      .padding(8)
      .backgroundColor('#F8F9FA')
      .borderRadius(8)
    }
    .width('100%')
    .height('100%')
    .padding(12)
    .focusable(true)
    .onKeyEvent((event: KeyEvent) => {
      this.pushLog(`[keyEvent] type=${event.type} keyCode=${event.keyCode} keyText=${event.keyText}`);
    })
  }
}

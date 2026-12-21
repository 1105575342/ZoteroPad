import { PointPredictor } from '@kit.Penkit';
import {
  PdfCoordinateMapper,
  PdfPageGeometry,
  Point2D,
  Rect2D
} from '../pdf/PdfCoordinateMapper';
import { HitTestHelper } from './HitTestHelper';
import { ReaderToolKind } from './ToolStateMachine';

/**
 * Stroke persisted in canonical PDF user-space coordinates (pt),
 * so zoom, viewport resize, and cross-device sync stay geometrically exact.
 */
export interface CanvasStroke {
  id: string;
  pageIndex: number;
  colorHex: string;
  widthPt: number;
  rawPdfPoints: Point2D[];
  displayPdfPoints: Point2D[];
}

export interface InkCanvasStats {
  totalPenEvents: number;
  totalHistoricalPoints: number;
  predictionAvailable: boolean;
  predictionHits: number;
  ignoredFingerEvents: number;
}

@Component
export struct InkCanvasLayer {
  @Prop @Watch('onToolChanged') activeTool: ReaderToolKind = 'pen';
  @Prop penColorHex: string = '#E53935';
  @Prop penWidthPt: number = 2.0;
  @Prop @Watch('onGeometryChanged') pageGeometry: PdfPageGeometry = {
    pageIndex: 0,
    cropBox: { x0: 0, y0: 0, x1: 595, y1: 842 },
    rotation: 0
  };
  @Prop @Watch('onRedrawRequested') redrawVersion: number = 0;
  @Link strokes: CanvasStroke[];
  onStatsUpdated?: (stats: InkCanvasStats) => void;
  onStrokeCommitted?: (stroke: CanvasStroke) => void;
  onStrokeErased?: (strokeId: string) => void;

  private settings: RenderingContextSettings = new RenderingContextSettings(true);
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(this.settings);
  private predictor: PointPredictor | undefined = undefined;
  private activeStroke: CanvasStroke | undefined = undefined;
  private activeTouchId: number = -1;
  private activeToolLocked: ReaderToolKind = 'pen';
  private predictedPdfPoint: Point2D | undefined = undefined;
  private canvasWidth: number = 0;
  private canvasHeight: number = 0;
  private stats: InkCanvasStats = {
    totalPenEvents: 0,
    totalHistoricalPoints: 0,
    predictionAvailable: false,
    predictionHits: 0,
    ignoredFingerEvents: 0
  };

  aboutToAppear(): void {
    try {
      this.predictor = new PointPredictor();
      this.stats.predictionAvailable = true;
    } catch {
      this.predictor = undefined;
      this.stats.predictionAvailable = false;
    }
  }

  private onRedrawRequested(): void {
    // External undo/clear/document switch: drop any in-flight transient stroke and repaint.
    this.cancelInFlightStroke();
    this.redraw();
  }

  private onGeometryChanged(): void {
    this.cancelInFlightStroke();
    this.redraw();
  }

  private onToolChanged(): void {
    if (this.activeStroke !== undefined && this.activeTool !== this.activeToolLocked) {
      this.cancelInFlightStroke();
      this.redraw();
    }
  }

  private cancelInFlightStroke(): void {
    this.activeStroke = undefined;
    this.predictedPdfPoint = undefined;
    this.activeTouchId = -1;
  }

  private getPageDisplayRect(): Rect2D {
    return PdfCoordinateMapper.computeDisplayRectForContainer(
      this.canvasWidth,
      this.canvasHeight,
      this.pageGeometry.cropBox,
      this.pageGeometry.rotation
    );
  }

  private getScreenScalePxPerPt(pageRect: Rect2D): number {
    const cropW = Math.max(this.pageGeometry.cropBox.x1 - this.pageGeometry.cropBox.x0, 1);
    const cropH = Math.max(this.pageGeometry.cropBox.y1 - this.pageGeometry.cropBox.y0, 1);
    const visualW = (this.pageGeometry.rotation === 90 || this.pageGeometry.rotation === 270) ? cropH : cropW;
    return pageRect.width / visualW;
  }

  private redraw(): void {
    if (this.canvasWidth <= 0 || this.canvasHeight <= 0) {
      return;
    }
    const pageRect = this.getPageDisplayRect();
    const pxPerPt = this.getScreenScalePxPerPt(pageRect);
    this.ctx.clearRect(0, 0, this.canvasWidth, this.canvasHeight);

    for (let i = 0; i < this.strokes.length; i++) {
      const s = this.strokes[i];
      if (s.pageIndex === this.pageGeometry.pageIndex) {
        this.drawPdfStroke(s.displayPdfPoints, s.colorHex, Math.max(1, s.widthPt * pxPerPt), pageRect);
      }
    }
    if (this.activeStroke !== undefined) {
      const pts = this.activeStroke.displayPdfPoints.slice();
      if (this.predictedPdfPoint !== undefined) {
        pts.push(this.predictedPdfPoint);
      }
      this.drawPdfStroke(
        pts,
        this.activeStroke.colorHex,
        Math.max(1, this.activeStroke.widthPt * pxPerPt),
        pageRect
      );
    }
  }

  private drawPdfStroke(pdfPoints: Point2D[], colorHex: string, widthVp: number, pageRect: Rect2D): void {
    if (pdfPoints.length < 2) {
      return;
    }
    this.ctx.save();
    this.ctx.strokeStyle = colorHex;
    this.ctx.lineWidth = widthVp;
    this.ctx.lineCap = 'round';
    this.ctx.lineJoin = 'round';
    this.ctx.beginPath();
    const firstScreen = PdfCoordinateMapper.pdfToScreenPoint(pdfPoints[0], pageRect, this.pageGeometry);
    this.ctx.moveTo(firstScreen.x, firstScreen.y);
    for (let i = 1; i < pdfPoints.length; i++) {
      const ptScreen = PdfCoordinateMapper.pdfToScreenPoint(pdfPoints[i], pageRect, this.pageGeometry);
      this.ctx.lineTo(ptScreen.x, ptScreen.y);
    }
    this.ctx.stroke();
    this.ctx.restore();
  }

  private findTouchById(event: TouchEvent, touchId: number): TouchObject | undefined {
    for (let i = 0; i < event.changedTouches.length; i++) {
      if (event.changedTouches[i].id === touchId) {
        return event.changedTouches[i];
      }
    }
    for (let i = 0; i < event.touches.length; i++) {
      if (event.touches[i].id === touchId) {
        return event.touches[i];
      }
    }
    return undefined;
  }

  private handleEraseAt(pdfPt: Point2D, pageRect: Rect2D): void {
    const pxPerPt = Math.max(this.getScreenScalePxPerPt(pageRect), 0.1);
    const tolerancePt = Math.max(10 / pxPerPt, this.penWidthPt * 2.5);
    for (let i = this.strokes.length - 1; i >= 0; i--) {
      const candidate = this.strokes[i];
      if (candidate.pageIndex === this.pageGeometry.pageIndex &&
        HitTestHelper.hitsStroke(pdfPt, candidate.displayPdfPoints, tolerancePt)) {
        const removedId = candidate.id;
        this.strokes.splice(i, 1);
        if (this.onStrokeErased !== undefined) {
          this.onStrokeErased(removedId);
        }
        this.redraw();
        break;
      }
    }
  }

  private handlePenTouch(event: TouchEvent): void {
    this.stats.totalPenEvents += 1;

    // Handle Cancel unconditionally even when touch arrays are empty (P1-07).
    if (event.type === TouchType.Cancel) {
      this.cancelInFlightStroke();
      this.redraw();
      this.emitStats();
      return;
    }

    const pageRect = this.getPageDisplayRect();

    if (event.type === TouchType.Down) {
      const downTouch = event.changedTouches.length > 0 ? event.changedTouches[0] : event.touches[0];
      if (downTouch === undefined) {
        this.emitStats();
        return;
      }
      const downScreen: Point2D = { x: downTouch.x, y: downTouch.y };
      // Ignore stylus down in letterbox margin outside actual PDF page bounds (P1-02).
      if (!PdfCoordinateMapper.isPointInsideRect(downScreen, pageRect)) {
        this.emitStats();
        return;
      }

      this.activeTouchId = downTouch.id;
      this.activeToolLocked = this.activeTool;
      const downPdf = PdfCoordinateMapper.screenToPdfPoint(downScreen, pageRect, this.pageGeometry);

      if (this.activeToolLocked === 'eraser') {
        this.handleEraseAt(downPdf, pageRect);
        this.emitStats();
        return;
      }
      if (this.activeToolLocked !== 'pen') {
        this.emitStats();
        return;
      }

      const id = `stroke_${Date.now()}_${Math.floor(Math.random() * 10000)}`;
      this.activeStroke = {
        id,
        pageIndex: this.pageGeometry.pageIndex,
        colorHex: this.penColorHex,
        widthPt: this.penWidthPt,
        rawPdfPoints: [downPdf],
        displayPdfPoints: [downPdf]
      };
      this.predictedPdfPoint = undefined;
      this.redraw();
      this.emitStats();
      return;
    }

    // Move or Up: strictly match locked touch ID (P1-06).
    if (this.activeTouchId < 0) {
      this.emitStats();
      return;
    }
    const matchedTouch = this.findTouchById(event, this.activeTouchId);
    if (matchedTouch === undefined) {
      this.emitStats();
      return;
    }
    const currentPdf = PdfCoordinateMapper.screenToPdfPoint(
      { x: matchedTouch.x, y: matchedTouch.y },
      pageRect,
      this.pageGeometry
    );

    if (this.activeToolLocked === 'eraser') {
      this.handleEraseAt(currentPdf, pageRect);
      if (event.type === TouchType.Up) {
        this.activeTouchId = -1;
      }
      this.emitStats();
      return;
    }

    if (event.type === TouchType.Move && this.activeStroke !== undefined) {
      const history = event.getHistoricalPoints();
      if (history !== undefined && history.length > 0) {
        for (let i = 0; i < history.length; i++) {
          if (history[i].touchObject.id === this.activeTouchId) {
            this.stats.totalHistoricalPoints += 1;
            const hpPdf = PdfCoordinateMapper.screenToPdfPoint(
              { x: history[i].touchObject.x, y: history[i].touchObject.y },
              pageRect,
              this.pageGeometry
            );
            this.activeStroke.rawPdfPoints.push(hpPdf);
            this.activeStroke.displayPdfPoints.push(hpPdf);
          }
        }
      }
      this.activeStroke.rawPdfPoints.push(currentPdf);
      this.activeStroke.displayPdfPoints.push(currentPdf);

      if (this.predictor !== undefined) {
        try {
          const pred = this.predictor.getPredictionPoint(event);
          if (pred !== undefined && typeof pred.x === 'number' && typeof pred.y === 'number') {
            this.predictedPdfPoint = PdfCoordinateMapper.screenToPdfPoint(
              { x: pred.x, y: pred.y },
              pageRect,
              this.pageGeometry
            );
            this.stats.predictionHits += 1;
          }
        } catch {
          this.predictedPdfPoint = undefined;
        }
      }
      this.redraw();
    } else if (event.type === TouchType.Up && this.activeStroke !== undefined) {
      // Append final Up point before committing (P1-07).
      this.activeStroke.rawPdfPoints.push(currentPdf);
      this.activeStroke.displayPdfPoints.push(currentPdf);
      const committed = this.activeStroke;
      this.cancelInFlightStroke();
      if (committed.rawPdfPoints.length >= 2) {
        this.strokes.push(committed);
        if (this.onStrokeCommitted !== undefined) {
          this.onStrokeCommitted(committed);
        }
      }
      this.redraw();
    }
    this.emitStats();
  }

  private emitStats(): void {
    if (this.onStatsUpdated !== undefined) {
      this.onStatsUpdated({
        totalPenEvents: this.stats.totalPenEvents,
        totalHistoricalPoints: this.stats.totalHistoricalPoints,
        predictionAvailable: this.stats.predictionAvailable,
        predictionHits: this.stats.predictionHits,
        ignoredFingerEvents: this.stats.ignoredFingerEvents
      });
    }
  }

  build() {
    Canvas(this.ctx)
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Transparent)
      .onAreaChange((_oldVal: Area, newVal: Area) => {
        this.canvasWidth = Number(newVal.width);
        this.canvasHeight = Number(newVal.height);
        this.redraw();
      })
      .onReady(() => {
        this.redraw();
      })
      .onTouch((event: TouchEvent) => {
        if (event.sourceTool === SourceTool.Pen) {
          this.handlePenTouch(event);
        } else if (event.sourceTool === SourceTool.Finger) {
          this.stats.ignoredFingerEvents += 1;
          this.emitStats();
        }
      })
  }
}

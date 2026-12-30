import { inputDevice } from '@kit.InputKit';
import { textRecognition } from '@kit.CoreVisionKit';
import { image } from '@kit.ImageKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { Point2D } from '../pdf/PdfCoordinateMapper';
import { CanvasStroke } from './InkCanvasLayer';

interface Thought {
  page: number;
  text: string;
  rawStrokes: Point2D[][];
  recognizedCount: number;
}

interface ExportInk {
  page: number;
  color: string;
  widthPt: number;
  draft: boolean;
  pointsPt: Point2D[];
}

interface ExportThought {
  page: number;
  text: string;
  pendingStrokes: number;
}

interface ExportDocument {
  schema: string;
  title: string;
  thoughts: ExportThought[];
  annotations: ExportInk[];
}

// Page numbers in the notebook and export are one-based. Ink remains in PDF user space.
export class ThoughtNotebook {
  private entries: Thought[] = [];
  private path: string = '';
  private dirty: boolean = false;
  private timer: number = -1;

  async open(directory: string, identity: string): Promise<void> {
    const path: string = directory + '/thoughts-' + encodeURIComponent(identity) + '.json';
    try {
      if (await fileIo.access(path)) {
        const rows: Thought[] = JSON.parse(await fileIo.readText(path)) as Thought[];
        if (!Array.isArray(rows) || !rows.every((row: Thought): boolean =>
          Number.isInteger(row.page) && row.page > 0 && typeof row.text === 'string' &&
          Array.isArray(row.rawStrokes) && Number.isInteger(row.recognizedCount) &&
          row.recognizedCount >= 0 && row.recognizedCount <= row.rawStrokes.length &&
          row.rawStrokes.every((stroke: Point2D[]): boolean => Array.isArray(stroke) &&
            stroke.every((p: Point2D): boolean => Number.isFinite(p.x) && Number.isFinite(p.y))))) {
          throw new Error('Invalid local notebook');
        }
        this.entries = rows;
      }
    } catch {
      throw new Error('Local notebook unavailable');
    }
    this.path = path;
  }

  entry(page: number): Thought {
    const existing: Thought | undefined = this.entries.find((item: Thought): boolean => item.page === page);
    if (existing !== undefined) {
      return existing;
    }
    const fresh: Thought = { page: page, text: '', rawStrokes: [], recognizedCount: 0 };
    this.entries.push(fresh);
    return fresh;
  }

  changed(onFailure: () => void): void {
    this.dirty = true;
    clearTimeout(this.timer);
    this.timer = setTimeout((): void => {
      if (!this.flush()) {
        onFailure();
      }
    }, 350);
  }

  flush(): boolean {
    clearTimeout(this.timer);
    if (!this.dirty) {
      return true;
    }
    if (!this.path) {
      return false;
    }
    try {
      const temp: string = this.path + '.tmp';
      const json: string = JSON.stringify(this.entries);
      const bytes: number = new util.TextEncoder().encodeInto(json).byteLength;
      const file: fileIo.File = fileIo.openSync(temp,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        if (fileIo.writeSync(file.fd, json) !== bytes) {
          throw new Error('Incomplete thought write');
        }
        fileIo.fsyncSync(file.fd);
      } finally {
        fileIo.closeSync(file);
      }
      fileIo.renameSync(temp, this.path);
      this.dirty = false;
      return true;
    } catch {
      return false;
    }
  }

  markdown(title: string, saved: CanvasStroke[], drafts: CanvasStroke[]): string {
    const lines: string[] = ['# ' + title, '', '## 想法'];
    const rows: Thought[] = this.entries.slice().sort((a: Thought, b: Thought): number => a.page - b.page);
    for (let i: number = 0; i < rows.length; i++) {
      const row: Thought = rows[i];
      if (row.text.trim() || row.rawStrokes.length > 0) {
        lines.push('', '### 第 ' + row.page + ' 页', '', row.text);
        if (row.rawStrokes.length > row.recognizedCount) {
          lines.push('', '待识别笔迹 ' + (row.rawStrokes.length - row.recognizedCount) + ' 笔');
        }
      }
    }
    lines.push('', '## PDF 批注', '');
    const ink: CanvasStroke[] = saved.concat(drafts);
    for (let i: number = 0; i < ink.length; i++) {
      const stroke: CanvasStroke = ink[i];
      const start: Point2D = stroke.displayPdfPoints[0];
      lines.push(`- 第 ${stroke.pageIndex + 1} 页 · ${i < saved.length ? '已保存' : '草稿'} · ${stroke.colorHex}` +
        ` · ${stroke.widthPt} pt · 起点 (${start.x.toFixed(1)}, ${start.y.toFixed(1)})`);
    }
    return lines.join('\n');
  }

  preview(title: string, saved: CanvasStroke[], drafts: CanvasStroke[]): string {
    const doc: ExportDocument = { schema: 'zoteropad.notes.v1', title: title, thoughts: [], annotations: [] };
    for (let i: number = 0; i < this.entries.length; i++) {
      const row: Thought = this.entries[i];
      if (row.text.trim() || row.rawStrokes.length > 0) {
        doc.thoughts.push({ page: row.page, text: row.text, pendingStrokes: row.rawStrokes.length - row.recognizedCount });
      }
    }
    doc.thoughts.sort((a: ExportThought, b: ExportThought): number => a.page - b.page);
    const ink: CanvasStroke[] = saved.concat(drafts);
    for (let i: number = 0; i < ink.length; i++) {
      const stroke: CanvasStroke = ink[i];
      doc.annotations.push({ page: stroke.pageIndex + 1, color: stroke.colorHex, widthPt: stroke.widthPt,
        draft: i >= saved.length, pointsPt: stroke.displayPdfPoints });
    }
    return JSON.stringify(doc, null, 2);
  }
}

@Component
export struct ThoughtNotePanel {
  @Prop @Watch('switchPage') page: number = 1;
  @Prop @Watch('onVisibilityChanged') panelVisible: boolean = false;
  notebook: ThoughtNotebook = new ThoughtNotebook();
  onCollapse: () => void = (): void => {};
  onPreview: () => void = (): void => {};
  onContact: (active: boolean) => void = (_active: boolean): void => {};
  onFailure: () => void = (): void => {};
  @State private mode: 'keyboard' | 'stylus' = 'stylus';
  @State private content: string = '';
  @State private hint: string = '';
  @State private busy: boolean = false;
  @State private writing: boolean = false;
  @State private showOriginal: boolean = false;
  private ctx: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private activeId: number = -1;
  private line: Point2D[] = [];
  private timers: Map<number, number> = new Map<number, number>();
  private epoch: number = 0;
  private inputSeen: boolean = false;
  private alive: boolean = false;
  private ready: boolean = false;

  aboutToAppear(): void {
    this.alive = true;
    this.switchPage();
    void this.detectKeyboard();
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.pauseBackgroundWork();
  }

  private onVisibilityChanged(): void {
    if (!this.panelVisible) {
      this.pauseBackgroundWork();
    }
  }

  private pauseBackgroundWork(): void {
    this.epoch++;
    this.busy = false;
    this.timers.forEach((id: number): void => { clearTimeout(id); });
    this.timers.clear();
    this.preserveInFlightStroke();
    this.endContact();
    try {
      this.notebook.flush();
    } catch {
      // Best-effort flush on hide/teardown.
    }
  }

  private preserveInFlightStroke(): void {
    if (this.line.length >= 2) {
      this.notebook.entry(this.page).rawStrokes.push(this.line.slice());
      this.notebook.changed(this.onFailure);
    }
  }

  private async detectKeyboard(): Promise<void> {
    try {
      const devices: number[] = await inputDevice.getDeviceList();
      for (let i: number = 0; i < devices.length && this.alive && !this.inputSeen; i++) {
        try {
          const kind: inputDevice.KeyboardType = await inputDevice.getKeyboardType(devices[i]);
          if (this.alive && !this.inputSeen && kind === inputDevice.KeyboardType.ALPHABETIC_KEYBOARD) {
            this.mode = 'keyboard';
            return;
          }
        } catch {
          // A device may detach during enumeration.
        }
      }
    } catch {
      // Real key, IME and pen events always take precedence over discovery.
    }
  }

  private keyboard(): void {
    this.inputSeen = true;
    if (!this.writing) {
      this.mode = 'keyboard';
    }
  }

  private switchPage(): void {
    const note: Thought = this.notebook.entry(this.page);
    this.content = note.text;
    this.showOriginal = false;
    this.hint = note.rawStrokes.length > note.recognizedCount ? '有待识别原迹，可点击识别' : '';
    this.paint();
  }

  private draw(ctx: CanvasRenderer, points: Point2D[]): void {
    if (points.length === 0) {
      return;
    }
    ctx.strokeStyle = '#1C1E21';
    ctx.lineWidth = 2;
    ctx.lineCap = 'round';
    ctx.lineJoin = 'round';
    ctx.beginPath();
    ctx.moveTo(points[0].x, points[0].y);
    ctx.lineTo(points[0].x + 0.01, points[0].y);
    for (let i: number = 1; i < points.length; i++) {
      ctx.lineTo(points[i].x, points[i].y);
    }
    ctx.stroke();
  }

  private paint(): void {
    if (!this.ready) {
      return;
    }
    const note: Thought = this.notebook.entry(this.page);
    this.ctx.clearRect(0, 0, 280, 156);
    for (let i: number = this.showOriginal ? 0 : note.recognizedCount; i < note.rawStrokes.length; i++) {
      this.draw(this.ctx, note.rawStrokes[i]);
    }
    this.draw(this.ctx, this.line);
  }

  private endContact(): void {
    if (this.activeId >= 0) {
      this.activeId = -1;
      this.line = [];
      this.writing = false;
      this.onContact(false);
    }
  }

  private touch(event: TouchEvent): void {
    if (this.activeId >= 0 && event.type === TouchType.Cancel && (event.sourceTool === SourceTool.Pen ||
      (event.changedTouches.length === 0 && event.touches.length === 0))) {
      this.preserveInFlightStroke();
      this.endContact();
      this.paint();
      return;
    }
    if (event.sourceTool !== SourceTool.Pen) {
      return;
    }
    event.stopPropagation();
    const touches: TouchObject[] = event.changedTouches.length > 0 ? event.changedTouches : event.touches;
    if (event.type === TouchType.Down && this.activeId < 0 && touches.length > 0) {
      this.inputSeen = true;
      this.mode = 'stylus';
      this.showOriginal = false;
      this.writing = true;
      this.activeId = touches[0].id;
      this.onContact(true);
      this.hint = '';
      this.cancelTimer(this.page);
    }
    if (this.activeId < 0) {
      return;
    }
    const point: TouchObject | undefined = touches.find((item: TouchObject): boolean => item.id === this.activeId);
    if (!point && !(event.type === TouchType.Up && touches.length === 0)) {
      return;
    }
    if (event.type === TouchType.Move) {
      const history: HistoricalPoint[] = event.getHistoricalPoints() ?? [];
      for (let i: number = 0; i < history.length; i++) {
        const sample: TouchObject = history[i].touchObject;
        if (sample.id === this.activeId) {
          this.line.push({ x: sample.x, y: sample.y });
        }
      }
    }
    if (point) {
      this.line.push({ x: point.x, y: point.y });
    }
    if (event.type === TouchType.Up) {
      this.notebook.entry(this.page).rawStrokes.push(this.line);
      this.notebook.changed(this.onFailure);
      this.endContact();
      this.schedule();
    }
    this.paint();
  }

  private cancelTimer(page: number): void {
    const timer: number | undefined = this.timers.get(page);
    if (timer !== undefined) {
      clearTimeout(timer);
      this.timers.delete(page);
    }
  }

  private schedule(note: Thought = this.notebook.entry(this.page), delay: number = 850): void {
    this.cancelTimer(note.page);
    if (note.recognizedCount < note.rawStrokes.length) {
      const timer: number = setTimeout((): void => {
        this.timers.delete(note.page);
        void this.recognize(note);
      }, delay);
      this.timers.set(note.page, timer);
    }
  }

  private async recognize(note: Thought): Promise<void> {
    if (!this.alive || note.rawStrokes.length === note.recognizedCount) {
      if (this.alive && note.page === this.page) {
        this.hint = '请先在下方空白区书写';
      }
      return;
    }
    if (this.busy || this.writing) {
      this.schedule(note, 400);
      return;
    }
    this.busy = true;
    const epoch: number = this.epoch;
    const through: number = note.rawStrokes.length;
    let bitmap: image.PixelMap | undefined = undefined;
    try {
      const surface: OffscreenCanvas = new OffscreenCanvas(280, 156);
      const ctx: OffscreenCanvasRenderingContext2D = surface.getContext('2d');
      ctx.fillStyle = '#FFFFFF';
      ctx.fillRect(0, 0, 280, 156);
      for (let i: number = note.recognizedCount; i < through; i++) {
        this.draw(ctx, note.rawStrokes[i]);
      }
      bitmap = ctx.getPixelMap(0, 0, 280, 156);
      const result: textRecognition.TextRecognitionResult = await textRecognition.recognizeText({ pixelMap: bitmap });
      if (!this.alive || epoch !== this.epoch || through !== note.rawStrokes.length ||
        (this.writing && this.page === note.page)) {
        return;
      }
      const value: string = result.value.trim();
      if (!value) {
        throw new Error('No text');
      }
      note.text += (note.text.length > 0 ? '\n' : '') + value;
      note.recognizedCount = through;
      this.notebook.changed(this.onFailure);
      if (note.page === this.page) {
        this.content = note.text;
        this.hint = '已追加到正文，可直接修改';
        this.paint();
      }
    } catch {
      if (this.alive && epoch === this.epoch && note.page === this.page) {
        this.hint = '未识别，原迹已保留，可重试';
      }
    } finally {
      if (this.alive && epoch === this.epoch) {
        this.busy = false;
      }
      if (bitmap !== undefined) {
        await bitmap.release().catch((): void => {});
      }
    }
  }

  build(): void {
    Column({ space: 12 }) {
      Row() {
        Text(`第 ${this.page} 页想法`).fontSize(17).fontWeight(FontWeight.Bold).fontColor('#1C1E21').layoutWeight(1)
        Text(this.mode === 'stylus' ? '自动 · 笔写优先' : '自动 · 键盘输入').fontSize(11).fontColor('#60646B')
        Button('收起').fontSize(12).height(30).padding({ left: 8, right: 8 }).margin({ left: 6 })
          .backgroundColor('#F1F3F5').fontColor('#1C1E21').enabled(!this.writing).onClick(this.onCollapse)
      }.width('100%')
      Scroll() {
        Column({ space: 10 }) {
          Column() {
            TextArea({ text: this.content, placeholder: '在这里输入想法，或在下方用笔书写' })
              .width('100%').height(164).fontSize(16).fontColor('#1C1E21').backgroundColor(Color.White)
              .caretColor('#1C1E21').selectedBackgroundColor('#80FEF08A')
              .onKeyEvent((_event: KeyEvent): boolean => { this.keyboard(); return false; })
              .onChange((value: string): void => {
                if (value !== this.content) {
                  this.keyboard();
                  this.content = value;
                  this.notebook.entry(this.page).text = value;
                  this.notebook.changed(this.onFailure);
                }
              })
            Divider().color('#E4E6EB')
            Canvas(this.ctx).width(280).height(156).backgroundColor(Color.White)
              .onReady((): void => { this.ready = true; this.paint(); })
              .onTouch((event: TouchEvent): void => { this.touch(event); })
          }.width('100%').borderRadius(12).clip(true).border({ width: 1, color: '#E4E6EB' })
          Row({ space: 8 }) {
            Button(this.showOriginal ? '返回续写' : '查看原迹').fontSize(13).height(34)
              .fontColor('#1C1E21').backgroundColor('#F1F3F5').enabled(!this.writing)
              .onClick((): void => { this.showOriginal = !this.showOriginal; this.paint(); })
            Blank()
            Button(this.busy ? '识别中…' : '识别').fontSize(14).height(34)
              .fontColor(Color.White).backgroundColor('#1C1E21').enabled(!this.writing && !this.busy)
              .onClick((): void => {
                this.cancelTimer(this.page);
                void this.recognize(this.notebook.entry(this.page));
              })
          }.width('100%')
          Text(this.hint || '停笔后自动识别，想法和原迹仅保存在本机。')
            .width('100%').fontSize(12).fontColor('#60646B')
        }.width('100%')
      }.layoutWeight(1).width('100%')
      Button('导出结构化笔记供 Codex 归纳').width('100%').fontSize(14)
        .backgroundColor('#1C1E21').fontColor(Color.White).enabled(!this.writing && !this.busy)
        .onClick(this.onPreview)
    }.width(320).height('100%').padding(16).backgroundColor('#FAFAFA')
    .border({ width: { left: 1 }, color: '#E4E6EB' })
    .onKeyEvent((_event: KeyEvent): boolean => { this.keyboard(); return false; })
  }
}

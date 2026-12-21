export type ReaderToolKind = 'pen' | 'eraser' | 'highlighter' | 'textNote';

export interface ToolConfigSnapshot {
  activeTool: ReaderToolKind;
  previousTool: ReaderToolKind;
  penColorHex: string;
  penWidthPt: number;
  highlightColorHex: string;
  noteFontSizeSp: number;
}

/**
 * Manages active/previous tool switching for M-Pencil double-tap
 * ("toggle between current tool and last used tool") as well as stroke/font settings.
 */
export class ToolStateMachine {
  private activeTool: ReaderToolKind = 'pen';
  private previousTool: ReaderToolKind = 'eraser';
  private penColorHex: string = '#E53935';
  private penWidthPt: number = 2.0;
  private highlightColorHex: string = '#FFEB3B';
  private noteFontSizeSp: number = 14;

  getSnapshot(): ToolConfigSnapshot {
    return {
      activeTool: this.activeTool,
      previousTool: this.previousTool,
      penColorHex: this.penColorHex,
      penWidthPt: this.penWidthPt,
      highlightColorHex: this.highlightColorHex,
      noteFontSizeSp: this.noteFontSizeSp
    };
  }

  selectTool(nextTool: ReaderToolKind): ToolConfigSnapshot {
    if (nextTool !== this.activeTool) {
      this.previousTool = this.activeTool;
      this.activeTool = nextTool;
    }
    return this.getSnapshot();
  }

  /**
   * Called when M-Pencil doubleTap fires: swaps activeTool and previousTool.
   */
  toggleLastUsedTool(): ToolConfigSnapshot {
    const oldActive = this.activeTool;
    this.activeTool = this.previousTool;
    this.previousTool = oldActive;
    return this.getSnapshot();
  }

  setPenWidthPt(widthPt: number): ToolConfigSnapshot {
    this.penWidthPt = Math.min(Math.max(widthPt, 0.5), 16.0);
    return this.getSnapshot();
  }

  setPenColorHex(colorHex: string): ToolConfigSnapshot {
    this.penColorHex = colorHex;
    return this.getSnapshot();
  }

  setNoteFontSizeSp(sizeSp: number): ToolConfigSnapshot {
    this.noteFontSizeSp = Math.min(Math.max(Math.round(sizeSp), 10), 28);
    return this.getSnapshot();
  }
}

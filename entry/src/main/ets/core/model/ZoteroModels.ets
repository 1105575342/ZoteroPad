export type ZoteroLibraryType = 'users' | 'groups';

export type ZoteroAnnotationType = 'ink' | 'highlight' | 'underline' | 'note' | 'image';

export interface ZoteroTag {
  tag: string;
  type?: number;
}

export interface ZoteroInkPosition {
  pageIndex: number;
  paths: number[][];
  width: number;
}

export interface ZoteroAnnotationRecord {
  localId: string;
  itemKey: string;
  parentAttachmentKey: string;
  annotationType: ZoteroAnnotationType;
  annotationColor: string;
  annotationPageLabel: string;
  annotationSortIndex: string;
  annotationPositionJson: string;
  annotationComment: string;
  version: number;
  dirty: boolean;
  deleted: boolean;
  updatedAt: number;
}

export interface LocalInkStroke {
  strokeId: string;
  annotationLocalId: string;
  attachmentKey: string;
  pageIndex: number;
  rawPointsFlat: number[];
  adjustedPointsFlat: number[];
  widthPt: number;
  colorHex: string;
  isBeautified: boolean;
  deleted: boolean;
  createdAt: number;
}

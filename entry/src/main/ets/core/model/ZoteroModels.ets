export type ZoteroLibraryType = 'users' | 'groups';

export type ZoteroAnnotationType = 'ink' | 'highlight' | 'underline' | 'note' | 'image';

export type AttachmentSyncState = 'LOCAL_ONLY' | 'UPLOADING' | 'SYNCED' | 'DOWNLOADED';

export interface ZoteroTag {
  tag: string;
  type?: number;
}

export interface ZoteroCreator {
  creatorType: string;
  firstName?: string;
  lastName?: string;
  name?: string;
}

export interface ZoteroLibraryIdentity {
  libraryType: ZoteroLibraryType;
  libraryId: string;
}

export interface ZoteroItemRecord {
  libraryType: ZoteroLibraryType;
  libraryId: string;
  itemKey: string;
  localUuid: string;
  parentKey: string;
  itemType: string;
  title: string;
  version: number;
  dataJson: string;
  deleted: boolean;
  dirty: boolean;
  updatedAt: number;
}

export interface AttachmentFileRecord {
  libraryType: ZoteroLibraryType;
  libraryId: string;
  attachmentKey: string;
  localPath: string;
  filename: string;
  md5: string;
  filesize: number;
  mtime: number;
  syncState: AttachmentSyncState;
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

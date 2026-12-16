export interface StoredObjectMeta {
  key: string;
  sha256: string;
  sizeBytes: number;
  mimeType: string;
}

/**
 * Abstract storage interface so Phase 1 runs on local disk
 * and production can swap seamlessly to S3 / MinIO / VN Cloud Object Storage.
 */
export interface StorageProvider {
  save(
    namespace: string,
    extension: string,
    mimeType: string,
    data: Buffer,
  ): Promise<StoredObjectMeta>;
  read(key: string): Promise<{ data: Buffer; mimeType: string } | null>;
  delete(key: string): Promise<void>;
  deleteNamespace(namespace: string): Promise<void>;
}

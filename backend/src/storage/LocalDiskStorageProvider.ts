import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import type { StorageProvider, StoredObjectMeta } from './StorageProvider.js';

const MIME_BY_EXT: Record<string, string> = {
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  png: 'image/png',
  webp: 'image/webp',
  m4a: 'audio/mp4',
  aac: 'audio/aac',
  mp3: 'audio/mpeg',
  wav: 'audio/wav',
  ogg: 'audio/ogg',
};

export class LocalDiskStorageProvider implements StorageProvider {
  constructor(private readonly rootDir: string) {}

  private sanitizeSegment(seg: string): string {
    return seg.replace(/[^a-zA-Z0-9_-]/g, '');
  }

  private resolveSafePath(key: string): string {
    const normalized = path.normalize(key).replace(/^(\.\.(\/|\\|$))+/, '');
    const full = path.resolve(this.rootDir, normalized);
    const rootResolved = path.resolve(this.rootDir);
    if (!full.startsWith(rootResolved + path.sep) && full !== rootResolved) {
      throw new Error('Invalid storage key path traversal');
    }
    return full;
  }

  async save(
    namespace: string,
    extension: string,
    mimeType: string,
    data: Buffer,
  ): Promise<StoredObjectMeta> {
    const safeNs = this.sanitizeSegment(namespace);
    const safeExt = this.sanitizeSegment(extension.toLowerCase()) || 'bin';
    const sha256 = crypto.createHash('sha256').update(data).digest('hex');
    const filename = `${Date.now()}_${crypto.randomBytes(8).toString('hex')}.${safeExt}`;
    const key = `${safeNs}/${filename}`;
    const fullPath = this.resolveSafePath(key);

    await fs.mkdir(path.dirname(fullPath), { recursive: true });
    await fs.writeFile(fullPath, data);

    return {
      key,
      sha256,
      sizeBytes: data.length,
      mimeType: mimeType || MIME_BY_EXT[safeExt] || 'application/octet-stream',
    };
  }

  async read(key: string): Promise<{ data: Buffer; mimeType: string } | null> {
    try {
      const fullPath = this.resolveSafePath(key);
      const data = await fs.readFile(fullPath);
      const ext = path.extname(fullPath).replace('.', '').toLowerCase();
      return {
        data,
        mimeType: MIME_BY_EXT[ext] || 'application/octet-stream',
      };
    } catch {
      return null;
    }
  }

  async delete(key: string): Promise<void> {
    try {
      const fullPath = this.resolveSafePath(key);
      await fs.unlink(fullPath);
    } catch {
      // Ignore missing files during cleanup
    }
  }

  async deleteNamespace(namespace: string): Promise<void> {
    try {
      const safeNs = this.sanitizeSegment(namespace);
      const fullPath = this.resolveSafePath(safeNs);
      await fs.rm(fullPath, { recursive: true, force: true });
    } catch {
      // Ignore missing namespace
    }
  }
}

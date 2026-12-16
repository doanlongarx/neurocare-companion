import type { FastifyInstance } from 'fastify';

const DEFAULT_GITHUB_REPO =
  process.env.GITHUB_RELEASES_REPO ?? 'doanlongarx/neurocare-companion';

interface CachedRelease {
  fetchedAtMs: number;
  payload: Record<string, unknown>;
}

let cache: CachedRelease | null = null;

/**
 * Optional Backend relay for GitHub Releases check (5-minute cache).
 * Mobile clients primarily check public GitHub Releases directly and can fall back here.
 */
export async function appUpdatesRoutes(app: FastifyInstance): Promise<void> {
  app.get('/v1/app-updates/latest', async () => {
    const now = Date.now();
    if (cache && now - cache.fetchedAtMs < 5 * 60_000) {
      return cache.payload;
    }

    const apiUrl = `https://api.github.com/repos/${DEFAULT_GITHUB_REPO}/releases/latest`;
    try {
      const headers: Record<string, string> = {
        Accept: 'application/vnd.github+json',
        'User-Agent': 'NeuroCare-Companion-Backend',
      };
      if (process.env.GITHUB_RELEASE_TOKEN) {
        headers.Authorization = `Bearer ${process.env.GITHUB_RELEASE_TOKEN}`;
      }
      const res = await fetch(apiUrl, {
        headers,
        signal: AbortSignal.timeout(5000),
      });
      if (res.status === 404) {
        const empty = {
          hasRelease: false,
          repo: DEFAULT_GITHUB_REPO,
          message: 'Chưa có bản phát hành (GitHub Release) nào trên kho lưu trữ.',
        };
        cache = { fetchedAtMs: now, payload: empty };
        return empty;
      }
      if (!res.ok) {
        return {
          hasRelease: false,
          repo: DEFAULT_GITHUB_REPO,
          message: `GitHub Releases API trả mã ${res.status}.`,
        };
      }

      const rel = (await res.json()) as {
        tag_name?: string;
        name?: string;
        body?: string;
        html_url?: string;
        published_at?: string;
        assets?: Array<{
          name: string;
          browser_download_url: string;
          size: number;
        }>;
      };
      const assets = rel.assets ?? [];
      const apkAsset = assets.find((a) => a.name.toLowerCase().endsWith('.apk'));
      const shaAsset = assets.find(
        (a) =>
          a.name.toLowerCase().endsWith('.sha256') ||
          a.name.toLowerCase().includes('checksum'),
      );

      const payload = {
        hasRelease: true,
        repo: DEFAULT_GITHUB_REPO,
        tagName: rel.tag_name ?? '',
        version: (rel.tag_name ?? '').replace(/^v/i, ''),
        releaseName: rel.name ?? rel.tag_name ?? '',
        releaseNotes: rel.body ?? '',
        htmlUrl: rel.html_url ?? '',
        publishedAt: rel.published_at ?? null,
        apkDownloadUrl: apkAsset?.browser_download_url ?? null,
        apkFileName: apkAsset?.name ?? null,
        apkSizeBytes: apkAsset?.size ?? null,
        sha256AssetUrl: shaAsset?.browser_download_url ?? null,
      };
      cache = { fetchedAtMs: now, payload };
      return payload;
    } catch {
      return {
        hasRelease: false,
        repo: DEFAULT_GITHUB_REPO,
        message: 'Không thể kết nối GitHub Releases lúc này.',
      };
    }
  });
}

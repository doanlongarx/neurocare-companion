import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class AppReleaseInfo {
  final bool hasRelease;
  final bool updateAvailable;
  final String currentVersion;
  final String latestVersion;
  final String tagName;
  final String releaseName;
  final String releaseNotes;
  final String htmlUrl;
  final String? apkDownloadUrl;
  final String? apkFileName;
  final int? apkSizeBytes;
  final String? sha256AssetUrl;
  final String? statusMessage;

  const AppReleaseInfo({
    required this.hasRelease,
    required this.updateAvailable,
    required this.currentVersion,
    required this.latestVersion,
    required this.tagName,
    required this.releaseName,
    required this.releaseNotes,
    required this.htmlUrl,
    this.apkDownloadUrl,
    this.apkFileName,
    this.apkSizeBytes,
    this.sha256AssetUrl,
    this.statusMessage,
  });
}

/// Checks Public GitHub Releases (`doanlongarx/neurocare-companion`) directly from the app,
/// downloads APK into app-private `context.filesDir/updates/`, and verifies SHA-256 checksum
/// before launching Android FileProvider PackageInstaller.
class AppUpdateService {
  static const String currentAppVersion = '0.1.0';
  static const String githubRepo = 'doanlongarx/neurocare-companion';

  /// Strict semantic version comparison (e.g. `0.2.0` > `0.1.0`, `1.0.0` > `0.9.9`).
  static bool isNewerVersion(String latestRaw, String currentRaw) {
    final latest = _parseSemver(latestRaw);
    final current = _parseSemver(currentRaw);
    for (var i = 0; i < 3; i++) {
      if (latest[i] > current[i]) return true;
      if (latest[i] < current[i]) return false;
    }
    return false;
  }

  static List<int> _parseSemver(String raw) {
    final clean = raw.trim().replaceFirst(RegExp(r'^[vV]'), '').split('+').first.split('-').first;
    final parts = clean.split('.');
    return [
      parts.isNotEmpty ? (int.tryParse(parts[0]) ?? 0) : 0,
      parts.length > 1 ? (int.tryParse(parts[1]) ?? 0) : 0,
      parts.length > 2 ? (int.tryParse(parts[2]) ?? 0) : 0,
    ];
  }

  Future<AppReleaseInfo> checkLatestRelease({String? backendBaseUrl}) async {
    // Primary: Direct Public GitHub Releases API (no secret token in APK)
    final ghUri = Uri.parse('https://api.github.com/repos/$githubRepo/releases/latest');
    try {
      final res = await http.get(
        ghUri,
        headers: const {
          'Accept': 'application/vnd.github+json',
          'User-Agent': 'NeuroCare-Companion-Android/$currentAppVersion',
        },
      ).timeout(const Duration(seconds: 8));

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final tagName = (data['tag_name'] as String?) ?? '';
        final latestVer = tagName.replaceFirst(RegExp(r'^[vV]'), '');
        final assets = (data['assets'] as List<dynamic>? ?? []).cast<Map<String, dynamic>>();

        Map<String, dynamic>? apkAsset;
        Map<String, dynamic>? shaAsset;
        for (final a in assets) {
          final name = ((a['name'] as String?) ?? '').toLowerCase();
          if (name.endsWith('.apk') && apkAsset == null) apkAsset = a;
          if ((name.endsWith('.sha256') || name.contains('checksum')) && shaAsset == null) {
            shaAsset = a;
          }
        }

        return AppReleaseInfo(
          hasRelease: true,
          updateAvailable: isNewerVersion(latestVer, currentAppVersion),
          currentVersion: currentAppVersion,
          latestVersion: latestVer,
          tagName: tagName,
          releaseName: (data['name'] as String?) ?? tagName,
          releaseNotes: (data['body'] as String?) ?? 'Cải thiện độ ổn định và bảo mật.',
          htmlUrl: (data['html_url'] as String?) ?? 'https://github.com/$githubRepo/releases',
          apkDownloadUrl: apkAsset?['browser_download_url'] as String?,
          apkFileName: apkAsset?['name'] as String?,
          apkSizeBytes: (apkAsset?['size'] as num?)?.toInt(),
          sha256AssetUrl: shaAsset?['browser_download_url'] as String?,
        );
      }

      if (res.statusCode == 404) {
        return const AppReleaseInfo(
          hasRelease: false,
          updateAvailable: false,
          currentVersion: currentAppVersion,
          latestVersion: currentAppVersion,
          tagName: 'v$currentAppVersion',
          releaseName: 'Bản hiện tại',
          releaseNotes: '',
          htmlUrl: 'https://github.com/$githubRepo/releases',
          statusMessage: 'Bạn đang dùng bản mới nhất (chưa có GitHub Release mới hơn trên $githubRepo).',
        );
      }
    } catch (_) {
      // Fall through to optional backend proxy if GitHub API is unreachable/rate-limited
    }

    if (backendBaseUrl != null && backendBaseUrl.isNotEmpty) {
      try {
        final res = await http
            .get(Uri.parse('$backendBaseUrl/v1/app-updates/latest'))
            .timeout(const Duration(seconds: 6));
        if (res.statusCode == 200) {
          final d = jsonDecode(res.body) as Map<String, dynamic>;
          final hasRel = (d['hasRelease'] as bool?) ?? false;
          final latestVer = (d['version'] as String?) ?? currentAppVersion;
          return AppReleaseInfo(
            hasRelease: hasRel,
            updateAvailable: hasRel && isNewerVersion(latestVer, currentAppVersion),
            currentVersion: currentAppVersion,
            latestVersion: latestVer,
            tagName: (d['tagName'] as String?) ?? 'v$currentAppVersion',
            releaseName: (d['releaseName'] as String?) ?? '',
            releaseNotes: (d['releaseNotes'] as String?) ?? '',
            htmlUrl: (d['htmlUrl'] as String?) ?? 'https://github.com/$githubRepo/releases',
            apkDownloadUrl: d['apkDownloadUrl'] as String?,
            apkFileName: d['apkFileName'] as String?,
            apkSizeBytes: (d['apkSizeBytes'] as num?)?.toInt(),
            sha256AssetUrl: d['sha256AssetUrl'] as String?,
            statusMessage: d['message'] as String?,
          );
        }
      } catch (_) {}
    }

    return const AppReleaseInfo(
      hasRelease: false,
      updateAvailable: false,
      currentVersion: currentAppVersion,
      latestVersion: currentAppVersion,
      tagName: 'v$currentAppVersion',
      releaseName: '',
      releaseNotes: '',
      htmlUrl: 'https://github.com/$githubRepo/releases',
      statusMessage: 'Không thể kết nối GitHub Releases lúc này. Vui lòng thử lại sau.',
    );
  }

  /// Downloads APK into `context.filesDir/updates/neurocare-update.apk` with live progress
  /// and verifies SHA-256 checksum if a `.sha256` asset is provided in the GitHub Release.
  Future<File> downloadAndVerifyApk(
    AppReleaseInfo info, {
    required void Function(double progress) onProgress,
  }) async {
    final url = info.apkDownloadUrl;
    if (url == null || url.isEmpty) {
      throw Exception('Bản phát hành trên GitHub chưa đính kèm tệp .apk.');
    }

    final baseDir = await getApplicationSupportDirectory();
    final updatesDir = Directory(p.join(baseDir.path, 'updates'));
    if (!await updatesDir.exists()) {
      await updatesDir.create(recursive: true);
    }
    final outFile = File(p.join(updatesDir.path, 'neurocare-update.apk'));

    final client = http.Client();
    try {
      final req = http.Request('GET', Uri.parse(url));
      final streamed = await client.send(req).timeout(const Duration(seconds: 30));
      if (streamed.statusCode >= 400) {
        throw Exception('Tải APK thất bại (HTTP ${streamed.statusCode}).');
      }
      final total = streamed.contentLength ?? info.apkSizeBytes ?? 0;
      var received = 0;
      final sink = outFile.openWrite();
      try {
        await for (final chunk in streamed.stream) {
          sink.add(chunk);
          received += chunk.length;
          if (total > 0) {
            onProgress((received / total).clamp(0.0, 1.0));
          }
        }
      } finally {
        await sink.close();
      }
    } finally {
      client.close();
    }

    // Optional SHA-256 verification when GitHub Release publishes a `.sha256` checksum asset
    if (info.sha256AssetUrl != null && info.sha256AssetUrl!.isNotEmpty) {
      final shaRes = await http
          .get(Uri.parse(info.sha256AssetUrl!))
          .timeout(const Duration(seconds: 10));
      if (shaRes.statusCode == 200) {
        final expectedHex = shaRes.body.trim().split(RegExp(r'\s+')).first.toLowerCase();
        if (expectedHex.length == 64) {
          final bytes = await outFile.readAsBytes();
          final actualHex = sha256.convert(bytes).toString().toLowerCase();
          if (actualHex != expectedHex) {
            await outFile.delete();
            throw Exception(
              'Mã kiểm tra toàn vẹn SHA-256 không khớp! Đã hủy cài đặt để đảm bảo an toàn.',
            );
          }
        }
      }
    }

    onProgress(1.0);
    return outFile;
  }
}

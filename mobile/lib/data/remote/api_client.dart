import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:path/path.dart' as p;

class ApiException implements Exception {
  final int statusCode;
  final String errorCode;
  final String message;
  final Map<String, dynamic> body;

  ApiException(this.statusCode, this.errorCode, this.message, this.body);

  @override
  String toString() => message;
}

/// Scenario 7 Circuit Breaker state for Caregiver Dashboard Outage Banner.
class ServerHealthNotifier extends ChangeNotifier {
  int _consecutiveFailures = 0;
  bool serverOutageDetected = false;
  DateTime? outageStartedAt;
  DateTime? lastHealthyAt;
  String lastErrorSummary = '';

  void recordSuccess() {
    _consecutiveFailures = 0;
    lastHealthyAt = DateTime.now();
    if (serverOutageDetected) {
      serverOutageDetected = false;
      outageStartedAt = null;
      lastErrorSummary = '';
      notifyListeners();
    }
  }

  Future<void> recordNetworkOrServerFailure(String reason) async {
    final conn = await Connectivity().checkConnectivity();
    final hasAnyNetwork = conn.any((c) => c != ConnectivityResult.none);
    if (!hasAnyNetwork) {
      // Phone itself has no network; still flag remote monitoring unavailable
      lastErrorSummary = 'Điện thoại người chăm sóc đang không có kết nối mạng.';
    } else {
      lastErrorSummary = reason;
    }
    _consecutiveFailures++;
    if (_consecutiveFailures >= 2 && !serverOutageDetected) {
      serverOutageDetected = true;
      outageStartedAt = DateTime.now();
      notifyListeners();
    }
  }
}

/// Structured diagnostic output for the Dev/Phase-1 "Kiểm tra kết nối" button.
class ConnectionTestResult {
  final bool ok;
  final String code; // OK | TIMEOUT | CONNECTION_REFUSED | CLEARTEXT_BLOCKED | HOST_UNREACHABLE | HTTP_4XX | HTTP_5XX | INVALID_URL | UNKNOWN
  final String summaryVi;
  final String technicalDetail;
  final int latencyMs;

  const ConnectionTestResult({
    required this.ok,
    required this.code,
    required this.summaryVi,
    required this.technicalDetail,
    required this.latencyMs,
  });
}

class NeuroCareApiClient {
  static const _secure = FlutterSecureStorage(
    aOptions: AndroidOptions(encryptedSharedPreferences: true),
  );
  static const _kBaseUrl = 'neurocare_base_url';
  static const _kAccessToken = 'neurocare_cg_access_token';
  static const _kRefreshToken = 'neurocare_cg_refresh_token';
  static const _kCaregiverName = 'neurocare_cg_name';
  static const _kDeviceId = 'neurocare_patient_device_id';
  static const _kDeviceToken = 'neurocare_patient_device_token';

  /// Optional build-time default via `--dart-define=API_BASE_URL=http://<LAN_IP>:3000`.
  /// Never hardcodes Android emulator `10.0.2.2`; editable inline on Login/Register in dev mode.
  static const String compileTimeDefaultUrl = String.fromEnvironment(
    'API_BASE_URL',
    defaultValue: '',
  );

  final ServerHealthNotifier healthNotifier = ServerHealthNotifier();
  VoidCallback? onMembershipRevoked;

  Future<String> getBaseUrl() async {
    final saved = await _secure.read(key: _kBaseUrl);
    if (saved != null && saved.trim().isNotEmpty) return saved.trim();
    if (compileTimeDefaultUrl.trim().isNotEmpty) {
      return compileTimeDefaultUrl.trim().replaceAll(RegExp(r'/+$'), '');
    }
    return 'http://127.0.0.1:3000';
  }

  Future<void> setBaseUrl(String url) async {
    var clean = url.trim().replaceAll(RegExp(r'/+$'), '');
    if (clean.isNotEmpty &&
        !clean.startsWith('http://') &&
        !clean.startsWith('https://')) {
      clean = 'http://$clean';
    }
    await _secure.write(key: _kBaseUrl, value: clean);
  }

  /// Classifies raw network / socket / HTTP errors into clear actionable Vietnamese + error code.
  static ({String code, String messageVi}) classifyNetworkError(
    Object err,
    String targetUrl,
  ) {
    final raw = err.toString();
    final lower = raw.toLowerCase();

    if (err is TimeoutException || lower.contains('timed out') || lower.contains('timeout')) {
      return (
        code: 'TIMEOUT',
        messageVi:
            'Hết thời gian chờ [TIMEOUT] tới $targetUrl. Kiểm tra: (1) Backend đã chạy chưa, (2) Điện thoại & PC chung Wi-Fi chưa, (3) Windows Firewall đã mở cổng 3000 chưa.',
      );
    }
    if (lower.contains('cleartext')) {
      return (
        code: 'CLEARTEXT_BLOCKED',
        messageVi:
            'Android chặn HTTP không mã hóa [CLEARTEXT_BLOCKED] tới $targetUrl. Kiểm tra đang cài bản debug có network_security_config.xml hoặc dùng HTTPS.',
      );
    }
    if (lower.contains('connection refused')) {
      final isLoopback = targetUrl.contains('127.0.0.1') || targetUrl.contains('localhost');
      return (
        code: 'CONNECTION_REFUSED',
        messageVi: isLoopback
            ? 'Kết nối bị từ chối [CONNECTION_REFUSED] tại $targetUrl. Trên máy Android thật qua Wi-Fi không dùng được 127.0.0.1 (chỉ dùng được khi cắm USB + chạy adb reverse tcp:3000 tcp:3000). Hãy nhập IP LAN của máy tính Windows (VD: http://192.168.1.42:3000).'
            : 'Kết nối bị từ chối [CONNECTION_REFUSED] tại $targetUrl. Máy chủ Backend trên Windows chưa bật hoặc đang chạy khác cổng.',
      );
    }
    if (lower.contains('failed host lookup') ||
        lower.contains('no route to host') ||
        lower.contains('network is unreachable') ||
        lower.contains('socketexception')) {
      return (
        code: 'HOST_UNREACHABLE',
        messageVi:
            'Không tới được địa chỉ máy chủ [HOST_UNREACHABLE]: $targetUrl ($raw).',
      );
    }
    return (
      code: 'NETWORK_ERROR',
      messageVi: 'Lỗi mạng [NETWORK_ERROR] tới $targetUrl: $raw',
    );
  }

  /// Explicit diagnostic test against `<url>/v1/health` with real error classification.
  Future<ConnectionTestResult> testServerConnection(String candidateUrl) async {
    var clean = candidateUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (clean.isEmpty) {
      return const ConnectionTestResult(
        ok: false,
        code: 'INVALID_URL',
        summaryVi: 'Vui lòng nhập địa chỉ Server URL (VD: http://192.168.1.42:3000).',
        technicalDetail: 'Empty URL',
        latencyMs: 0,
      );
    }
    if (!clean.startsWith('http://') && !clean.startsWith('https://')) {
      clean = 'http://$clean';
    }
    final uri = Uri.tryParse('$clean/v1/health');
    if (uri == null || !uri.hasAuthority) {
      return ConnectionTestResult(
        ok: false,
        code: 'INVALID_URL',
        summaryVi: 'Địa chỉ URL không hợp lệ: $clean',
        technicalDetail: 'Uri.tryParse failed',
        latencyMs: 0,
      );
    }

    final sw = Stopwatch()..start();
    try {
      final res = await http.get(uri).timeout(const Duration(seconds: 6));
      sw.stop();
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        healthNotifier.recordSuccess();
        return ConnectionTestResult(
          ok: true,
          code: 'OK_200',
          summaryVi:
              'Kết nối thành công [200 OK • ${sw.elapsedMilliseconds}ms] tới $clean (FCM: ${data['fcmMode']}, SMS: ${data['smsMode']}).',
          technicalDetail: res.body,
          latencyMs: sw.elapsedMilliseconds,
        );
      }
      final bucket = res.statusCode >= 500 ? 'HTTP_5XX' : 'HTTP_4XX';
      return ConnectionTestResult(
        ok: false,
        code: '${bucket}_${res.statusCode}',
        summaryVi:
            'Máy chủ phản hồi lỗi [$bucket • HTTP ${res.statusCode}] tại $clean/v1/health.',
        technicalDetail: res.body,
        latencyMs: sw.elapsedMilliseconds,
      );
    } catch (e) {
      sw.stop();
      final c = classifyNetworkError(e, clean);
      return ConnectionTestResult(
        ok: false,
        code: c.code,
        summaryVi: c.messageVi,
        technicalDetail: e.toString(),
        latencyMs: sw.elapsedMilliseconds,
      );
    }
  }

  Future<void> saveCaregiverTokens({
    required String accessToken,
    required String refreshToken,
    required String fullName,
  }) async {
    await _secure.write(key: _kAccessToken, value: accessToken);
    await _secure.write(key: _kRefreshToken, value: refreshToken);
    await _secure.write(key: _kCaregiverName, value: fullName);
  }

  Future<String?> getCaregiverName() => _secure.read(key: _kCaregiverName);
  Future<bool> hasCaregiverSession() async =>
      (await _secure.read(key: _kAccessToken)) != null;

  Future<void> clearCaregiverSession() async {
    await _secure.delete(key: _kAccessToken);
    await _secure.delete(key: _kRefreshToken);
    await _secure.delete(key: _kCaregiverName);
  }

  Future<void> savePatientDeviceCredentials({
    required String deviceId,
    required String deviceToken,
  }) async {
    await _secure.write(key: _kDeviceId, value: deviceId);
    await _secure.write(key: _kDeviceToken, value: deviceToken);
  }

  Future<bool> isPatientDevicePaired() async {
    final id = await _secure.read(key: _kDeviceId);
    final tk = await _secure.read(key: _kDeviceToken);
    return id != null && tk != null;
  }

  Future<String?> getPatientDeviceId() => _secure.read(key: _kDeviceId);

  Future<void> clearPatientDeviceCredentials() async {
    await _secure.delete(key: _kDeviceId);
    await _secure.delete(key: _kDeviceToken);
  }

  Future<Map<String, String>> _caregiverHeaders() async {
    final token = await _secure.read(key: _kAccessToken);
    return {
      'Content-Type': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
    };
  }

  Future<Map<String, String>> _patientDeviceHeaders() async {
    final id = await _secure.read(key: _kDeviceId);
    final tk = await _secure.read(key: _kDeviceToken);
    return {
      'Content-Type': 'application/json',
      if (id != null) 'X-Device-Id': id,
      if (tk != null) 'X-Device-Token': tk,
    };
  }

  Future<Map<String, dynamic>> checkHealth() async {
    return _request('GET', '/v1/health', authMode: _AuthMode.none);
  }

  Future<Map<String, dynamic>> registerCaregiver({
    String? email,
    String? phone,
    required String fullName,
    required String password,
  }) async {
    final res = await _request(
      'POST',
      '/v1/auth/register',
      authMode: _AuthMode.none,
      body: {
        if (email != null && email.isNotEmpty) 'email': email,
        if (phone != null && phone.isNotEmpty) 'phone': phone,
        'fullName': fullName,
        'password': password,
      },
    );
    await saveCaregiverTokens(
      accessToken: res['accessToken'] as String,
      refreshToken: res['refreshToken'] as String,
      fullName: (res['user'] as Map)['fullName'] as String,
    );
    return res;
  }

  Future<Map<String, dynamic>> loginCaregiver({
    required String identifier,
    required String password,
  }) async {
    final res = await _request(
      'POST',
      '/v1/auth/login',
      authMode: _AuthMode.none,
      body: {'identifier': identifier, 'password': password},
    );
    await saveCaregiverTokens(
      accessToken: res['accessToken'] as String,
      refreshToken: res['refreshToken'] as String,
      fullName: (res['user'] as Map)['fullName'] as String,
    );
    return res;
  }

  Future<void> logoutCaregiver() async {
    try {
      await _request('POST', '/v1/auth/logout', authMode: _AuthMode.caregiver);
    } catch (_) {}
    await clearCaregiverSession();
  }

  Future<List<Map<String, dynamic>>> listPatients() async {
    final res = await _request('GET', '/v1/patients', authMode: _AuthMode.caregiver);
    return (res['patients'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> createPatient(Map<String, dynamic> body) {
    return _request('POST', '/v1/patients', authMode: _AuthMode.caregiver, body: body);
  }

  Future<Map<String, dynamic>> updatePatientSettings(
    String patientId,
    Map<String, dynamic> body,
  ) {
    return _request(
      'PATCH',
      '/v1/patients/$patientId/settings',
      authMode: _AuthMode.caregiver,
      body: body,
    );
  }

  Future<Map<String, dynamic>> createPairingToken(
    String patientId,
    String targetType,
  ) {
    return _request(
      'POST',
      '/v1/patients/$patientId/pairing-tokens',
      authMode: _AuthMode.caregiver,
      body: {'targetType': targetType},
    );
  }

  Future<Map<String, dynamic>> redeemPairingAsPatientDevice({
    required String codeOrToken,
    required String deviceName,
    required String manufacturer,
    required String osVersion,
  }) async {
    final res = await _request(
      'POST',
      '/v1/pairing/redeem',
      authMode: _AuthMode.none,
      body: {
        'codeOrToken': codeOrToken,
        'deviceName': deviceName,
        'manufacturer': manufacturer,
        'platform': Platform.isIOS ? 'IOS' : 'ANDROID',
        'osVersion': osVersion,
      },
    );
    await savePatientDeviceCredentials(
      deviceId: res['deviceId'] as String,
      deviceToken: res['deviceToken'] as String,
    );
    return res;
  }

  Future<Map<String, dynamic>> redeemPairingAsCaregiver(String codeOrToken) {
    return _request(
      'POST',
      '/v1/pairing/redeem',
      authMode: _AuthMode.caregiver,
      body: {'codeOrToken': codeOrToken},
    );
  }

  Future<List<Map<String, dynamic>>> listCaregivers(String patientId) async {
    final res = await _request(
      'GET',
      '/v1/patients/$patientId/caregivers',
      authMode: _AuthMode.caregiver,
    );
    return (res['caregivers'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<void> revokeCaregiver(String patientId, String membershipId) async {
    await _request(
      'DELETE',
      '/v1/patients/$patientId/caregivers/$membershipId',
      authMode: _AuthMode.caregiver,
    );
  }

  Future<Map<String, dynamic>> uploadMedia(
    String patientId,
    File file,
    String mimeType,
  ) async {
    final baseUrl = await getBaseUrl();
    final token = await _secure.read(key: _kAccessToken);
    final req = http.MultipartRequest(
      'POST',
      Uri.parse('$baseUrl/v1/patients/$patientId/media/upload'),
    );
    if (token != null) req.headers['Authorization'] = 'Bearer $token';
    final parts = mimeType.split('/');
    req.files.add(
      await http.MultipartFile.fromPath(
        'file',
        file.path,
        filename: p.basename(file.path),
        contentType: MediaType(parts.first, parts.length > 1 ? parts[1] : 'octet-stream'),
      ),
    );
    final streamed = await req.send().timeout(const Duration(seconds: 25));
    final body = await streamed.stream.bytesToString();
    final decoded = jsonDecode(body) as Map<String, dynamic>;
    if (streamed.statusCode >= 400) {
      throw ApiException(
        streamed.statusCode,
        decoded['error']?.toString() ?? 'UPLOAD_FAILED',
        decoded['message']?.toString() ?? 'Tải tệp thất bại.',
        decoded,
      );
    }
    return decoded;
  }

  Future<Uint8List?> downloadMediaAsPatientDevice(
    String patientId,
    String mediaKey,
  ) async {
    final baseUrl = await getBaseUrl();
    final headers = await _patientDeviceHeaders();
    headers.remove('Content-Type');
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/v1/patients/$patientId/media/$mediaKey'), headers: headers)
          .timeout(const Duration(seconds: 15));
      if (res.statusCode == 200) return res.bodyBytes;
    } catch (_) {}
    return null;
  }

  Future<List<Map<String, dynamic>>> listMedications(String patientId) async {
    final res = await _request(
      'GET',
      '/v1/patients/$patientId/medications',
      authMode: _AuthMode.caregiver,
    );
    return (res['medications'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> createMedication(
    String patientId,
    Map<String, dynamic> body,
  ) {
    return _request(
      'POST',
      '/v1/patients/$patientId/medications',
      authMode: _AuthMode.caregiver,
      body: body,
    );
  }

  Future<Map<String, dynamic>> confirmAppearanceChange(
    String patientId,
    String medicationId,
    Map<String, dynamic> body,
  ) {
    return _request(
      'POST',
      '/v1/patients/$patientId/medications/$medicationId/appearance-change',
      authMode: _AuthMode.caregiver,
      body: body,
    );
  }

  Future<Map<String, dynamic>> getSchedule(String patientId) {
    return _request(
      'GET',
      '/v1/patients/$patientId/schedule',
      authMode: _AuthMode.caregiver,
    );
  }

  Future<Map<String, dynamic>> putSchedule(
    String patientId,
    Map<String, dynamic> body,
  ) {
    return _request(
      'PUT',
      '/v1/patients/$patientId/schedule',
      authMode: _AuthMode.caregiver,
      body: body,
    );
  }

  Future<Map<String, dynamic>> getPatientDeviceSnapshot() {
    return _request(
      'GET',
      '/v1/devices/schedule-snapshot',
      authMode: _AuthMode.patientDevice,
    );
  }

  Future<Map<String, dynamic>> ackPatientSchedule(Map<String, dynamic> body) {
    return _request(
      'POST',
      '/v1/devices/schedule-ack',
      authMode: _AuthMode.patientDevice,
      body: body,
    );
  }

  Future<Map<String, dynamic>> syncPatientOutbox(
    List<Map<String, dynamic>> events,
  ) {
    return _request(
      'POST',
      '/v1/devices/sync/outbox',
      authMode: _AuthMode.patientDevice,
      body: {'events': events},
    );
  }

  Future<List<Map<String, dynamic>>> listDoses(String patientId) async {
    final res = await _request(
      'GET',
      '/v1/patients/$patientId/doses?hoursBack=24&hoursAhead=24',
      authMode: _AuthMode.caregiver,
    );
    return (res['doses'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> overrideDoseItem({
    required String patientId,
    required String doseInstanceId,
    required String itemId,
    required String newStatus,
    required String reasonCode,
    required String reasonNote,
  }) {
    return _request(
      'POST',
      '/v1/patients/$patientId/doses/$doseInstanceId/items/$itemId/caregiver-override',
      authMode: _AuthMode.caregiver,
      body: {
        'newStatus': newStatus,
        'reasonCode': reasonCode,
        'reasonNote': reasonNote,
      },
    );
  }

  Future<Map<String, dynamic>> recordLateDoseCaregiver({
    required String patientId,
    required String doseInstanceId,
    required String itemId,
    required DateTime actualTakenAtUtc,
    String? note,
  }) {
    return _request(
      'POST',
      '/v1/patients/$patientId/doses/$doseInstanceId/items/$itemId/record-late',
      authMode: _AuthMode.caregiver,
      body: {
        'actualTakenAtUtc': actualTakenAtUtc.toUtc().toIso8601String(),
        if (note != null && note.isNotEmpty) 'note': note,
      },
    );
  }

  Future<List<Map<String, dynamic>>> listIncidents(String patientId) async {
    final res = await _request(
      'GET',
      '/v1/patients/$patientId/incidents',
      authMode: _AuthMode.caregiver,
    );
    return (res['incidents'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> claimIncident(
    String patientId,
    String incidentId, {
    String actionLabel = 'Tôi đang gọi kiểm tra',
    bool forceTakeover = false,
  }) {
    return _request(
      'POST',
      '/v1/patients/$patientId/incidents/$incidentId/claim',
      authMode: _AuthMode.caregiver,
      body: {'actionLabel': actionLabel, 'forceTakeover': forceTakeover},
    );
  }

  Future<Map<String, dynamic>> resolveIncident(
    String patientId,
    String incidentId, {
    String resolutionType = 'ASSISTED_DOSE',
  }) {
    return _request(
      'POST',
      '/v1/patients/$patientId/incidents/$incidentId/resolve',
      authMode: _AuthMode.caregiver,
      body: {'resolutionType': resolutionType},
    );
  }

  Future<Map<String, dynamic>> listNotificationsWithMeta(String patientId) {
    return _request(
      'GET',
      '/v1/patients/$patientId/notifications',
      authMode: _AuthMode.caregiver,
    );
  }

  Future<void> markNotificationRead(String patientId, String notificationId) async {
    await _request(
      'POST',
      '/v1/patients/$patientId/notifications/$notificationId/read',
      authMode: _AuthMode.caregiver,
    );
  }

  Future<void> markAllNotificationsRead(String patientId) async {
    await _request(
      'POST',
      '/v1/patients/$patientId/notifications/read-all',
      authMode: _AuthMode.caregiver,
    );
  }

  Future<List<Map<String, dynamic>>> listClockAnomalies(String patientId) async {
    final res = await _request(
      'GET',
      '/v1/patients/$patientId/clock-anomalies',
      authMode: _AuthMode.caregiver,
    );
    return (res['anomalies'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> decideClockAnomaly(
    String patientId,
    String anomalyId,
    String decision, {
    String? note,
  }) {
    return _request(
      'POST',
      '/v1/patients/$patientId/clock-anomalies/$anomalyId/decide',
      authMode: _AuthMode.caregiver,
      body: {'decision': decision, if (note != null) 'note': note},
    );
  }

  Future<List<Map<String, dynamic>>> listAuditLogs(String patientId) async {
    final res = await _request(
      'GET',
      '/v1/patients/$patientId/audit-logs',
      authMode: _AuthMode.caregiver,
    );
    return (res['auditLogs'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<List<Map<String, dynamic>>> listSymptoms(String patientId) async {
    final res = await _request(
      'GET',
      '/v1/patients/$patientId/symptoms',
      authMode: _AuthMode.caregiver,
    );
    return (res['symptoms'] as List<dynamic>).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> exportPdplData(String patientId) {
    return _request(
      'GET',
      '/v1/patients/$patientId/export',
      authMode: _AuthMode.caregiver,
    );
  }

  Future<Map<String, dynamic>> deletePatientPermanent(String patientId) {
    return _request(
      'DELETE',
      '/v1/patients/$patientId',
      authMode: _AuthMode.caregiver,
    );
  }

  Future<bool> _tryRefreshAccessToken() async {
    final refresh = await _secure.read(key: _kRefreshToken);
    if (refresh == null) return false;
    final baseUrl = await getBaseUrl();
    try {
      final res = await http
          .post(
            Uri.parse('$baseUrl/v1/auth/refresh'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'refreshToken': refresh}),
          )
          .timeout(const Duration(seconds: 8));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        await _secure.write(key: _kAccessToken, value: data['accessToken'] as String);
        await _secure.write(key: _kRefreshToken, value: data['refreshToken'] as String);
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    required _AuthMode authMode,
    Map<String, dynamic>? body,
    bool retriedRefresh = false,
  }) async {
    final baseUrl = await getBaseUrl();
    final uri = Uri.parse('$baseUrl$path');
    final headers = switch (authMode) {
      _AuthMode.none => {'Content-Type': 'application/json'},
      _AuthMode.caregiver => await _caregiverHeaders(),
      _AuthMode.patientDevice => await _patientDeviceHeaders(),
    };

    try {
      late http.Response res;
      const timeout = Duration(seconds: 10);
      switch (method) {
        case 'GET':
          res = await http.get(uri, headers: headers).timeout(timeout);
          break;
        case 'POST':
          res = await http
              .post(uri, headers: headers, body: body != null ? jsonEncode(body) : null)
              .timeout(timeout);
          break;
        case 'PUT':
          res = await http
              .put(uri, headers: headers, body: body != null ? jsonEncode(body) : null)
              .timeout(timeout);
          break;
        case 'PATCH':
          res = await http
              .patch(uri, headers: headers, body: body != null ? jsonEncode(body) : null)
              .timeout(timeout);
          break;
        case 'DELETE':
          res = await http.delete(uri, headers: headers).timeout(timeout);
          break;
        default:
          throw UnsupportedError('HTTP method $method');
      }

      if (res.statusCode == 401 && authMode == _AuthMode.caregiver && !retriedRefresh) {
        final refreshed = await _tryRefreshAccessToken();
        if (refreshed) {
          return await _request(method, path, authMode: authMode, body: body, retriedRefresh: true);
        }
      }

      if (res.statusCode >= 500) {
        await healthNotifier.recordNetworkOrServerFailure('Máy chủ phản hồi lỗi ${res.statusCode}');
      } else {
        healthNotifier.recordSuccess();
      }

      final decoded = res.body.isNotEmpty
          ? (jsonDecode(res.body) as Map<String, dynamic>)
          : <String, dynamic>{};

      if (res.statusCode == 403 && decoded['error'] == 'MEMBERSHIP_REVOKED') {
        onMembershipRevoked?.call();
      }

      if (res.statusCode >= 400) {
        throw ApiException(
          res.statusCode,
          decoded['error']?.toString() ?? 'HTTP_${res.statusCode}',
          decoded['message']?.toString() ?? 'Yêu cầu thất bại (${res.statusCode}).',
          decoded,
        );
      }

      return decoded;
    } on ApiException {
      rethrow;
    } catch (e) {
      final diagnosed = classifyNetworkError(e, baseUrl);
      await healthNotifier.recordNetworkOrServerFailure(
        '[${diagnosed.code}] ${diagnosed.messageVi}',
      );
      throw ApiException(0, diagnosed.code, diagnosed.messageVi, {'raw': e.toString()});
    }
  }
}

enum _AuthMode { none, caregiver, patientDevice }

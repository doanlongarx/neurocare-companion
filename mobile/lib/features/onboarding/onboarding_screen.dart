import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../../core/i18n/app_strings.dart';
import '../../core/theme/neuro_theme.dart';
import '../../data/local/encrypted_local_db.dart';
import '../../data/remote/api_client.dart';
import '../../native_bridge/alarm_engine_bridge.dart';

class OnboardingScreen extends StatefulWidget {
  final EncryptedLocalDb localDb;
  final NeuroCareApiClient api;
  final AlarmEngineBridge alarmBridge;
  final void Function(String role) onCompleted;

  const OnboardingScreen({
    super.key,
    required this.localDb,
    required this.api,
    required this.alarmBridge,
    required this.onCompleted,
  });

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  int _step = 0; // 0: Country/Lang, 1: PDPL Consent & Disclaimer, 2: Role & Auth/Pairing
  String _selectedCountry = 'VN';
  bool _consentSensitiveHealth = false;
  bool _consentCloudSync = false;
  bool _consentMedicalDisclaimer = false;
  bool _consentHonestAlarm = false;

  // Auth / Pairing controllers
  final _emailCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _passCtrl = TextEditingController();
  final _pairCodeCtrl = TextEditingController();
  final _pinCtrl = TextEditingController();
  final _serverUrlCtrl = TextEditingController();
  bool _isRegisterMode = true;
  String _chosenRole = 'PATIENT'; // PATIENT | CAREGIVER
  bool _loading = false;
  bool _testingServer = false;
  ConnectionTestResult? _connectionResult;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadInitialServerUrl();
  }

  Future<void> _loadInitialServerUrl() async {
    final cur = await widget.api.getBaseUrl();
    if (mounted) {
      setState(() => _serverUrlCtrl.text = cur);
    }
  }

  @override
  void dispose() {
    _emailCtrl.dispose();
    _nameCtrl.dispose();
    _passCtrl.dispose();
    _pairCodeCtrl.dispose();
    _pinCtrl.dispose();
    _serverUrlCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveAndTestServerInline() async {
    final raw = _serverUrlCtrl.text.trim();
    setState(() {
      _testingServer = true;
      _connectionResult = null;
    });
    await widget.api.setBaseUrl(raw);
    final saved = await widget.api.getBaseUrl();
    _serverUrlCtrl.text = saved;
    final res = await widget.api.testServerConnection(saved);
    if (mounted) {
      setState(() {
        _testingServer = false;
        _connectionResult = res;
      });
    }
  }

  Future<void> _showServerConfigDialog() async {
    final cur = await widget.api.getBaseUrl();
    final ctrl = TextEditingController(text: cur);
    ConnectionTestResult? dlgRes;
    bool testing = false;
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDlg) => AlertDialog(
          title: const Text('Cấu hình địa chỉ máy chủ cục bộ (Dev/GĐ1)'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '• Cùng Wi-Fi LAN (máy thật): http://<IP_WINDOWS>:3000\n'
                  '• Cắm USB (chạy adb reverse tcp:3000 tcp:3000): http://127.0.0.1:3000',
                  style: TextStyle(fontSize: 14),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: ctrl,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(
                    labelText: 'Server Base URL',
                    hintText: 'http://192.168.1.42:3000',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: testing
                        ? null
                        : () async {
                            setDlg(() => testing = true);
                            await widget.api.setBaseUrl(ctrl.text);
                            final saved = await widget.api.getBaseUrl();
                            ctrl.text = saved;
                            _serverUrlCtrl.text = saved;
                            final r = await widget.api.testServerConnection(saved);
                            setDlg(() {
                              testing = false;
                              dlgRes = r;
                            });
                          },
                    icon: const Icon(Icons.network_check_rounded),
                    label: Text(testing ? 'Đang kiểm tra...' : 'Kiểm tra kết nối'),
                  ),
                ),
                if (dlgRes != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    '[${dlgRes!.code}] ${dlgRes!.summaryVi}',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: dlgRes!.ok ? Colors.green.shade800 : Colors.red.shade800,
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Đóng'),
            ),
            ElevatedButton(
              onPressed: () async {
                await widget.api.setBaseUrl(ctrl.text);
                _serverUrlCtrl.text = await widget.api.getBaseUrl();
                if (ctx.mounted) Navigator.pop(ctx);
              },
              child: const Text('Lưu'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _scanQrCode() async {
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('Quét mã QR ghép đôi')),
          body: MobileScanner(
            onDetect: (capture) {
              final raw = capture.barcodes.firstOrNull?.rawValue;
              if (raw != null && raw.isNotEmpty) {
                Navigator.of(context).pop(raw);
              }
            },
          ),
        ),
      ),
    );
    if (scanned != null && mounted) {
      setState(() => _pairCodeCtrl.text = scanned);
    }
  }

  Future<void> _completePatientPairing() async {
    final code = _pairCodeCtrl.text.trim();
    final pin = _pinCtrl.text.trim();
    if (code.length < 6) {
      setState(() => _error = 'Vui lòng quét mã QR hoặc nhập mã mời 8 ký tự từ máy Người chăm sóc.');
      return;
    }
    if (pin.length < 4 || pin.length > 6 || int.tryParse(pin) == null) {
      setState(() => _error = 'Vui lòng đặt mã PIN Người chăm sóc cục bộ (4–6 chữ số).');
      return;
    }

    setState(() {
      _loading = true;
      _error = null;
    });

    try {
      if (kDebugMode && _serverUrlCtrl.text.trim().isNotEmpty) {
        await widget.api.setBaseUrl(_serverUrlCtrl.text.trim());
      }
      final health = await widget.alarmBridge.checkSystemHealth();
      await widget.api.redeemPairingAsPatientDevice(
        codeOrToken: code,
        deviceName: '${health.manufacturer} ${health.model}',
        manufacturer: health.manufacturer,
        osVersion: health.osVersion,
      );
      await widget.localDb.saveLocalCaregiverPin(pin);
      await widget.localDb.setKv('country_code', _selectedCountry);
      await widget.localDb.setKv('device_role', 'PATIENT');
      await widget.localDb.setKv('pdpl_consent_accepted', 'true');
      widget.onCompleted('PATIENT');
    } catch (e) {
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _completeCaregiverAuth() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      if (kDebugMode && _serverUrlCtrl.text.trim().isNotEmpty) {
        await widget.api.setBaseUrl(_serverUrlCtrl.text.trim());
      }
      final ident = _emailCtrl.text.trim();
      if (_isRegisterMode) {
        final isEmail = ident.contains('@');
        await widget.api.registerCaregiver(
          email: isEmail ? ident : null,
          phone: isEmail ? null : ident,
          fullName: _nameCtrl.text.trim(),
          password: _passCtrl.text,
        );
      } else {
        await widget.api.loginCaregiver(
          identifier: ident,
          password: _passCtrl.text,
        );
      }
      await widget.localDb.setKv('country_code', _selectedCountry);
      await widget.localDb.setKv('device_role', 'CAREGIVER');
      await widget.localDb.setKv('pdpl_consent_accepted', 'true');
      widget.onCompleted('CAREGIVER');
    } catch (e) {
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    const p = NeuroPalette.daylight;
    final preset = CountryPreset.byCode(_selectedCountry);

    return Scaffold(
      backgroundColor: p.canvas,
      appBar: AppBar(
        backgroundColor: p.surface,
        title: const Text(AppCopy.appName),
        actions: [
          IconButton(
            tooltip: 'Cấu hình địa chỉ máy chủ GĐ1',
            icon: const Icon(Icons.dns_outlined),
            onPressed: _showServerConfigDialog,
          ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_step == 0) ...[
                Text(
                  'Bước 1/3 — Chọn Quốc gia & Ngôn ngữ',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 10),
                Text(
                  'Tự động cấu hình ngôn ngữ hiển thị, múi giờ, định dạng ngày/giờ và danh bạ khẩn cấp địa phương (đổi lại được trong Cài đặt).',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 18),
                ...CountryPreset.presets.map((c) {
                  final selected = c.countryCode == _selectedCountry;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 14),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(18),
                      onTap: () => setState(() => _selectedCountry = c.countryCode),
                      child: Container(
                        padding: const EdgeInsets.all(18),
                        decoration: BoxDecoration(
                          color: selected ? p.confirmedBg : p.surface,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(
                            color: selected ? p.confirmedBorder : p.border,
                            width: selected ? 3 : 2,
                          ),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              selected ? Icons.radio_button_checked : Icons.radio_button_off,
                              color: selected ? p.confirmedFg : p.inkSecondary,
                              size: 28,
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${c.countryNameVi} — ${c.languageName}',
                                    style: TextStyle(
                                      fontSize: 20,
                                      fontWeight: FontWeight.w800,
                                      color: p.inkPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'Múi giờ: ${c.defaultTimezone} • Khẩn cấp: ${c.emergencyLabelVi}',
                                    style: TextStyle(fontSize: 16, color: p.inkSecondary),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
                const SizedBox(height: 12),
                Text(
                  'Đã chọn: ${preset.countryNameVi} (${preset.defaultTimezone}, ${preset.emergencyLabelVi})',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: p.confirmedFg),
                ),
                const SizedBox(height: 20),
                ElevatedButton(
                  onPressed: () => setState(() => _step = 1),
                  child: const Text('Tiếp tục'),
                ),
              ] else if (_step == 1) ...[
                Text(
                  'Bước 2/3 — Quyền riêng tư & An toàn y khoa',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: p.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: p.border, width: 2),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: const [
                      Text(AppCopy.pdplNotice, style: TextStyle(fontSize: 17, height: 1.45)),
                      Divider(height: 24),
                      Text(AppCopy.medicalDisclaimer, style: TextStyle(fontSize: 17, height: 1.45)),
                      Divider(height: 24),
                      Text(AppCopy.honestAlarmDisclosure, style: TextStyle(fontSize: 17, height: 1.45)),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                CheckboxListTile(
                  value: _consentSensitiveHealth,
                  onChanged: (v) => setState(() => _consentSensitiveHealth = v ?? false),
                  title: const Text(
                    'Tôi (hoặc người giám hộ hợp pháp) đồng ý xử lý dữ liệu sức khỏe nhạy cảm theo Luật BVDLCN 91/2025/QH15.',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                ),
                CheckboxListTile(
                  value: _consentCloudSync,
                  onChanged: (v) => setState(() => _consentCloudSync = v ?? false),
                  title: const Text(
                    'Tôi đồng ý đồng bộ lịch thuốc & trạng thái xác nhận giữa máy Bệnh nhân và các máy Người chăm sóc được cấp quyền.',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                ),
                CheckboxListTile(
                  value: _consentMedicalDisclaimer,
                  onChanged: (v) => setState(() => _consentMedicalDisclaimer = v ?? false),
                  title: const Text(
                    'Tôi hiểu ứng dụng KHÔNG thay thế bác sĩ và KHÔNG đưa ra lời khuyên xử trí quên liều/uống bù.',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                ),
                CheckboxListTile(
                  value: _consentHonestAlarm,
                  onChanged: (v) => setState(() => _consentHonestAlarm = v ?? false),
                  title: const Text(
                    'Tôi hiểu báo thức điện thoại không cam kết 100% và sẽ kiểm thử thực tế trên thiết bị thật.',
                    style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
                  ),
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(minimumSize: const Size(72, 68)),
                        onPressed: () => setState(() => _step = 0),
                        child: const Text('Quay lại', style: TextStyle(fontSize: 20)),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      flex: 2,
                      child: ElevatedButton(
                        onPressed: (_consentSensitiveHealth &&
                                _consentCloudSync &&
                                _consentMedicalDisclaimer &&
                                _consentHonestAlarm)
                            ? () => setState(() => _step = 2)
                            : null,
                        child: const Text('Đồng ý & Tiếp tục'),
                      ),
                    ),
                  ],
                ),
              ] else ...[
                Text(
                  'Bước 3/3 — Chọn Vai trò thiết bị',
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 14),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(
                      value: 'PATIENT',
                      icon: Icon(Icons.elderly),
                      label: Text('Máy Bệnh nhân', style: TextStyle(fontSize: 18)),
                    ),
                    ButtonSegment(
                      value: 'CAREGIVER',
                      icon: Icon(Icons.family_restroom),
                      label: Text('Máy Người chăm sóc', style: TextStyle(fontSize: 18)),
                    ),
                  ],
                  selected: {_chosenRole},
                  onSelectionChanged: (s) => setState(() {
                    _chosenRole = s.first;
                    _error = null;
                  }),
                ),
                const SizedBox(height: 16),

                // Inline Dev / Phase 1 Server URL + Connection Diagnostics (shown ONLY in debug/dev builds)
                if (kDebugMode) ...[
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: p.surface,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: p.border, width: 1.5),
                      boxShadow: p.softCardShadows,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.dns_rounded, size: 20, color: p.inkPrimary),
                            const SizedBox(width: 8),
                            Text(
                              'Máy chủ cục bộ (Chỉ hiện bản Dev / GĐ1)',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w800,
                                color: p.inkPrimary,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextField(
                          controller: _serverUrlCtrl,
                          keyboardType: TextInputType.url,
                          decoration: const InputDecoration(
                            labelText: 'Server URL (VD: http://192.168.1.42:3000)',
                            isDense: true,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                minimumSize: const Size(72, 46),
                                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                              ),
                              onPressed: _testingServer ? null : _saveAndTestServerInline,
                              icon: _testingServer
                                  ? const SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                    )
                                  : const Icon(Icons.network_check_rounded, size: 20),
                              label: Text(
                                _testingServer ? 'Đang kiểm tra...' : 'Kiểm tra kết nối',
                                style: const TextStyle(fontSize: 15),
                              ),
                            ),
                            OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                minimumSize: const Size(64, 46),
                                padding: const EdgeInsets.symmetric(horizontal: 12),
                              ),
                              onPressed: () {
                                _serverUrlCtrl.text = 'http://127.0.0.1:3000';
                                _saveAndTestServerInline();
                              },
                              child: const Text('USB adb reverse', style: TextStyle(fontSize: 14)),
                            ),
                          ],
                        ),
                        if (_connectionResult != null) ...[
                          const SizedBox(height: 10),
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: _connectionResult!.ok ? p.confirmedBg : p.softAlertBg,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: _connectionResult!.ok
                                    ? p.confirmedBorder
                                    : p.softAlertBorder,
                              ),
                            ),
                            child: Text(
                              _connectionResult!.summaryVi,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                color: _connectionResult!.ok ? p.confirmedFg : p.softAlertFg,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                ],

                if (_error != null)
                  Container(
                    padding: const EdgeInsets.all(14),
                    margin: const EdgeInsets.only(bottom: 16),
                    decoration: BoxDecoration(
                      color: p.softAlertBg,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: p.softAlertBorder, width: 2),
                    ),
                    child: Text(_error!, style: TextStyle(color: p.softAlertFg, fontSize: 17, fontWeight: FontWeight.w700)),
                  ),
                if (_chosenRole == 'PATIENT') ...[
                  const Text(
                    'Ghép đôi máy Bệnh nhân bằng mã QR hoặc mã mời 8 ký tự tạo từ máy Người chăm sóc chính:',
                    style: TextStyle(fontSize: 18),
                  ),
                  const SizedBox(height: 14),
                  ElevatedButton.icon(
                    onPressed: _scanQrCode,
                    icon: const Icon(Icons.qr_code_scanner, size: 30),
                    label: const Text('Quét mã QR ghép đôi'),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: _pairCodeCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Hoặc nhập mã mời 8 ký tự (VD: ABCD-2345)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: _pinCtrl,
                    keyboardType: TextInputType.number,
                    obscureText: true,
                    maxLength: 6,
                    decoration: const InputDecoration(
                      labelText: 'Đặt mã PIN Người chăm sóc cục bộ (4–6 số)',
                      helperText: 'Dùng để mở khóa cài đặt tại chỗ trên máy bệnh nhân',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 16),
                  ElevatedButton(
                    onPressed: _loading ? null : _completePatientPairing,
                    child: _loading
                        ? const CircularProgressIndicator(color: Colors.white)
                        : const Text('Kết nối & Bật Chế độ Bệnh nhân'),
                  ),
                ] else ...[
                  Row(
                    children: [
                      ChoiceChip(
                        label: const Text('Đăng ký mới', style: TextStyle(fontSize: 17)),
                        selected: _isRegisterMode,
                        onSelected: (_) => setState(() => _isRegisterMode = true),
                      ),
                      const SizedBox(width: 12),
                      ChoiceChip(
                        label: const Text('Đăng nhập', style: TextStyle(fontSize: 17)),
                        selected: !_isRegisterMode,
                        onSelected: (_) => setState(() => _isRegisterMode = false),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  if (_isRegisterMode) ...[
                    TextField(
                      controller: _nameCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Họ và tên Người chăm sóc (VD: Chị Lan)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 14),
                  ],
                  TextField(
                    controller: _emailCtrl,
                    keyboardType: TextInputType.emailAddress,
                    decoration: const InputDecoration(
                      labelText: 'Email hoặc Số điện thoại',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: _passCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'Mật khẩu (tối thiểu 8 ký tự)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 20),
                  ElevatedButton(
                    onPressed: _loading ? null : _completeCaregiverAuth,
                    child: _loading
                        ? const CircularProgressIndicator(color: Colors.white)
                        : Text(_isRegisterMode ? 'Tạo tài khoản Người chăm sóc' : 'Đăng nhập'),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

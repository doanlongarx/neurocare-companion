import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../../core/i18n/app_strings.dart';
import '../../core/theme/neuro_theme.dart';
import '../../core/widgets/qr_scanner_screen.dart';
import '../../data/local/encrypted_local_db.dart';
import '../../data/remote/api_client.dart';
import '../../native_bridge/alarm_engine_bridge.dart';

/// Visual-first, ultra-concise Vietnamese Onboarding (3 quick steps).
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
  int _step = 0; // 0: Ngôn ngữ, 1: Đồng ý, 2: Ai dùng máy này?
  String _selectedCountry = 'VN';
  bool _consentHealth = false;
  bool _consentSync = false;
  bool _consentSafety = false;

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
  bool _showDevServerBox = false;
  ConnectionTestResult? _connectionResult;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadInitialServerUrl();
  }

  Future<void> _loadInitialServerUrl() async {
    final cur = await widget.api.getBaseUrl();
    if (mounted) setState(() => _serverUrlCtrl.text = cur);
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
    setState(() {
      _testingServer = true;
      _connectionResult = null;
    });
    await widget.api.setBaseUrl(_serverUrlCtrl.text.trim());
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

  Future<void> _scanQrCode() async {
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => const QrScannerScreen(title: 'Quét mã QR ghép đôi'),
      ),
    );
    if (scanned != null && mounted) {
      // Extract clean human code if QR is NeuroCare JSON so the field stays readable
      String displayCode = scanned.trim();
      try {
        if (displayCode.startsWith('{')) {
          final parsed = jsonDecode(displayCode) as Map<String, dynamic>;
          final human = parsed['code'] as String?;
          if (human != null && human.isNotEmpty) {
            displayCode = human;
          }
        }
      } catch (_) {}
      setState(() {
        _pairCodeCtrl.text = displayCode;
        _error = null;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Đã quét mã $displayCode — đặt PIN rồi bấm Kết nối ngay.')),
      );
    }
  }

  Future<void> _completePatientPairing() async {
    final code = _pairCodeCtrl.text.trim();
    final pin = _pinCtrl.text.trim();
    if (code.length < 6) {
      setState(() => _error = 'Cần quét QR hoặc nhập mã 8 ký tự từ máy người nhà.');
      return;
    }
    if (pin.length < 4 || pin.length > 6 || int.tryParse(pin) == null) {
      setState(() => _error = 'Đặt mã PIN từ 4–6 số.');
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
      setState(() {
        _error = e.toString();
        if (kDebugMode) _showDevServerBox = true;
      });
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
      setState(() {
        _error = e.toString();
        if (kDebugMode) _showDevServerBox = true;
      });
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Widget _stepDots(NeuroPalette p) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(3, (i) {
        final active = i == _step;
        return Container(
          width: active ? 28 : 10,
          height: 10,
          margin: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            color: active ? p.ctaPrimaryBg : p.halo,
            borderRadius: BorderRadius.circular(10),
          ),
        );
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    const p = NeuroPalette.daylight;

    return Scaffold(
      backgroundColor: p.canvas,
      appBar: AppBar(
        title: const Text(AppCopy.appName),
        centerTitle: true,
        actions: [
          if (kDebugMode)
            IconButton(
              tooltip: 'Máy chủ (Dev)',
              icon: const Icon(Icons.dns_outlined),
              onPressed: () => setState(() => _showDevServerBox = !_showDevServerBox),
            ),
        ],
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _stepDots(p),
              const SizedBox(height: 20),

              if (_step == 0) ...[
                // STEP 1: VISUAL COUNTRY / LANGUAGE PICKER
                Center(
                  child: Container(
                    width: 84,
                    height: 84,
                    decoration: BoxDecoration(color: p.halo, shape: BoxShape.circle),
                    child: Icon(Icons.public_rounded, size: 44, color: p.inkPrimary),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Chọn quốc gia',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 18),
                ...CountryPreset.presets.map((c) {
                  final selected = c.countryCode == _selectedCountry;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(22),
                      onTap: () => setState(() => _selectedCountry = c.countryCode),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
                        decoration: BoxDecoration(
                          color: selected ? p.surface : p.surface.withValues(alpha: 0.7),
                          borderRadius: BorderRadius.circular(22),
                          border: Border.all(
                            color: selected ? p.ctaPrimaryBg : p.border,
                            width: selected ? 2.2 : 1.2,
                          ),
                          boxShadow: selected ? p.softCardShadows : null,
                        ),
                        child: Row(
                          children: [
                            Text(c.flagEmoji, style: const TextStyle(fontSize: 32)),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    c.countryNameVi,
                                    style: TextStyle(
                                      fontSize: 20,
                                      fontWeight: FontWeight.w800,
                                      color: p.inkPrimary,
                                    ),
                                  ),
                                  Text(
                                    '${c.languageName} • ${c.emergencyLabelVi}',
                                    style: TextStyle(fontSize: 15, color: p.inkSecondary),
                                  ),
                                ],
                              ),
                            ),
                            if (selected)
                              Icon(Icons.check_circle_rounded, color: p.ctaPrimaryBg, size: 28),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () => setState(() => _step = 1),
                  child: const Text('Tiếp tục'),
                ),
              ] else if (_step == 1) ...[
                // STEP 2: COMPACT VISUAL CONSENT (PDPL 91/2025 + SAFETY)
                Center(
                  child: Container(
                    width: 84,
                    height: 84,
                    decoration: BoxDecoration(color: p.halo, shape: BoxShape.circle),
                    child: Icon(Icons.verified_user_outlined, size: 42, color: p.inkPrimary),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  'Quyền riêng tư & An toàn',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 16),
                _consentCard(
                  p,
                  icon: Icons.lock_outline_rounded,
                  title: 'Bảo mật dữ liệu sức khỏe',
                  subtitle: 'Mã hóa riêng theo Luật 91/2025/QH15. Xuất hoặc xóa sạch bất cứ lúc nào.',
                  value: _consentHealth,
                  onChanged: (v) => setState(() => _consentHealth = v),
                ),
                const SizedBox(height: 12),
                _consentCard(
                  p,
                  icon: Icons.family_restroom_rounded,
                  title: 'Đồng bộ với người nhà',
                  subtitle: 'Gửi lịch thuốc & tình trạng uống thuốc cho người nhà được cấp quyền.',
                  value: _consentSync,
                  onChanged: (v) => setState(() => _consentSync = v),
                ),
                const SizedBox(height: 12),
                _consentCard(
                  p,
                  icon: Icons.medical_information_outlined,
                  title: 'Hỗ trợ nhắc, không thay bác sĩ',
                  subtitle: 'Không khuyên uống bù/bỏ liều. Báo thức máy không cam kết tuyệt đối 100%.',
                  value: _consentSafety,
                  onChanged: (v) => setState(() => _consentSafety = v),
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        onPressed: () => setState(() => _step = 0),
                        child: const Text('Quay lại'),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      flex: 2,
                      child: ElevatedButton(
                        onPressed: (_consentHealth && _consentSync && _consentSafety)
                            ? () => setState(() => _step = 2)
                            : null,
                        child: const Text('Đồng ý'),
                      ),
                    ),
                  ],
                ),
              ] else ...[
                // STEP 3: VISUAL ROLE SELECTION + CONCISE AUTH / PAIRING
                Text(
                  'Ai dùng máy này?',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineMedium,
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: _roleTile(
                        p,
                        icon: Icons.elderly_rounded,
                        label: 'Người bệnh',
                        selected: _chosenRole == 'PATIENT',
                        onTap: () => setState(() {
                          _chosenRole = 'PATIENT';
                          _error = null;
                        }),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: _roleTile(
                        p,
                        icon: Icons.family_restroom_rounded,
                        label: 'Người nhà',
                        selected: _chosenRole == 'CAREGIVER',
                        onTap: () => setState(() {
                          _chosenRole = 'CAREGIVER';
                          _error = null;
                        }),
                      ),
                    ),
                  ],
                ),

                // Compact collapsible Dev/GĐ1 Server URL bar (ONLY in debug builds)
                if (kDebugMode) ...[
                  const SizedBox(height: 14),
                  InkWell(
                    borderRadius: BorderRadius.circular(14),
                    onTap: () => setState(() => _showDevServerBox = !_showDevServerBox),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      decoration: BoxDecoration(
                        color: p.surface,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: p.border),
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.dns_rounded, size: 18, color: p.inkSecondary),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              'Máy chủ (Dev): ${_serverUrlCtrl.text}',
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: p.inkSecondary),
                            ),
                          ),
                          Text(
                            _showDevServerBox ? 'Thu gọn' : 'Đổi / Thử',
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: p.accentSage),
                          ),
                        ],
                      ),
                    ),
                  ),
                  if (_showDevServerBox) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: p.surface,
                        borderRadius: BorderRadius.circular(18),
                        border: Border.all(color: p.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            controller: _serverUrlCtrl,
                            keyboardType: TextInputType.url,
                            decoration: const InputDecoration(
                              labelText: 'Server URL (LAN IP hoặc 127.0.0.1:3000)',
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
                                  minimumSize: const Size(72, 44),
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                ),
                                onPressed: _testingServer ? null : _saveAndTestServerInline,
                                icon: _testingServer
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                                      )
                                    : const Icon(Icons.network_check_rounded, size: 18),
                                label: Text(
                                  _testingServer ? 'Đang thử...' : 'Kiểm tra kết nối',
                                  style: const TextStyle(fontSize: 14),
                                ),
                              ),
                              OutlinedButton(
                                style: OutlinedButton.styleFrom(
                                  minimumSize: const Size(60, 44),
                                  padding: const EdgeInsets.symmetric(horizontal: 12),
                                ),
                                onPressed: () {
                                  _serverUrlCtrl.text = 'http://127.0.0.1:3000';
                                  _saveAndTestServerInline();
                                },
                                child: const Text('USB adb', style: TextStyle(fontSize: 14)),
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
                              ),
                              child: Text(
                                _connectionResult!.summaryVi,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: _connectionResult!.ok ? p.confirmedFg : p.softAlertFg,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ],

                const SizedBox(height: 14),
                if (_error != null)
                  Container(
                    padding: const EdgeInsets.all(14),
                    margin: const EdgeInsets.only(bottom: 14),
                    decoration: BoxDecoration(
                      color: p.softAlertBg,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: p.softAlertBorder, width: 1.5),
                    ),
                    child: Text(
                      _error!,
                      style: TextStyle(color: p.softAlertFg, fontSize: 15, fontWeight: FontWeight.w700),
                    ),
                  ),

                if (_chosenRole == 'PATIENT') ...[
                  ElevatedButton.icon(
                    onPressed: _scanQrCode,
                    icon: const Icon(Icons.qr_code_scanner_rounded, size: 28),
                    label: const Text('Quét mã QR từ máy người nhà'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _pairCodeCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Hoặc nhập mã 8 ký tự (VD: ABCD-2345)',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _pinCtrl,
                    keyboardType: TextInputType.number,
                    obscureText: true,
                    maxLength: 6,
                    decoration: const InputDecoration(
                      labelText: 'Mã PIN mở cài đặt (4–6 số)',
                    ),
                  ),
                  const SizedBox(height: 10),
                  ElevatedButton(
                    onPressed: _loading ? null : _completePatientPairing,
                    child: _loading
                        ? const CircularProgressIndicator(color: Colors.white)
                        : const Text('Kết nối ngay'),
                  ),
                ] else ...[
                  Row(
                    children: [
                      Expanded(
                        child: ChoiceChip(
                          label: const Center(child: Text('Đăng ký', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
                          selected: _isRegisterMode,
                          onSelected: (_) => setState(() => _isRegisterMode = true),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: ChoiceChip(
                          label: const Center(child: Text('Đăng nhập', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700))),
                          selected: !_isRegisterMode,
                          onSelected: (_) => setState(() => _isRegisterMode = false),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  if (_isRegisterMode) ...[
                    TextField(
                      controller: _nameCtrl,
                      decoration: const InputDecoration(labelText: 'Tên của bạn (VD: Lan)'),
                    ),
                    const SizedBox(height: 12),
                  ],
                  TextField(
                    controller: _emailCtrl,
                    keyboardType: TextInputType.emailAddress,
                    decoration: const InputDecoration(labelText: 'Email hoặc Số điện thoại'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _passCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'Mật khẩu (từ 8 ký tự)'),
                  ),
                  const SizedBox(height: 18),
                  ElevatedButton(
                    onPressed: _loading ? null : _completeCaregiverAuth,
                    child: _loading
                        ? const CircularProgressIndicator(color: Colors.white)
                        : Text(_isRegisterMode ? 'Tạo tài khoản' : 'Đăng nhập'),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _consentCard(
    NeuroPalette p, {
    required IconData icon,
    required String title,
    required String subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(20),
      onTap: () => onChanged(!value),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: value ? p.confirmedBg : p.surface,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: value ? p.confirmedBorder : p.border,
            width: value ? 2 : 1.2,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(color: p.halo, shape: BoxShape.circle),
              child: Icon(icon, color: p.inkPrimary, size: 24),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: p.inkPrimary)),
                  const SizedBox(height: 2),
                  Text(subtitle, style: TextStyle(fontSize: 14, color: p.inkSecondary, height: 1.35)),
                ],
              ),
            ),
            Checkbox(value: value, onChanged: (v) => onChanged(v ?? false)),
          ],
        ),
      ),
    );
  }

  Widget _roleTile(
    NeuroPalette p, {
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(22),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 12),
        decoration: BoxDecoration(
          color: selected ? p.ctaPrimaryBg : p.surface,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: selected ? p.ctaPrimaryBg : p.border, width: 1.5),
          boxShadow: selected ? p.softCardShadows : null,
        ),
        child: Column(
          children: [
            Icon(icon, size: 42, color: selected ? p.ctaPrimaryFg : p.inkPrimary),
            const SizedBox(height: 8),
            Text(
              label,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w800,
                color: selected ? p.ctaPrimaryFg : p.inkPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

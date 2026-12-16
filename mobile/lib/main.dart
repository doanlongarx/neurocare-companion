import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'core/i18n/app_strings.dart';
import 'core/theme/neuro_theme.dart';
import 'data/local/encrypted_local_db.dart';
import 'data/remote/api_client.dart';
import 'data/sync/patient_sync_coordinator.dart';
import 'features/caregiver/caregiver_dashboard_screen.dart';
import 'features/onboarding/onboarding_screen.dart';
import 'features/patient/patient_home_screen.dart';
import 'native_bridge/alarm_engine_bridge.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const NeuroCareApp());
}

class NeuroCareApp extends StatefulWidget {
  const NeuroCareApp({super.key});

  @override
  State<NeuroCareApp> createState() => _NeuroCareAppState();
}

class _NeuroCareAppState extends State<NeuroCareApp> {
  final _localDb = EncryptedLocalDb();
  final _api = NeuroCareApiClient();
  final _alarmBridge = AlarmEngineBridge();
  late final PatientSyncCoordinator _syncCoordinator;

  String? _role; // null -> Onboarding, 'PATIENT' -> PatientHomeScreen, 'CAREGIVER' -> CaregiverDashboard
  bool _booting = true;

  @override
  void initState() {
    super.initState();
    _syncCoordinator = PatientSyncCoordinator(
      localDb: _localDb,
      api: _api,
      alarmBridge: _alarmBridge,
    );
    _restoreSession();
  }

  @override
  void dispose() {
    _syncCoordinator.dispose();
    super.dispose();
  }

  Future<void> _restoreSession() async {
    try {
      final savedRole = await _localDb.getKv('device_role');
      if (savedRole == 'PATIENT' && await _api.isPatientDevicePaired()) {
        _role = 'PATIENT';
      } else if (savedRole == 'CAREGIVER' && await _api.hasCaregiverSession()) {
        _role = 'CAREGIVER';
      } else {
        _role = null;
      }
    } catch (_) {
      _role = null;
    } finally {
      if (mounted) setState(() => _booting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: AppCopy.appName,
      debugShowCheckedModeBanner: false,
      theme: NeuroTypography.buildTheme(NeuroPalette.daylight),
      locale: const Locale('vi', 'VN'),
      supportedLocales: const [Locale('vi', 'VN'), Locale('en', 'US')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: _booting
          ? const Scaffold(
              body: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 16),
                    Text('Đang khởi động NeuroCare Companion...', style: TextStyle(fontSize: 20)),
                  ],
                ),
              ),
            )
          : _role == 'PATIENT'
              ? PatientHomeScreen(
                  localDb: _localDb,
                  api: _api,
                  alarmBridge: _alarmBridge,
                  syncCoordinator: _syncCoordinator,
                  onResetRole: () => setState(() => _role = null),
                )
              : _role == 'CAREGIVER'
                  ? CaregiverDashboardScreen(
                      localDb: _localDb,
                      api: _api,
                      alarmBridge: _alarmBridge,
                      onLogout: () => setState(() => _role = null),
                    )
                  : OnboardingScreen(
                      localDb: _localDb,
                      api: _api,
                      alarmBridge: _alarmBridge,
                      onCompleted: (role) => setState(() => _role = role),
                    ),
    );
  }
}

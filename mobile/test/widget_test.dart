import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neurocare_companion/core/i18n/app_strings.dart';
import 'package:neurocare_companion/core/theme/neuro_theme.dart';
import 'package:neurocare_companion/core/widgets/adaptive_confirm_button.dart';
import 'package:neurocare_companion/data/remote/api_client.dart';
import 'package:neurocare_companion/data/remote/app_update_service.dart';

void main() {
  test('Sundowning evening theme activates between 16:30 and 06:00', () {
    expect(
      NeuroPalette.shouldUseSundowning(DateTime(2026, 12, 16, 14, 0), enabled: true),
      isFalse,
    );
    expect(
      NeuroPalette.shouldUseSundowning(DateTime(2026, 12, 16, 17, 0), enabled: true),
      isTrue,
    );
    expect(
      NeuroPalette.shouldUseSundowning(DateTime(2026, 12, 16, 5, 30), enabled: true),
      isTrue,
    );
    expect(
      NeuroPalette.shouldUseSundowning(DateTime(2026, 12, 16, 20, 0), enabled: false),
      isFalse,
    );
  });

  test('Clinical safety strings obey mandatory non-advice and honesty rules', () {
    expect(AppCopy.missedDoseSafeDefault, contains('Không tự ý uống gấp đôi'));
    expect(AppCopy.missedDoseSafeDefault, contains('bác sĩ hoặc dược sĩ'));
    expect(AppCopy.honestAlarmDisclosure, contains('không cam kết chính xác tuyệt đối 100%'));
    final vn = CountryPreset.byCode('VN');
    expect(vn.emergencyMedicalNumber, '115');
    expect(vn.defaultTimezone, 'Asia/Ho_Chi_Minh');
  });

  test('GitHub Releases semantic version comparator accurately detects newer updates', () {
    expect(AppUpdateService.isNewerVersion('v0.2.0', '0.1.0'), isTrue);
    expect(AppUpdateService.isNewerVersion('0.1.1', '0.1.0'), isTrue);
    expect(AppUpdateService.isNewerVersion('1.0.0', '0.9.9'), isTrue);
    expect(AppUpdateService.isNewerVersion('v0.1.0', '0.1.0'), isFalse);
    expect(AppUpdateService.isNewerVersion('0.0.9', '0.1.0'), isFalse);
  });

  test('Network error classifier distinguishes TIMEOUT, CONNECTION_REFUSED, CLEARTEXT_BLOCKED', () {
    final t = NeuroCareApiClient.classifyNetworkError(
      TimeoutException('timeout'),
      'http://192.168.1.42:3000',
    );
    expect(t.code, 'TIMEOUT');

    final r = NeuroCareApiClient.classifyNetworkError(
      Exception('SocketException: Connection refused'),
      'http://127.0.0.1:3000',
    );
    expect(r.code, 'CONNECTION_REFUSED');
    expect(r.messageVi, contains('adb reverse'));

    final c = NeuroCareApiClient.classifyNetworkError(
      Exception('Cleartext HTTP traffic to 192.168.1.42 not permitted'),
      'http://192.168.1.42:3000',
    );
    expect(c.code, 'CLEARTEXT_BLOCKED');
  });

  testWidgets(
    'Parkinson Tremor Filter (HOLD mode) ignores accidental short tap and confirms on sustained hold',
    (tester) async {
      var confirmCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: AdaptiveConfirmButton(
                label: 'ĐÃ UỐNG THUỐC NÀY',
                gestureType: 'HOLD',
                holdDurationMs: 400,
                hapticEnabled: false,
                palette: NeuroPalette.daylight,
                onConfirmed: () => confirmCount++,
              ),
            ),
          ),
        ),
      );

      final center = tester.getCenter(find.text('ĐÃ UỐNG THUỐC NÀY'));

      // 1. Short tremor tap (100ms < 400ms) must NOT trigger confirmation
      final shortGesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 100));
      await shortGesture.up();
      await tester.pump();
      expect(confirmCount, 0);

      // 2. Sustained hold (500ms >= 400ms) MUST trigger confirmation exactly once
      final holdGesture = await tester.startGesture(center);
      await tester.pump(const Duration(milliseconds: 500));
      await holdGesture.up();
      await tester.pump();
      expect(confirmCount, 1);
    },
  );
}

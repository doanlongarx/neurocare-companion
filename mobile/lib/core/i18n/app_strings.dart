/// Pre-launch Country & Language configuration (i18n-ready; natural Vietnamese vi_VN in Phase 1).
class CountryPreset {
  final String countryCode;
  final String flagEmoji;
  final String countryNameVi;
  final String localeCode;
  final String languageName;
  final String defaultTimezone;
  final String emergencyMedicalNumber;
  final String emergencyLabelVi;
  final bool use24Hour;

  const CountryPreset({
    required this.countryCode,
    required this.flagEmoji,
    required this.countryNameVi,
    required this.localeCode,
    required this.languageName,
    required this.defaultTimezone,
    required this.emergencyMedicalNumber,
    required this.emergencyLabelVi,
    required this.use24Hour,
  });

  static const presets = [
    CountryPreset(
      countryCode: 'VN',
      flagEmoji: '🇻🇳',
      countryNameVi: 'Việt Nam',
      localeCode: 'vi_VN',
      languageName: 'Tiếng Việt',
      defaultTimezone: 'Asia/Ho_Chi_Minh',
      emergencyMedicalNumber: '115',
      emergencyLabelVi: 'Cấp cứu 115',
      use24Hour: true,
    ),
    CountryPreset(
      countryCode: 'US',
      flagEmoji: '🇺🇸',
      countryNameVi: 'Hoa Kỳ',
      localeCode: 'en_US',
      languageName: 'English',
      defaultTimezone: 'America/New_York',
      emergencyMedicalNumber: '911',
      emergencyLabelVi: 'Cấp cứu 911',
      use24Hour: false,
    ),
    CountryPreset(
      countryCode: 'GB',
      flagEmoji: '🇬🇧',
      countryNameVi: 'Anh',
      localeCode: 'en_GB',
      languageName: 'English (UK)',
      defaultTimezone: 'Europe/London',
      emergencyMedicalNumber: '999',
      emergencyLabelVi: 'Cấp cứu 999',
      use24Hour: true,
    ),
    CountryPreset(
      countryCode: 'JP',
      flagEmoji: '🇯🇵',
      countryNameVi: 'Nhật Bản',
      localeCode: 'ja_JP',
      languageName: 'Tiếng Việt / Nhật',
      defaultTimezone: 'Asia/Tokyo',
      emergencyMedicalNumber: '119',
      emergencyLabelVi: 'Cấp cứu 119',
      use24Hour: true,
    ),
  ];

  static CountryPreset byCode(String code) {
    return presets.firstWhere(
      (p) => p.countryCode == code,
      orElse: () => presets.first,
    );
  }
}

/// Short, natural Vietnamese clinical & safety copy (strictly preserving all medical invariants).
class AppCopy {
  static const appName = 'NeuroCare';

  /// MANDATORY SAFE DEFAULT FOR MISSED / OVERDUE DOSE (Scenario 3 — NEVER advises doubling/taking/skipping)
  static const missedDoseSafeDefault =
      'Đã quá giờ uống. Không tự ý uống gấp đôi. Hãy gọi bác sĩ hoặc dược sĩ.';

  /// Honest alarm reliability disclosure (NEVER claims 100% accuracy)
  static const honestAlarmDisclosure =
      'Chuông điện thoại phụ thuộc pin và cài đặt máy, không cam kết chính xác tuyệt đối 100%. Hãy thử chuông thực tế sau khi cài.';

  /// Medical non-SaMD disclaimer
  static const medicalDisclaimer =
      'Ứng dụng chỉ hỗ trợ nhắc giờ uống thuốc kèm ảnh thật — không thay thế bác sĩ hay dược sĩ.';

  /// Explicit PDPL Law 91/2025/QH15 consent summary
  static const pdplNotice =
      'Thông tin sức khỏe được mã hóa riêng theo Luật Bảo vệ dữ liệu cá nhân 91/2025/QH15. Bạn có thể xuất hoặc xóa sạch dữ liệu bất cứ lúc nào.';

  static String dayPartLabelVi(int hour) {
    if (hour >= 5 && hour < 11) return 'Sáng';
    if (hour >= 11 && hour < 14) return 'Trưa';
    if (hour >= 14 && hour < 18) return 'Chiều';
    return 'Tối';
  }

  static String weekdayVi(int weekday) {
    switch (weekday) {
      case DateTime.monday:
        return 'Thứ 2';
      case DateTime.tuesday:
        return 'Thứ 3';
      case DateTime.wednesday:
        return 'Thứ 4';
      case DateTime.thursday:
        return 'Thứ 5';
      case DateTime.friday:
        return 'Thứ 6';
      case DateTime.saturday:
        return 'Thứ 7';
      case DateTime.sunday:
        return 'Chủ nhật';
      default:
        return '';
    }
  }

  static String formatPillQty(double qty) {
    if ((qty - 0.5).abs() < 0.01) return 'Nửa viên';
    if ((qty - 1.5).abs() < 0.01) return '1,5 viên';
    if (qty == qty.roundToDouble()) return '${qty.toInt()} viên';
    return '$qty viên';
  }

  static String mealRuleLabelVi(String rule, int offsetMin) {
    switch (rule) {
      case 'BEFORE_MEAL':
        return offsetMin > 0 ? 'Trước ăn $offsetMin phút' : 'Uống trước ăn';
      case 'AFTER_MEAL':
        return offsetMin > 0 ? 'Sau ăn $offsetMin phút' : 'Uống sau ăn';
      case 'AVOID_HIGH_PROTEIN_WINDOW':
        return offsetMin > 0 ? 'Cách bữa đạm $offsetMin phút' : 'Tránh bữa giàu đạm';
      default:
        return '';
    }
  }
}

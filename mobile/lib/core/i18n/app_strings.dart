/// Pre-launch Country & Language configuration (i18n-ready; Vietnamese vi_VN 100% complete in Phase 1).
class CountryPreset {
  final String countryCode;
  final String countryNameVi;
  final String localeCode;
  final String languageName;
  final String defaultTimezone;
  final String emergencyMedicalNumber;
  final String emergencyLabelVi;
  final bool use24Hour;

  const CountryPreset({
    required this.countryCode,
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
      countryNameVi: 'Việt Nam',
      localeCode: 'vi_VN',
      languageName: 'Tiếng Việt (Đầy đủ GĐ1)',
      defaultTimezone: 'Asia/Ho_Chi_Minh',
      emergencyMedicalNumber: '115',
      emergencyLabelVi: 'Cấp cứu y tế 115',
      use24Hour: true,
    ),
    CountryPreset(
      countryCode: 'US',
      countryNameVi: 'Hoa Kỳ (United States)',
      localeCode: 'en_US',
      languageName: 'English (Sẵn sàng mở rộng)',
      defaultTimezone: 'America/New_York',
      emergencyMedicalNumber: '911',
      emergencyLabelVi: 'Cấp cứu 911',
      use24Hour: false,
    ),
    CountryPreset(
      countryCode: 'GB',
      countryNameVi: 'Vương quốc Anh (UK)',
      localeCode: 'en_GB',
      languageName: 'English (UK)',
      defaultTimezone: 'Europe/London',
      emergencyMedicalNumber: '999',
      emergencyLabelVi: 'Cấp cứu 999',
      use24Hour: true,
    ),
    CountryPreset(
      countryCode: 'JP',
      countryNameVi: 'Nhật Bản (Japan)',
      localeCode: 'ja_JP',
      languageName: 'Tiếng Việt / Nhật (Mở rộng)',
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

/// Centralized clinical safety & UI copy (Vietnamese Phase 1).
class AppCopy {
  static const appName = 'NeuroCare Companion';

  /// MANDATORY SAFE DEFAULT FOR MISSED / OVERDUE DOSE (Scenario 3 — NEVER advises doubling/taking/skipping)
  static const missedDoseSafeDefault =
      'Đã quá giờ uống thuốc. Không tự ý uống gấp đôi. Vui lòng liên hệ bác sĩ hoặc dược sĩ.';

  /// Honest alarm reliability disclosure (NEVER claims 100% accuracy)
  static const honestAlarmDisclosure =
      'Lưu ý an toàn: Điện thoại di động có thể chịu giới hạn phần cứng hoặc hệ điều hành (hết pin, tắt nguồn, chế độ tiết kiệm pin). NeuroCare kết hợp chuông hệ thống cục bộ với giám sát từ xa của người thân — không cam kết chính xác tuyệt đối 100%.';

  /// Medical non-SaMD disclaimer
  static const medicalDisclaimer =
      'NeuroCare Companion là công cụ hỗ trợ nhắc uống thuốc kèm ảnh thật và kết nối người chăm sóc. Ứng dụng không chẩn đoán, không kê đơn và không thay thế chỉ định của bác sĩ hoặc dược sĩ.';

  /// Explicit PDPL Law 91/2025/QH15 consent summary
  static const pdplNotice =
      'Theo Luật Bảo vệ dữ liệu cá nhân số 91/2025/QH15, thông tin bệnh lý, lịch thuốc, ảnh thuốc và nhật ký triệu chứng là dữ liệu cá nhân nhạy cảm. Dữ liệu được mã hóa AES-256 trên máy và bạn có toàn quyền xuất hoặc xóa vĩnh viễn bất cứ lúc nào.';

  static String dayPartLabelVi(int hour) {
    if (hour >= 5 && hour < 11) return 'Buổi Sáng';
    if (hour >= 11 && hour < 14) return 'Buổi Trưa';
    if (hour >= 14 && hour < 18) return 'Buổi Chiều';
    return 'Buổi Tối';
  }

  static String weekdayVi(int weekday) {
    switch (weekday) {
      case DateTime.monday:
        return 'Thứ Hai';
      case DateTime.tuesday:
        return 'Thứ Ba';
      case DateTime.wednesday:
        return 'Thứ Tư';
      case DateTime.thursday:
        return 'Thứ Năm';
      case DateTime.friday:
        return 'Thứ Sáu';
      case DateTime.saturday:
        return 'Thứ Bảy';
      case DateTime.sunday:
        return 'Chủ Nhật';
      default:
        return '';
    }
  }

  static String formatPillQty(double qty) {
    if ((qty - 0.5).abs() < 0.01) return '1/2 viên (nửa viên)';
    if ((qty - 1.5).abs() < 0.01) return '1 viên rưỡi (1.5 viên)';
    if (qty == qty.roundToDouble()) return '${qty.toInt()} viên';
    return '$qty viên';
  }

  static String mealRuleLabelVi(String rule, int offsetMin) {
    switch (rule) {
      case 'BEFORE_MEAL':
        return offsetMin > 0
            ? 'Uống trước bữa ăn $offsetMin phút'
            : 'Uống trước bữa ăn';
      case 'AFTER_MEAL':
        return offsetMin > 0
            ? 'Uống sau bữa ăn $offsetMin phút'
            : 'Uống sau bữa ăn';
      case 'AVOID_HIGH_PROTEIN_WINDOW':
        return offsetMin > 0
            ? 'Cách bữa ăn giàu đạm ít nhất $offsetMin phút (theo chỉ định bác sĩ)'
            : 'Lưu ý khoảng cách với bữa ăn giàu đạm';
      default:
        return '';
    }
  }
}

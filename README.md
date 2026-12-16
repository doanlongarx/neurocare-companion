# NeuroCare Companion

Ứng dụng di động hỗ trợ nhắc uống thuốc trực quan kèm **ảnh thuốc thật**, kết nối giám sát người chăm sóc từ xa (**Server-Side Watchdog**) và giao diện tiếp cận chuẩn **WCAG 2.2 AAA** dành cho bệnh nhân **Parkinson (PD)** và **Alzheimer / Sa sút trí tuệ (AD)**.

> **Tuyên bố trung thực & miễn trừ y khoa:** NeuroCare Companion là công cụ hỗ trợ tuân thủ lịch dùng thuốc và phối hợp chăm sóc — không chẩn đoán, không kê đơn, không tự đưa ra lời khuyên xử trí quên liều/uống bù và không thay thế bác sĩ/dược sĩ. Do giới hạn phần cứng và hệ điều hành di động, ứng dụng không cam kết độ chính xác báo thức tuyệt đối 100%, mà kết hợp báo thức Native cục bộ với Server Watchdog và kiểm thử trên thiết bị thật.

---

## Kiến trúc & Điểm nổi bật (Giai đoạn 1 — MVP)

- **Nền tảng Native (Không dùng PWA):** Flutter (Android 9+ `minSdk = 28`, `arm64-v8a` & `armeabi-v7a`, sẵn sàng cầu nối Swift `AlarmKit` cho iOS 26+).
- **Báo thức hệ thống Android 9–16:**
  - Dùng `SCHEDULE_EXACT_ALARM` + `AlarmManager.setAlarmClock` (không khai báo `USE_EXACT_ALARM` để tuân thủ Google Play).
  - Kiểm tra song song `canScheduleExactAlarms()` & `canUseFullScreenIntent()`, tự đặt lại lịch ngay qua `ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED`, và cảnh báo Người chăm sóc khi tắt quyền.
  - **Direct Boot an toàn:** Lưu chỉ mục lịch tối giản PHI-free trong Device-Encrypted Storage (`LOCKED_BOOT_COMPLETED`), chỉ mở SQLCipher sau `USER_UNLOCKED`.
  - Chống crash `ForegroundServiceStartNotAllowedException` trên Android 14+ với fallback kênh `NotificationChannel` (`USAGE_ALARM`).
- **9 Kịch bản biên an toàn:** Tài khoản & ghép đôi QR/8 ký tự + phân quyền + thu hồi quyền + chống gọi dồn dập (`OPEN → CLAIMED → RESOLVED`), khóa nút chống uống trùng + chỉnh sửa kèm `audit_logs` bất biến, ghi nhận uống trễ không kèm lời khuyên, gộp nhiều thuốc cùng giờ xác nhận từng viên, phát hiện đổi múi giờ/chỉnh đồng hồ + bù độ lệch RTC/`ELAPSED_REALTIME_WAKEUP`, Server Watchdog không giả định heartbeat nền, Graceful Degradation khi server gián đoạn, đối soát offline & cảnh báo chênh lệch, đồng bộ lịch từ xa 2 pha (`PENDING_APPLY → APPLIED`).
- **Thiết kế Ceramic-Porcelain chuẩn WCAG 2.2 AAA:** Nền sứ mát `#ECF0F4`, thẻ nổi mềm `#F9FAFC`, khung ảnh viên thuốc thật trong vùng halo dịu mắt, nút hành động chính Obsidian `#0F141E` tương phản >18:1, tự động chuyển giao diện chiều tối dịu mắt (**Sundowning**) và hỗ trợ bộ lọc rung tay Parkinson (`0.3s–1.5s`).
- **Thông báo & Tự cập nhật trong ứng dụng (GitHub Releases):**
  - Trung tâm thông báo trong app kèm đếm chưa đọc, đánh dấu đã đọc và thông báo khay hệ thống Android trên máy Người chăm sóc (tuyệt đối không bật pop-up làm rối Chế độ Bệnh nhân).
  - Tự động kiểm tra bản phát hành mới từ **GitHub Releases** (`doanlongarx/neurocare-companion`), tải APK vào `filesDir/updates/`, **kiểm tra toàn vẹn SHA-256** và mở trình cài đặt Android qua `FileProvider`.
- **Tuân thủ Luật Bảo vệ dữ liệu cá nhân 91/2025/QH15:** Mã hóa cục bộ AES-256 SQLCipher + Keystore, đồng ý rõ ràng khi khởi tạo, xuất dữ liệu JSON và xóa vĩnh viễn hồ sơ.

---

## Cấu trúc thư mục

```text
├── backend/                     # Node.js 22 + TypeScript + Fastify + PostgreSQL 16 + Watchdog 30s
├── mobile/                      # Flutter + Native Kotlin (Android API 28-36) + Swift AlarmKit Bridge
├── scripts/                     # Script khởi chạy PostgreSQL & Backend cục bộ trên Windows
├── docs/                        # Hướng dẫn kiểm thử trên máy Android thật (LAN IP / adb reverse)
└── .github/workflows/           # Tự động build APK + SHA-256 & tạo GitHub Release khi push tag v*
```

## Chạy thử cục bộ & Phát hành bản cập nhật mới

1. **Chạy Backend & Kiểm thử máy Android thật:** Xem chi tiết tại [docs/local_android_testing.md](docs/local_android_testing.md).
2. **Phát hành bản cập nhật mới cho tính năng In-App Update:**
   - Cập nhật `version:` trong `mobile/pubspec.yaml` và `currentAppVersion` trong `mobile/lib/data/remote/app_update_service.dart` (ví dụ `0.2.0`).
   - Commit và gắn tag:
     ```bash
     git tag v0.2.0
     git push origin main --tags
     ```
   - GitHub Actions sẽ tự động biên dịch APK, sinh tệp `.sha256` và đăng lên **GitHub Releases** để ứng dụng trên máy Người chăm sóc phát hiện và cập nhật trực tiếp.

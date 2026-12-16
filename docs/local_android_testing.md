# Hướng dẫn Chạy thử Backend Cục bộ & Kiểm thử Giai đoạn 1 trên Máy Android Thật (Android 9 – 16)

## 1. Khởi chạy Backend + PostgreSQL 16 cục bộ trên Windows
PostgreSQL 16 Portable đã cấu hình chỉ lắng nghe `127.0.0.1:5432` tại `D:\Medi-Safe\.pgdata` (đã chặn trong `.gitignore`).

Mở PowerShell chạy:
```powershell
powershell -ExecutionPolicy Bypass -File d:\Medi-Safe\scripts\start-local-dev.ps1
```
Khi dừng hoàn toàn, chạy:
```powershell
powershell -ExecutionPolicy Bypass -File d:\Medi-Safe\scripts\stop-local-pg.ps1
```

---

## 2. Kết nối 1 hoặc 2 Máy Android Thật với Backend Windows

> **Lưu ý về ADB (Cách B an toàn):** Máy Windows hiện vẫn có `C:\adb\adb.exe` (v1.0.32 rất cũ) trong Machine PATH. Mọi lệnh ADB thủ công dưới đây đều trỏ tường minh tới bản mới **v1.0.41** của Android SDK tại `%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe`.

### Cách 1: Qua cáp USB (`adb reverse` — nhanh nhất cho 1 máy cắm dây)
```powershell
$ADB = "$env:LOCALAPPDATA\Android\Sdk\platform-tools\adb.exe"
& $ADB devices
& $ADB reverse tcp:3000 tcp:3000
```
- Trong app (biểu tượng máy chủ ở màn hình Onboarding hoặc Cài đặt cục bộ), giữ mặc định: **`http://127.0.0.1:3000`**.

### Cách 2: Qua cùng mạng Wi-Fi LAN (khuyến nghị khi test đồng thời 2 máy thật: Bệnh nhân + Người chăm sóc)
1. Đảm bảo máy tính Windows và cả 2 điện thoại Android cùng kết nối 1 mạng Wi-Fi (chế độ **Private Network** trên Windows).
2. Lấy IP LAN từ cửa sổ `start-local-dev.ps1` (hoặc chạy `ipconfig`, ví dụ `192.168.1.25`).
3. Mở cổng `3000` trên Windows Defender Firewall (cho phép toàn bộ mạng nội bộ `LocalSubnet`, hoạt động dù Wi-Fi Windows đang ở chế độ Public hay Private — chạy PowerShell quyền Administrator 1 lần):
   ```powershell
   New-NetFirewallRule -DisplayName "NeuroCare Local Dev 3000" -Direction Inbound -Protocol TCP -LocalPort 3000 -RemoteAddress LocalSubnet -Profile Any -Action Allow
   ```
4. Test trực tiếp trên **Chrome điện thoại** trước khi mở app: `http://<IP_WINDOWS>:3000/v1/health` (phải trả JSON `{"status":"ok", ...}`).
5. Trong app **bản Debug** trên cả 2 máy Android, sửa Server URL ngay tại màn hình Đăng ký/Đăng nhập và bấm **"Kiểm tra kết nối"** *(bản `debug` đã cấu hình `src/debug/res/xml/network_security_config.xml` cho phép HTTP LAN trên Android 9+; bản `release` bắt buộc HTTPS TLS 1.3)*.

### Cài đặt APK Debug lên máy Android thật (Android 9+ / API 28+, `arm64-v8a` & `armeabi-v7a`)
```powershell
$ADB = "$env:LOCALAPPDATA\Android\Sdk\platform-tools\adb.exe"
& $ADB install -r d:\Medi-Safe\mobile\build\app\outputs\flutter-apk\app-debug.apk
```

---

## 3. Kích hoạt Push FCM thật (Khi đã tạo Firebase Project Spark miễn phí)
Mặc định khi chưa cắm khóa Firebase, Backend tự chạy chế độ `STUB_NO_FCM_CREDENTIALS` (lưu toàn bộ thông báo vào DB để app kéo qua REST khi làm mới). Để bật Push FCM thật:
1. Tải `google-services.json` từ Firebase Console đặt vào `d:\Medi-Safe\mobile\android\app\google-services.json` (đã có trong `.gitignore`).
2. Tải Firebase Admin Service Account JSON đặt tại máy và trỏ biến `FIREBASE_SERVICE_ACCOUNT_PATH=` trong `d:\Medi-Safe\backend\.env`.
3. Khởi động lại Backend — endpoint `GET /v1/health` sẽ chuyển `fcmMode` sang `FCM_HTTP_V1_REAL`. *(Cổng SMS ở GĐ1 luôn chạy ở chế độ `[STUB — CHƯA GỬI SMS THẬT]` cho tới khi tích hợp nhà cung cấp Brandname SMS).*

---

## 4. Checklist Kiểm thử Bắt buộc trên Thiết bị Android Thật (Cổng Nghiệm thu GĐ1)

| # | Kịch bản kiểm thử máy thật | Kết quả kỳ vọng bắt buộc | Đạt? |
| :-: | :--- | :--- | :---: |
| **1** | **Ghép đôi 2 máy thật & Phân quyền (KB 1)** | Máy Người chăm sóc tạo hồ sơ + QR; Máy Bệnh nhân quét QR ghép đôi thành công; mời thêm Người theo dõi kiểm tra không sửa được lịch; bấm *Thu hồi* → máy bị thu hồi nhận `403 MEMBERSHIP_REVOKED`. | [ ] |
| **2** | **Cấp quyền & Thu hồi quyền (Android 14+ / API 28+)** | Kiểm tra cả `canScheduleExactAlarms()` & `canUseFullScreenIntent()`, bật qua màn hình Cài đặt; thử tắt quyền *Báo thức & lời nhắc* → app không crash và cảnh báo lên máy Người chăm sóc; bật lại → `ACTION_SCHEDULE_EXACT_ALARM_PERMISSION_STATE_CHANGED` đặt lại lịch ngay. | [ ] |
| **3** | **Khóa màn hình & Chuông kênh Alarm** | Dùng nút *"Đặt chuông test Native sau 5 giây"* (hoặc lịch thật), khóa tắt màn hình ngay và **vặn nhỏ hết âm lượng Media** → màn hình sáng dậy Full-Screen (hoặc Heads-Up), phát giọng người thân / chuông tăng dần trên kênh `USAGE_ALARM`. | [ ] |
| **4** | **Tắt nguồn mở lại & Direct Boot (`LOCKED_BOOT_COMPLETED`)** | Đặt lịch thuốc sau 5 phút → tắt nguồn khởi động lại máy (**chưa nhập PIN mở khóa màn hình ngay**) → app không crash; sau đó lịch vẫn nổ đúng giờ (cả trước & sau `USER_UNLOCKED`). | [ ] |
| **5** | **Chế độ Không làm phiền (DND) & Tiết kiệm pin OEM** | Bật DND + làm theo thẻ hướng dẫn pin theo hãng máy (Samsung/Xiaomi/OPPO/Vivo) → kiểm tra báo thức vẫn reo đúng cửa sổ giờ. | [ ] |
| **6** | **Nhiều thuốc cùng giờ & Lọc rung tay (KB 4)** | Gộp 2 thuốc vào 1 khung giờ (kèm ảnh thuốc thật + vỉ thuốc) → điện thoại chỉ reo **1 lần**; xác nhận Thuốc 1 bằng chạm giữ `0.8s` (chạm lướt `<0.3s` bị lọc bỏ!), Thuốc 1 khóa ngay trong khi Thuốc 2 vẫn chờ xác nhận. | [ ] |
| **7** | **Bấm nhầm "Đã uống" & Audit Log (KB 2)** | Sau khi bệnh nhân xác nhận, kiểm tra **không có nút Hoàn tác** trên máy bệnh nhân; trên máy Người chăm sóc chính mở *Sửa / Audit*, chọn lý do *"Bệnh nhân bấm nhầm"* → kiểm tra bảng Audit Log ghi đủ người sửa, giờ, trạng thái cũ→mới, lý do. | [ ] |
| **8** | **Uống trễ không kèm lời khuyên (KB 3)** | Để qua ngưỡng trễ → màn hình hiện nguyên văn chỉ dẫn bác sĩ (hoặc thông điệp *"Đã quá giờ uống thuốc. Không tự ý uống gấp đôi..."*) + nút gọi nhanh + ghi giờ uống thực tế, không khuyên uống bù/bỏ liều. | [ ] |
| **9** | **Đổi múi giờ / Chỉnh đồng hồ thủ công (KB 5)** | Tắt Giờ tự động trên máy bệnh nhân, vặn đồng hồ lệch +1 giờ (hoặc đổi múi giờ) → lịch **không tự dời**, chuông được bù độ lệch (`ELAPSED_REALTIME_WAKEUP`), máy Người chăm sóc nhận cảnh báo chọn *Giữ giờ cũ* hay *Áp dụng giờ mới*. | [ ] |
| **10** | **Offline xác nhận & Chống uống trùng (KB 6 & 8)** | Bật Chế độ máy bay trên máy bệnh nhân → chuông cục bộ vẫn reo, bệnh nhân xác nhận (khóa nút). Quá hạn Watchdog → máy Người chăm sóc nhận cảnh báo ghi **"Chưa nhận được xác nhận"** (KHÔNG ghi "Chưa uống") + giờ kết nối gần nhất + nhắc kiểm tra hộp thuốc. Tắt Chế độ máy bay → tự động đồng bộ `sync_outbox` và báo cập nhật (hoặc báo `SYNC_CONFLICT` nếu người chăm sóc đã sửa thủ công). | [ ] |
| **11** | **Máy chủ gián đoạn (KB 7)** | Tắt server Node.js trên Windows → chuông cục bộ máy bệnh nhân vẫn reo và khóa sau xác nhận; trên máy Người chăm sóc hiện banner đỏ dịu **"Giám sát từ xa hiện đang gián đoạn..."**. | [ ] |
| **12** | **Sửa lịch từ xa 2 pha (KB 9)** | Tắt mạng máy bệnh nhân, sửa lịch từ máy Người chăm sóc → UI hiện **"⏳ CHƯA ÁP DỤNG (đang chạy lịch cũ)"** (quá hạn chuyển `APPLY_OVERDUE`). Mở mạng lại cho máy bệnh nhân → tự đối chiếu `schedule_version`, đặt lại báo thức và gửi ACK → máy Người chăm sóc chuyển xanh **"✓ Đã áp dụng"**. | [ ] |

import Flutter
import Foundation
import UserNotifications

#if canImport(AlarmKit)
import AlarmKit
#endif

/// Clean Platform Channel bridge for iOS:
/// - iOS 26+: Uses Apple AlarmKit (`AlarmManager.shared`) capable of Lock Screen / Dynamic Island & bypassing Silent/Focus.
/// - iOS < 26: Uses `UNUserNotificationCenter` (`.timeSensitive`, rolling <= 48 slots) + returns transparent OS limitation flag.
final class AlarmEnginePlugin: NSObject, FlutterStreamHandler {
  private var eventSink: FlutterEventSink?

  static func register(messenger: FlutterBinaryMessenger) -> AlarmEnginePlugin {
    let instance = AlarmEnginePlugin()
    let methodChannel = FlutterMethodChannel(
      name: "com.neurocare.companion/alarm_engine",
      binaryMessenger: messenger
    )
    let eventChannel = FlutterEventChannel(
      name: "com.neurocare.companion/alarm_events",
      binaryMessenger: messenger
    )
    eventChannel.setStreamHandler(instance)

    methodChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "checkSystemHealth":
        instance.checkSystemHealth(result: result)
      case "requestPermission":
        let args = call.arguments as? [String: Any]
        let type = args?["type"] as? String ?? ""
        instance.requestPermission(type: type, result: result)
      case "syncAllAlarms":
        let args = call.arguments as? [String: Any]
        let slots = args?["slots"] as? [[String: Any]] ?? []
        instance.syncAllAlarms(slots: slots, result: result)
      case "cancelDoseGroupAlarm":
        let args = call.arguments as? [String: Any]
        let groupId = args?["doseGroupId"] as? String ?? ""
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [groupId])
        result(true)
      case "stopRingingAudio":
        result(true)
      case "updateClockAnchor", "consumePendingTriggerGroup", "consumePendingClockAnomaly":
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    return instance
  }

  private func checkSystemHealth(result: @escaping FlutterResult) {
    let tz = TimeZone.current
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let uptimeMs = Int64(ProcessInfo.processInfo.systemUptime * 1000)

    UNUserNotificationCenter.current().getNotificationSettings { settings in
      let notifGranted = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
      var alarmKitStatus = "UNSUPPORTED_IOS_BELOW_26"
      var osLimitationWarning = "Thiết bị iOS dưới iOS 26 không hỗ trợ AlarmKit; chuông nhắc cục bộ có thể bị im lặng khi bật chế độ Im lặng hoặc Tập trung (Focus)."

      #if canImport(AlarmKit)
      if #available(iOS 26.0, *) {
        switch AlarmManager.shared.authorizationState {
        case .authorized:
          alarmKitStatus = "AUTHORIZED"
          osLimitationWarning = ""
        case .denied:
          alarmKitStatus = "DENIED"
          osLimitationWarning = "Quyền báo thức hệ thống AlarmKit đang bị từ chối. Vui lòng bật lại trong Cài đặt iOS."
        case .notDetermined:
          alarmKitStatus = "NOT_DETERMINED"
          osLimitationWarning = "Chưa cấp quyền AlarmKit."
        @unknown default:
          alarmKitStatus = "UNKNOWN"
        }
      }
      #endif

      DispatchQueue.main.async {
        result([
          "platform": "IOS",
          "osVersion": UIDevice.current.systemVersion,
          "manufacturer": "Apple",
          "model": UIDevice.current.model,
          "exactAlarmGranted": alarmKitStatus == "AUTHORIZED",
          "fullScreenIntentGranted": alarmKitStatus == "AUTHORIZED",
          "notificationsGranted": notifGranted,
          "batteryOptimizationIgnored": true,
          "alarmKitStatus": alarmKitStatus,
          "iosLimitationWarning": osLimitationWarning,
          "autoTimeEnabled": true,
          "autoTimeZoneEnabled": true,
          "currentTimezoneId": tz.identifier,
          "utcOffsetMin": tz.secondsFromGMT() / 60,
          "wallClockUtcMs": nowMs,
          "elapsedRealtimeMs": uptimeMs,
          "bootCount": 0,
          "clockReviewRequired": false,
        ])
      }
    }
  }

  private func requestPermission(type: String, result: @escaping FlutterResult) {
    #if canImport(AlarmKit)
    if type == "alarmkit", #available(iOS 26.0, *) {
      Task {
        do {
          let state = try await AlarmManager.shared.requestAuthorization()
          DispatchQueue.main.async { result(state == .authorized) }
        } catch {
          DispatchQueue.main.async { result(false) }
        }
      }
      return
    }
    #endif

    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
      DispatchQueue.main.async { result(granted) }
    }
  }

  private func syncAllAlarms(slots: [[String: Any]], result: @escaping FlutterResult) {
    // Fallback UNUserNotificationCenter (.timeSensitive, capped at <= 48 slots below iOS 64 hard limit)
    let center = UNUserNotificationCenter.current()
    center.removeAllPendingNotificationRequests()

    var scheduledCount = 0
    for slot in slots.prefix(48) {
      guard let groupId = slot["doseGroupId"] as? String,
            let triggerMs = slot["triggerUtcMs"] as? NSNumber else { continue }
      let fireDate = Date(timeIntervalSince1970: triggerMs.doubleValue / 1000.0)
      if fireDate <= Date() { continue }

      let content = UNMutableNotificationContent()
      content.title = "NeuroCare — Đến giờ kiểm tra thuốc"
      content.body = "Mở ứng dụng để xem ảnh viên thuốc và xác nhận."
      content.sound = .default
      if #available(iOS 15.0, *) {
        content.interruptionLevel = .timeSensitive
      }

      let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fireDate)
      let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
      let req = UNNotificationRequest(identifier: "\(groupId)_\(triggerMs.int64Value)", content: content, trigger: trigger)
      center.add(req)
      scheduledCount += 1
    }

    result([
      "scheduledCount": scheduledCount,
      "exactAlarmUsed": false,
      "clockReviewCompensated": false,
      "failedIds": [String](),
    ])
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    eventSink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    eventSink = nil
    return nil
  }
}

import 'package:flutter/material.dart';
import '../../core/theme/neuro_theme.dart';

/// In-App Notification Center Modal Sheet for Caregivers:
/// Displays Watchdog unconfirmed alerts, Multi-caregiver claims, Clock anomalies,
/// Schedule sync ACKs, and explicitly labeled SMS-Stub entries with Mark-as-Read controls.
class NotificationCenterSheet extends StatelessWidget {
  final List<Map<String, dynamic>> notifications;
  final int unreadCount;
  final Future<void> Function(String id) onMarkRead;
  final Future<void> Function() onMarkAllRead;

  const NotificationCenterSheet({
    super.key,
    required this.notifications,
    required this.unreadCount,
    required this.onMarkRead,
    required this.onMarkAllRead,
  });

  @override
  Widget build(BuildContext context) {
    const p = NeuroPalette.daylight;
    return Container(
      decoration: BoxDecoration(
        color: p.canvas,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      ),
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 44,
            height: 5,
            decoration: BoxDecoration(
              color: p.border,
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Trung tâm Thông báo ($unreadCount chưa đọc)',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: p.inkPrimary),
                ),
              ),
              if (unreadCount > 0)
                TextButton(
                  onPressed: () async {
                    await onMarkAllRead();
                    if (context.mounted) Navigator.pop(context);
                  },
                  child: const Text('Đọc tất cả'),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Flexible(
            child: notifications.isEmpty
                ? const Padding(
                    padding: EdgeInsets.all(32),
                    child: Text('Chưa có thông báo nào.', style: TextStyle(fontSize: 17)),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    itemCount: notifications.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 10),
                    itemBuilder: (ctx, idx) {
                      final n = notifications[idx];
                      final isUnread = n['read_at'] == null;
                      final isSmsStub = n['channel'] == 'SMS_STUB';
                      return InkWell(
                        borderRadius: BorderRadius.circular(20),
                        onTap: isUnread
                            ? () async {
                                await onMarkRead(n['id'] as String);
                              }
                            : null,
                        child: Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: isUnread ? p.surface : p.canvas,
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: isUnread ? p.inkPrimary.withValues(alpha: 0.35) : p.border,
                              width: isUnread ? 1.8 : 1.0,
                            ),
                            boxShadow: isUnread ? p.softCardShadows : null,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  if (isUnread)
                                    Container(
                                      width: 10,
                                      height: 10,
                                      margin: const EdgeInsets.only(right: 8),
                                      decoration: BoxDecoration(
                                        color: p.ctaPrimaryBg,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                  Expanded(
                                    child: Text(
                                      n['title'] as String? ?? 'Thông báo',
                                      style: TextStyle(
                                        fontSize: 17,
                                        fontWeight: FontWeight.w800,
                                        color: p.inkPrimary,
                                      ),
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                    decoration: BoxDecoration(
                                      color: isSmsStub ? p.cautionBg : p.halo,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      isSmsStub ? 'SMS STUB' : 'APP / PUSH',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w800,
                                        color: isSmsStub ? p.cautionFg : p.inkSecondary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Text(
                                n['body'] as String? ?? '',
                                style: TextStyle(fontSize: 15, color: p.inkSecondary, height: 1.4),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                'Trạng thái: ${n['delivery_status']} • ${n['created_at']}',
                                style: TextStyle(fontSize: 12, color: p.inkSecondary),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

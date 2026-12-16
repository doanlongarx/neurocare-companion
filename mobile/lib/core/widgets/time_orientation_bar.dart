import 'dart:async';
import 'package:flutter/material.dart';
import '../i18n/app_strings.dart';
import '../theme/neuro_theme.dart';

/// Visual Time Orientation Header for Alzheimer's / Dementia:
/// Always displays Day-Part icon (Sáng / Trưa / Chiều / Tối), Full Vietnamese Weekday/Date,
/// and Giant High-Contrast Clock, plus subtle 3-second hold Caregiver PIN Gate.
class TimeOrientationBar extends StatefulWidget {
  final NeuroPalette palette;
  final VoidCallback onLongPressCaregiverGate;

  const TimeOrientationBar({
    super.key,
    required this.palette,
    required this.onLongPressCaregiverGate,
  });

  @override
  State<TimeOrientationBar> createState() => _TimeOrientationBarState();
}

class _TimeOrientationBarState extends State<TimeOrientationBar> {
  late DateTime _now;
  Timer? _clockTimer;
  Timer? _gateTimer;

  @override
  void initState() {
    super.initState();
    _now = DateTime.now();
    _clockTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    _gateTimer?.cancel();
    super.dispose();
  }

  IconData _dayPartIcon(int hour) {
    if (hour >= 5 && hour < 11) return Icons.wb_sunny_rounded;
    if (hour >= 11 && hour < 14) return Icons.light_mode_rounded;
    if (hour >= 14 && hour < 18) return Icons.wb_twilight_rounded;
    return Icons.nights_stay_rounded;
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;
    final hh = _now.hour.toString().padLeft(2, '0');
    final mm = _now.minute.toString().padLeft(2, '0');
    final dateText =
        '${AppCopy.weekdayVi(_now.weekday)}, ${_now.day} tháng ${_now.month}';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(22, 20, 18, 20),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: p.border, width: 1.25),
        boxShadow: p.softCardShadows,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: p.halo,
                  shape: BoxShape.circle,
                ),
                child: Icon(_dayPartIcon(_now.hour), size: 28, color: p.inkPrimary),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  '${AppCopy.dayPartLabelVi(_now.hour)} • $dateText',
                  style: TextStyle(
                    fontSize: 21,
                    fontWeight: FontWeight.w800,
                    color: p.inkPrimary,
                  ),
                ),
              ),
              // Deliberate 3-second hold gate to open Local Caregiver PIN Mode
              Listener(
                onPointerDown: (_) {
                  _gateTimer?.cancel();
                  _gateTimer = Timer(const Duration(seconds: 3), () {
                    widget.onLongPressCaregiverGate();
                  });
                },
                onPointerUp: (_) => _gateTimer?.cancel(),
                onPointerCancel: (_) => _gateTimer?.cancel(),
                child: Tooltip(
                  message: 'Nhấn giữ 3 giây để mở Chế độ Người chăm sóc',
                  child: Container(
                    padding: const EdgeInsets.all(11),
                    decoration: BoxDecoration(
                      color: p.halo,
                      shape: BoxShape.circle,
                      border: Border.all(color: p.border),
                    ),
                    child: Icon(Icons.lock_outline, size: 22, color: p.inkSecondary),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            '$hh:$mm',
            style: TextStyle(
              fontSize: 66,
              fontWeight: FontWeight.w900,
              letterSpacing: -1.5,
              height: 1.02,
              color: p.inkPrimary,
            ),
          ),
        ],
      ),
    );
  }
}

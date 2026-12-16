import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../theme/neuro_theme.dart';

/// WCAG 2.2 AAA Motor-Accessible Confirmation Control supporting 3 clinical modes:
/// 1. SINGLE_TAP: Large 84dp single tap (Alzheimer / mild motor needs)
/// 2. HOLD: Press-and-hold with radial progress ring + gentle progressive haptic,
///    configurable 300ms..1500ms (Parkinson tremor filter — ignores accidental <300ms bounces)
/// 3. SWIPE: High-friction horizontal slider requiring >= 80% travel
class AdaptiveConfirmButton extends StatefulWidget {
  final String label;
  final String gestureType; // SINGLE_TAP | HOLD | SWIPE
  final int holdDurationMs;
  final bool hapticEnabled;
  final NeuroPalette palette;
  final VoidCallback onConfirmed;

  const AdaptiveConfirmButton({
    super.key,
    required this.label,
    required this.gestureType,
    required this.holdDurationMs,
    required this.hapticEnabled,
    required this.palette,
    required this.onConfirmed,
  });

  @override
  State<AdaptiveConfirmButton> createState() => _AdaptiveConfirmButtonState();
}

class _AdaptiveConfirmButtonState extends State<AdaptiveConfirmButton> {
  double _holdProgress = 0.0;
  Timer? _holdTimer;
  double _swipeRatio = 0.0;
  bool _triggered = false;

  @override
  void dispose() {
    _holdTimer?.cancel();
    super.dispose();
  }

  void _startHold() {
    if (_triggered) return;
    _holdTimer?.cancel();
    final totalMs = widget.holdDurationMs.clamp(300, 1500);
    const stepMs = 30;
    var elapsed = 0;
    if (widget.hapticEnabled) HapticFeedback.selectionClick();
    _holdTimer = Timer.periodic(const Duration(milliseconds: stepMs), (t) {
      elapsed += stepMs;
      final ratio = (elapsed / totalMs).clamp(0.0, 1.0);
      if (mounted) {
        setState(() => _holdProgress = ratio);
      }
      if (ratio >= 1.0) {
        t.cancel();
        _completeConfirmation();
      }
    });
  }

  void _cancelHold() {
    _holdTimer?.cancel();
    if (!_triggered && mounted) {
      setState(() => _holdProgress = 0.0);
    }
  }

  void _completeConfirmation() {
    if (_triggered) return;
    _triggered = true;
    if (widget.hapticEnabled) HapticFeedback.heavyImpact();
    widget.onConfirmed();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.palette;

    if (widget.gestureType == 'SINGLE_TAP') {
      return SizedBox(
        width: double.infinity,
        height: NeuroTypography.minPrimaryActionHeight,
        child: ElevatedButton.icon(
          onPressed: _completeConfirmation,
          style: ElevatedButton.styleFrom(
            backgroundColor: p.ctaPrimaryBg,
            foregroundColor: p.ctaPrimaryFg,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
          ),
          icon: const Icon(Icons.check_circle_outline, size: 36),
          label: Text(
            widget.label,
            style: const TextStyle(fontSize: 28, fontWeight: FontWeight.w800),
          ),
        ),
      );
    }

    if (widget.gestureType == 'SWIPE') {
      return LayoutBuilder(
        builder: (context, constraints) {
          final maxDrag = (constraints.maxWidth - 88).clamp(60.0, 600.0);
          return Container(
            height: NeuroTypography.minPrimaryActionHeight,
            decoration: BoxDecoration(
              color: p.surface,
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: p.ctaPrimaryBg, width: 3),
            ),
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                FractionallySizedBox(
                  widthFactor: _swipeRatio.clamp(0.0, 1.0),
                  child: Container(
                    decoration: BoxDecoration(
                      color: p.ctaPrimaryBg.withValues(alpha: 0.25),
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                ),
                Center(
                  child: Text(
                    'Vuốt sang phải: ${widget.label} →',
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: p.inkPrimary,
                    ),
                  ),
                ),
                Positioned(
                  left: 6 + (_swipeRatio * maxDrag),
                  child: GestureDetector(
                    onHorizontalDragUpdate: (details) {
                      if (_triggered) return;
                      setState(() {
                        _swipeRatio =
                            (_swipeRatio + details.delta.dx / maxDrag).clamp(0.0, 1.0);
                      });
                      if (_swipeRatio >= 0.80) {
                        _completeConfirmation();
                      }
                    },
                    onHorizontalDragEnd: (_) {
                      if (!_triggered && mounted) {
                        setState(() => _swipeRatio = 0.0);
                      }
                    },
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        color: p.ctaPrimaryBg,
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Icon(
                        Icons.arrow_forward_rounded,
                        size: 40,
                        color: p.ctaPrimaryFg,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      );
    }

    // Default: HOLD (Parkinson Tremor Filter with circular progress ring, 0.3s–1.5s)
    final secLabel = (widget.holdDurationMs / 1000.0).toStringAsFixed(1);
    return Listener(
      onPointerDown: (_) => _startHold(),
      onPointerUp: (_) => _cancelHold(),
      onPointerCancel: (_) => _cancelHold(),
      child: Container(
        width: double.infinity,
        height: 92,
        decoration: BoxDecoration(
          color: p.ctaPrimaryBg,
          borderRadius: BorderRadius.circular(22),
          boxShadow: p.softCardShadows,
        ),
        child: Stack(
          children: [
            FractionallySizedBox(
              widthFactor: _holdProgress,
              child: Container(
                decoration: BoxDecoration(
                  color: p.confirmedBorder.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(20),
                ),
              ),
            ),
            Center(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 44,
                    height: 44,
                    child: CircularProgressIndicator(
                      value: _holdProgress > 0 ? _holdProgress : 0.01,
                      strokeWidth: 6,
                      backgroundColor: p.ctaPrimaryFg.withValues(alpha: 0.25),
                      valueColor: AlwaysStoppedAnimation<Color>(p.ctaPrimaryFg),
                    ),
                  ),
                  const SizedBox(width: 18),
                  Flexible(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.label,
                          style: TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.w800,
                            color: p.ctaPrimaryFg,
                          ),
                        ),
                        Text(
                          'Nhấn giữ ${secLabel}s để xác nhận (lọc rung tay)',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: p.ctaPrimaryFg.withValues(alpha: 0.9),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

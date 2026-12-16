import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';
import '../theme/neuro_theme.dart';

/// Dedicated QR Scanner route that fixes TWO critical Android bugs:
/// 1. Double-pop root black screen: locks `_handled = true` synchronously, stops camera,
///    and pops strictly using this route's own context + `canPop()` guard.
/// 2. Silent black camera preview: explicitly requests `Permission.camera` first and
///    renders a clear Ceramic-Porcelain recovery card on permission denial or hardware error.
class QrScannerScreen extends StatefulWidget {
  final String title;

  const QrScannerScreen({super.key, this.title = 'Quét mã QR'});

  @override
  State<QrScannerScreen> createState() => _QrScannerScreenState();
}

class _QrScannerScreenState extends State<QrScannerScreen> {
  MobileScannerController? _controller;
  bool _checkingPermission = true;
  bool _cameraGranted = false;
  bool _handled = false;
  bool _torchOn = false;

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  Future<void> _initCamera() async {
    final status = await Permission.camera.request();
    if (!mounted) return;
    if (status.isGranted) {
      _controller = MobileScannerController(
        detectionSpeed: DetectionSpeed.noDuplicates,
        formats: const [BarcodeFormat.qrCode],
        facing: CameraFacing.back,
      );
      setState(() {
        _cameraGranted = true;
        _checkingPermission = false;
      });
    } else {
      setState(() {
        _cameraGranted = false;
        _checkingPermission = false;
      });
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  Future<void> _onBarcodeDetected(BarcodeCapture capture) async {
    if (_handled) return;
    final raw = capture.barcodes.firstOrNull?.rawValue?.trim();
    if (raw == null || raw.isEmpty) return;

    // Synchronous lock prevents 30-60fps camera frames from calling pop() a second time!
    _handled = true;
    HapticFeedback.mediumImpact();

    try {
      await _controller?.stop();
    } catch (_) {}

    if (mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop(raw);
    }
  }

  @override
  Widget build(BuildContext context) {
    const p = NeuroPalette.daylight;

    return Scaffold(
      backgroundColor: p.canvas,
      appBar: AppBar(
        title: Text(widget.title),
        actions: [
          if (_cameraGranted && _controller != null)
            IconButton(
              tooltip: 'Bật/tắt đèn flash',
              icon: Icon(_torchOn ? Icons.flash_on_rounded : Icons.flash_off_rounded),
              onPressed: () async {
                await _controller?.toggleTorch();
                if (mounted) setState(() => _torchOn = !_torchOn);
              },
            ),
        ],
      ),
      body: _checkingPermission
          ? const Center(child: CircularProgressIndicator())
          : !_cameraGranted
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Container(
                      padding: const EdgeInsets.all(22),
                      decoration: BoxDecoration(
                        color: p.surface,
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(color: p.border),
                        boxShadow: p.softCardShadows,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.no_photography_outlined, size: 54, color: p.softAlertFg),
                          const SizedBox(height: 14),
                          Text(
                            'Chưa cấp quyền Camera',
                            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: p.inkPrimary),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            'Cần quyền Camera để quét mã QR, hoặc bạn có thể quay lại nhập mã 8 ký tự.',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 16, color: p.inkSecondary),
                          ),
                          const SizedBox(height: 18),
                          ElevatedButton.icon(
                            onPressed: () async {
                              await openAppSettings();
                            },
                            icon: const Icon(Icons.settings),
                            label: const Text('Mở cài đặt Camera'),
                          ),
                          const SizedBox(height: 10),
                          OutlinedButton(
                            onPressed: () {
                              if (Navigator.of(context).canPop()) Navigator.of(context).pop();
                            },
                            child: const Text('Quay lại nhập mã 8 ký tự'),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              : Stack(
                  fit: StackFit.expand,
                  children: [
                    MobileScanner(
                      controller: _controller!,
                      onDetect: _onBarcodeDetected,
                      errorBuilder: (ctx, error, child) {
                        return Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.error_outline, size: 54, color: p.softAlertFg),
                                const SizedBox(height: 12),
                                Text(
                                  'Không mở được Camera (${error.errorCode.name})',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: p.inkPrimary),
                                ),
                                const SizedBox(height: 14),
                                OutlinedButton(
                                  onPressed: () {
                                    if (Navigator.of(context).canPop()) Navigator.of(context).pop();
                                  },
                                  child: const Text('Quay lại nhập mã 8 ký tự'),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                    // Clear viewfinder square + short instruction
                    IgnorePointer(
                      child: Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 260,
                              height: 260,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(24),
                                border: Border.all(color: Colors.white, width: 4),
                              ),
                            ),
                            const SizedBox(height: 18),
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.7),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: const Text(
                                'Đưa mã QR vào giữa khung',
                                style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }
}

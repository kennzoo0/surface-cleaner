import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:camera/camera.dart';
import 'package:image/image.dart' as img;
import 'yolo_detector.dart';
import 'package:url_launcher/url_launcher.dart';
import 'sensor_service.dart';

class CameraPage extends StatefulWidget {
  const CameraPage({super.key});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> {
  CameraController? _controller;
  List<CameraDescription>? cameras;
  bool isCameraInitialized = false;
  int selectedCameraIndex = 0;

final SensorService sensorService = SensorService();

  final YoloDetector _detector = YoloDetector();
  List<DetectionResult> _detections = [];
  bool _isDetecting = false;
  bool _modelLoaded = false;
  bool _detectionRunning = false;
  String _statusMessage = 'Loading model...';

  static const List<Color> _boxColors = [
    Colors.red, Colors.green, Colors.blue, Colors.orange,
    Colors.purple, Colors.cyan, Colors.yellow, Colors.pink,
  ];

  @override
void initState() {
  super.initState();
  _loadModel();
  _initCamera();

  sensorService.start(); // 👈 START sensors

  sensorService.sensorStream.listen((data) {
    print(data); // 👈 just prints values for now
  });
}

  Future<void> _loadModel() async {
    try {
      await _detector.loadModel();
      if (mounted) {
        setState(() {
          _modelLoaded = true;
          _statusMessage = 'Model ready — press Start Detection';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _statusMessage = 'Model load failed: $e');
      }
    }
  }

  Future<void> _initCamera() async {
    cameras = await availableCameras();
    if (cameras == null || cameras!.isEmpty) return;
    await _initCameraAtIndex(selectedCameraIndex);
  }

  Future<void> _initCameraAtIndex(int index) async {
    if (index >= cameras!.length) return;
    if (_detectionRunning) await _stopDetection();
    await _controller?.dispose();

    _controller = CameraController(
      cameras![index],
      ResolutionPreset.medium,
      enableAudio: false,
      // Do NOT force jpeg — let Android use its native format (YUV420)
    );

    try {
      await _controller!.initialize();
      if (!mounted) return;
      setState(() {
        isCameraInitialized = true;
        selectedCameraIndex = index;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Camera error: $e')),
        );
      }
    }
  }

  Future<void> _startDetection() async {
    if (!_modelLoaded || _controller == null) return;
    setState(() {
      _detectionRunning = true;
      _statusMessage = 'Detection running...';
    });
    await _controller!.startImageStream(_onFrame);
  }

  Future<void> _stopDetection() async {
    try {
      await _controller?.stopImageStream();
    } catch (_) {}
    if (mounted) {
      setState(() {
        _detectionRunning = false;
        _detections = [];
        _statusMessage = 'Detection stopped';
      });
    }
  }

  Future<void> _openESP() async {
  final Uri url = Uri.parse("http://www.youtube.com"); // change if needed

  if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
    throw 'Could not launch ESP';
  }
}

  void _onFrame(CameraImage cameraImage) async {
    if (_isDetecting || !_modelLoaded || !_detectionRunning) return;
    _isDetecting = true;

    try {
      // Convert CameraImage to JPEG bytes regardless of format
      final jpegBytes = await _convertToJpeg(cameraImage);
      if (jpegBytes == null) {
        _isDetecting = false;
        return;
      }

      final results = await _detector.detect(jpegBytes);
      if (mounted) setState(() => _detections = results);
    } catch (e) {
      print('[CameraPage] Frame error: $e');
    } finally {
      _isDetecting = false;
    }
  }

  /// Converts any CameraImage format (YUV420, BGRA, JPEG) to JPEG bytes.
  Future<Uint8List?> _convertToJpeg(CameraImage image) async {
    try {
      final format = image.format.group;

      if (format == ImageFormatGroup.jpeg) {
        return image.planes[0].bytes;
      }

      if (format == ImageFormatGroup.yuv420) {
        // Run conversion in isolate to avoid blocking UI thread
        return await Isolate.run(() => _yuv420ToJpeg(image));
      }

      if (format == ImageFormatGroup.bgra8888) {
        return await Isolate.run(() => _bgraToJpeg(image));
      }

      if (format == ImageFormatGroup.nv21) {
        return await Isolate.run(() => _nv21ToJpeg(image));
      }

      print('[CameraPage] Unknown format: $format');
      return null;
    } catch (e) {
      print('[CameraPage] Convert error: $e');
      return null;
    }
  }

  @override
  void dispose() {
    _controller?.stopImageStream();
    _controller?.dispose();
    _detector.dispose();
    super.dispose();
  }

  Color _colorForLabel(String label) =>
      _boxColors[label.hashCode.abs() % _boxColors.length];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('Surface Cleaner'),
        backgroundColor: Colors.blue.shade800,
        actions: [
          if (cameras != null && cameras!.length > 1)
            PopupMenuButton<int>(
              icon: const Icon(Icons.cameraswitch, color: Colors.white),
              onSelected: _initCameraAtIndex,
              itemBuilder: (_) => List.generate(
                cameras!.length,
                (i) => PopupMenuItem(
                  value: i,
                  child: Text(
                    cameras![i].lensDirection == CameraLensDirection.back
                        ? 'Back Camera ($i)'
                        : 'Front Camera ($i)',
                    style: TextStyle(
                      fontWeight: selectedCameraIndex == i
                          ? FontWeight.bold
                          : FontWeight.normal,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      body: isCameraInitialized
          ? Stack(
              fit: StackFit.expand,
              children: [
                CameraPreview(_controller!),
                if (_detectionRunning)
                  CustomPaint(
                    painter: DetectionPainter(
                      detections: _detections,
                      colorForLabel: _colorForLabel,
                    ),
                  ),
                // Status bar
                Positioned(
                  top: 12,
                  left: 12,
                  right: 12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          _modelLoaded
                              ? (_detectionRunning
                                  ? Icons.radar
                                  : Icons.check_circle)
                              : Icons.hourglass_bottom,
                          color: _detectionRunning
                              ? Colors.greenAccent
                              : (_modelLoaded
                                  ? Colors.green
                                  : Colors.orange),
                          size: 16,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _detectionRunning
                                ? 'Detecting: ${_detections.length} object(s)'
                                : _statusMessage,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                // Bottom controls
Positioned(
  bottom: 36,
  left: 0,
  right: 0,
  child: Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (_detectionRunning && _detections.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(bottom: 16),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: _detections.take(5).map((r) {
                return Container(
                  margin: const EdgeInsets.only(right: 8),
                  padding: const EdgeInsets.symmetric(
                      horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: _colorForLabel(r.label)
                        .withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    '${r.label} ${(r.confidence * 100).toStringAsFixed(0)}%',
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600),
                  ),
                );
              }).toList(),
            ),
          ),
        ),

      // ✅ START / STOP BUTTON
      GestureDetector(
        onTap: _modelLoaded
            ? (_detectionRunning
                ? _stopDetection
                : _startDetection)
            : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          width: 180,
          height: 56,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(28),
            color: !_modelLoaded
                ? Colors.grey.shade700
                : (_detectionRunning
                    ? Colors.red.shade600
                    : Colors.green.shade600),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.4),
                blurRadius: 10,
                spreadRadius: 2,
              )
            ],
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                _detectionRunning
                    ? Icons.stop_rounded
                    : Icons.play_arrow_rounded,
                color: Colors.white,
                size: 28,
              ),
              const SizedBox(width: 8),
              Text(
                !_modelLoaded
                    ? 'Loading...'
                    : (_detectionRunning ? 'Stop' : 'Start Detection'),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      ),

      const SizedBox(height: 16),

      // ✅ 🔥 NEW ESP BUTTON
      GestureDetector(
        onTap: _openESP,
        child: Container(
          width: 180,
          height: 50,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(25),
            color: Colors.blue.shade700,
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.4),
                blurRadius: 10,
                spreadRadius: 2,
              )
            ],
          ),
          child: const Center(
            child: Text(
              "Go to ESP",
              style: TextStyle(
                color: Colors.white,
                fontSize: 16,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ),
      ),
    ],
  ),
),
            
              ],
            )
          : Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const CircularProgressIndicator(color: Colors.white),
                  const SizedBox(height: 16),
                  Text(
                    _statusMessage,
                    style: const TextStyle(color: Colors.white70),
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
    );
  }
}

// ─── Format converters (run in isolate) ──────────────────────────────────────

Uint8List? _yuv420ToJpeg(CameraImage image) {
  final int width = image.width;
  final int height = image.height;

  final yPlane = image.planes[0];
  final uPlane = image.planes[1];
  final vPlane = image.planes[2];

  final yBytes = yPlane.bytes;
  final uBytes = uPlane.bytes;
  final vBytes = vPlane.bytes;

  final int uvRowStride = uPlane.bytesPerRow;
  final int uvPixelStride = uPlane.bytesPerPixel ?? 2;

  final rgbImage = img.Image(width: width, height: height);

  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      final int yIndex = y * yPlane.bytesPerRow + x;
      final int uvIndex =
          (y ~/ 2) * uvRowStride + (x ~/ 2) * uvPixelStride;

      final int yVal = yBytes[yIndex];
      final int uVal = uBytes[uvIndex];
      final int vVal = vBytes[uvIndex];

      final int r = (yVal + 1.402 * (vVal - 128)).clamp(0, 255).toInt();
      final int g = (yVal - 0.344136 * (uVal - 128) - 0.714136 * (vVal - 128))
          .clamp(0, 255)
          .toInt();
      final int b = (yVal + 1.772 * (uVal - 128)).clamp(0, 255).toInt();

      rgbImage.setPixelRgb(x, y, r, g, b);
    }
  }

  return Uint8List.fromList(img.encodeJpg(rgbImage, quality: 85));
}

Uint8List? _bgraToJpeg(CameraImage image) {
  final bytes = image.planes[0].bytes;
  final width = image.width;
  final height = image.height;
  final rgbImage = img.Image(width: width, height: height);

  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      final int idx = (y * width + x) * 4;
      final int b = bytes[idx];
      final int g = bytes[idx + 1];
      final int r = bytes[idx + 2];
      rgbImage.setPixelRgb(x, y, r, g, b);
    }
  }

  return Uint8List.fromList(img.encodeJpg(rgbImage, quality: 85));
}

Uint8List? _nv21ToJpeg(CameraImage image) {
  final int width = image.width;
  final int height = image.height;
  final yuvBytes = image.planes[0].bytes;
  final rgbImage = img.Image(width: width, height: height);

  for (int y = 0; y < height; y++) {
    for (int x = 0; x < width; x++) {
      final int yVal = yuvBytes[y * width + x];
      final int uvOffset = width * height + (y ~/ 2) * width + (x & ~1);
      final int vVal = yuvBytes[uvOffset];
      final int uVal = yuvBytes[uvOffset + 1];

      final int r = (yVal + 1.402 * (vVal - 128)).clamp(0, 255).toInt();
      final int g = (yVal - 0.344136 * (uVal - 128) - 0.714136 * (vVal - 128))
          .clamp(0, 255)
          .toInt();
      final int b = (yVal + 1.772 * (uVal - 128)).clamp(0, 255).toInt();

      rgbImage.setPixelRgb(x, y, r, g, b);
    }
  }

  return Uint8List.fromList(img.encodeJpg(rgbImage, quality: 85));
}

// ─── Painter ─────────────────────────────────────────────────────────────────

class DetectionPainter extends CustomPainter {
  final List<DetectionResult> detections;
  final Color Function(String) colorForLabel;

  DetectionPainter({required this.detections, required this.colorForLabel});

  @override
  void paint(Canvas canvas, Size size) {
    for (final det in detections) {
      final color = colorForLabel(det.label);
      final boxPaint = Paint()
        ..color = color.withValues(alpha: 0.9)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5;

      final rect = ui.Rect.fromLTRB(
        det.boundingBox.left * size.width,
        det.boundingBox.top * size.height,
        det.boundingBox.right * size.width,
        det.boundingBox.bottom * size.height,
      );

      canvas.drawRect(rect, boxPaint);

      final label =
          '${det.label} ${(det.confidence * 100).toStringAsFixed(0)}%';
      final tp = TextPainter(
        text: TextSpan(
          text: ' $label ',
          style: TextStyle(
            color: Colors.white,
            fontSize: 12,
            fontWeight: FontWeight.w600,
            background: Paint()..color = color.withValues(alpha: 0.85),
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();

      tp.paint(canvas, Offset(rect.left, rect.top - tp.height - 2));
    }
  }

  @override
  bool shouldRepaint(DetectionPainter old) => old.detections != detections;
}
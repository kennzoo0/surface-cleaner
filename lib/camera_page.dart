import 'dart:async';
import 'dart:isolate';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:camera/camera.dart';
import 'package:image/image.dart' as img;
import 'package:url_launcher/url_launcher.dart';
import 'package:uvccamera/uvccamera.dart';

import 'yolo_detector.dart';
import 'sensor_service.dart';

class CameraPage extends StatefulWidget {
  const CameraPage({super.key});

  @override
  State<CameraPage> createState() => _CameraPageState();
}

class _CameraPageState extends State<CameraPage> {
  static const MethodChannel platform = MethodChannel('camera_channel');

  CameraController? _controller;
  List<CameraDescription>? cameras;
  bool isCameraInitialized = false;
  int selectedCameraIndex = 0;
  bool _isUsbCamera = false;

  final SensorService sensorService = SensorService();

  final YoloDetector _detector = YoloDetector();
  List<DetectionResult> _detections = [];
  bool _isDetecting = false;
  bool _modelLoaded = false;
  bool _detectionRunning = false;
  String _statusMessage = 'Loading model...';
  bool _usbFrameStreamActive = false;
  bool _isUvcCamera = false;
  Uint8List? _latestUsbFrame;
  UvcCameraController? _uvcController;
  Future<void>? _uvcInitializeFuture;
  StreamSubscription<UvcCameraDeviceEvent>? _uvcDeviceSubscription;
  StreamSubscription<UvcCameraErrorEvent>? _uvcErrorSubscription;
  StreamSubscription<UvcCameraStatusEvent>? _uvcStatusSubscription;

  static const List<Color> _boxColors = [
    Colors.red,
    Colors.green,
    Colors.blue,
    Colors.orange,
    Colors.purple,
    Colors.cyan,
    Colors.yellow,
    Colors.pink,
  ];

  @override
  void initState() {
    super.initState();
    testKotlin();
    _checkUsbDevices();
    _loadModel();
    _initCamera();
    sensorService.start();
  }

  @override
  void dispose() {
    _stopUsbFrameStream();
    _disposeUvcCamera();
    _controller?.stopImageStream();
    _controller?.dispose();
    _detector.dispose();
    sensorService.dispose();
    super.dispose();
  }

  Future<void> testKotlin() async {
    try {
      final String result = await platform.invokeMethod('startCamera');
      debugPrint('[Bridge] Kotlin says: $result');
    } on PlatformException catch (e) {
      debugPrint('[Bridge] PlatformException: ${e.message}');
    } catch (e) {
      debugPrint('[Bridge] Error: $e');
    }
  }

  Future<void> _checkUsbDevices() async {
    try {
      final info = await platform.invokeMethod<String>('getUsbDeviceInfo');
      debugPrint('[USB] $info');
    } on PlatformException catch (e) {
      debugPrint('[USB] Error: ${e.message}');
    }
  }

  Future<bool> _startUvcCamera() async {
    var foundUvcDevice = false;
    try {
      final supported = await UvcCamera.isSupported();
      if (!supported) {
        return false;
      }

      final devices = await UvcCamera.getDevices();
      if (devices.isEmpty) {
        return false;
      }
      foundUvcDevice = true;

      final device = devices.values.first;
      if (_detectionRunning) await _stopDetection();
      if (_controller?.value.isStreamingImages == true) {
        await _controller?.stopImageStream();
      }
      await _stopUsbFrameStream();
      await _controller?.dispose();
      _controller = null;
      await _disposeUvcCamera();

      if (mounted) {
        setState(() {
          _isUsbCamera = true;
          _isUvcCamera = true;
          isCameraInitialized = true;
          _latestUsbFrame = null;
          _detections = [];
          _statusMessage = 'Requesting USB webcam permission...';
        });
      }

      final hasPermission = await UvcCamera.requestDevicePermission(device);
      if (!hasPermission) {
        if (mounted) {
          setState(() {
            _isUvcCamera = false;
            isCameraInitialized = false;
            _statusMessage = 'USB webcam permission denied';
          });
        }
        return true;
      }

      final controller = UvcCameraController(
        device: device,
        resolutionPreset: UvcCameraResolutionPreset.medium,
      );
      _uvcController = controller;
      _uvcInitializeFuture = controller.initialize().then((_) {
        _subscribeToUvcEvents(controller, device);
        if (mounted) {
          setState(() {
            _statusMessage = 'USB webcam stream active';
          });
        }
      });

      if (mounted) {
        setState(() {
          _statusMessage = 'Starting USB webcam stream...';
        });
      }

      await _uvcInitializeFuture;
      return true;
    } catch (e) {
      debugPrint('[UVC] Start error: $e');
      await _disposeUvcCamera();
      if (mounted) {
        setState(() {
          _isUvcCamera = false;
          isCameraInitialized = false;
          _statusMessage = 'USB webcam error: $e';
        });
      }
      return foundUvcDevice;
    }
  }

  void _subscribeToUvcEvents(
    UvcCameraController controller,
    UvcCameraDevice device,
  ) {
    _uvcDeviceSubscription?.cancel();
    _uvcErrorSubscription?.cancel();
    _uvcStatusSubscription?.cancel();

    _uvcDeviceSubscription = UvcCamera.deviceEventStream.listen((event) {
      if (event.device.name != device.name) return;
      if (event.type == UvcCameraDeviceEventType.detached ||
          event.type == UvcCameraDeviceEventType.disconnected) {
        _disposeUvcCamera();
        if (mounted) {
          setState(() {
            _isUsbCamera = false;
            isCameraInitialized = false;
            _statusMessage = 'USB webcam disconnected';
          });
        }
      }
    });

    _uvcErrorSubscription = controller.cameraErrorEvents.listen((event) {
      final reason = event.error.reason ?? event.error.type.name;
      debugPrint('[UVC] Camera error: $reason');
      if (mounted) {
        setState(() => _statusMessage = 'USB webcam error: $reason');
      }
    });

    _uvcStatusSubscription = controller.cameraStatusEvents.listen((event) {
      debugPrint('[UVC] Status: ${event.payload}');
    });
  }

  Future<void> _disposeUvcCamera() async {
    await _uvcDeviceSubscription?.cancel();
    await _uvcErrorSubscription?.cancel();
    await _uvcStatusSubscription?.cancel();
    _uvcDeviceSubscription = null;
    _uvcErrorSubscription = null;
    _uvcStatusSubscription = null;
    _uvcInitializeFuture = null;

    final controller = _uvcController;
    _uvcController = null;
    _isUvcCamera = false;

    try {
      await controller?.dispose();
    } catch (e) {
      debugPrint('[UVC] Dispose error: $e');
    }
  }

  Future<void> _startUsbCamera() async {
    try {
      final refreshedCameras = await availableCameras();
      cameras = refreshedCameras;
      final externalIndex = refreshedCameras.indexWhere(
        (camera) => camera.lensDirection == CameraLensDirection.external,
      );

      if (externalIndex != -1) {
        await _initCameraAtIndex(externalIndex);
        if (mounted) {
          setState(() {
            _statusMessage = 'USB webcam ready - press Start Detection';
          });
        }
        return;
      }

      final uvcStarted = await _startUvcCamera();
      if (uvcStarted) return;

      final info = await platform.invokeMethod<String>('getUsbDeviceInfo');
      debugPrint('[USB] $info');

      if (info == 'No USB devices connected') {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
                content: Text('No USB webcam found. Connect via OTG.')),
          );
        }
      } else {
        final ok = await platform.invokeMethod<bool>('startUsbCamera');
        if (ok == true && mounted) {
          if (_detectionRunning) await _stopDetection();
          if (_controller?.value.isStreamingImages == true) {
            await _controller?.stopImageStream();
          }
          await _controller?.dispose();
          setState(() {
            _isUsbCamera = true;
            _isUvcCamera = false;
            isCameraInitialized = true;
            _latestUsbFrame = null;
            _statusMessage = 'USB webcam connected - waiting for frames';
          });
          _startUsbFrameStream();
        } else if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
                content: Text(
                    'USB webcam could not be started. Check Android logs for details.')),
          );
        }
      }
    } on PlatformException catch (e) {
      debugPrint('[USB] Error: ${e.message}');
      if (mounted) {
        setState(() => _statusMessage = 'USB camera error: ${e.message}');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('USB camera error: ${e.message}')),
        );
      }
    }
  }

  void _startUsbFrameStream() {
    if (_usbFrameStreamActive) return;
    _usbFrameStreamActive = true;

    Future.doWhile(() async {
      if (!_usbFrameStreamActive || !_isUsbCamera) return false;

      try {
        final frameBytes =
            await platform.invokeMethod<Uint8List>('getUsbFrame');
        if (frameBytes != null && frameBytes.isNotEmpty) {
          if (mounted) {
            setState(() {
              _latestUsbFrame = frameBytes;
              if (!_detectionRunning) {
                _statusMessage = 'USB stream active';
              }
            });
          }
        }

        if (frameBytes != null &&
            frameBytes.isNotEmpty &&
            _detectionRunning &&
            !_isDetecting &&
            _modelLoaded) {
          _isDetecting = true;
          try {
            final results = await _detector.detect(frameBytes);
            if (mounted) setState(() => _detections = results);
          } catch (e) {
            debugPrint('[USB Frame] Detection error: $e');
          } finally {
            _isDetecting = false;
          }
        }
        await Future.delayed(const Duration(milliseconds: 33)); // ~30 FPS
      } catch (e) {
        debugPrint('[USB Frame] Error: $e');
        await Future.delayed(const Duration(milliseconds: 100));
      }

      return _usbFrameStreamActive && _isUsbCamera;
    });
  }

  Future<void> _stopUsbFrameStream() async {
    _usbFrameStreamActive = false;
    if (mounted) {
      setState(() => _latestUsbFrame = null);
    }
    if (_isUvcCamera) return;
    try {
      await platform.invokeMethod('stopUsbCamera');
    } catch (e) {
      debugPrint('[USB] Stop error: $e');
    }
  }

  Future<void> _startUsbDetection() async {
    if (!_modelLoaded) return;
    setState(() {
      _detectionRunning = true;
      _statusMessage = 'Detection running on USB...';
    });
    if (_isUvcCamera) {
      _startUvcDetectionLoop();
    }
  }

  void _startUvcDetectionLoop() {
    Future.doWhile(() async {
      if (!_detectionRunning || !_isUvcCamera || _uvcController == null) {
        return false;
      }

      if (!_isDetecting && _modelLoaded) {
        _isDetecting = true;
        try {
          final picture = await _uvcController!.takePicture();
          final bytes = await picture.readAsBytes();
          final results = await _detector.detect(bytes);
          if (mounted) setState(() => _detections = results);
        } catch (e) {
          debugPrint('[UVC] Detection frame error: $e');
        } finally {
          _isDetecting = false;
        }
      }

      await Future.delayed(const Duration(milliseconds: 600));
      return _detectionRunning && _isUvcCamera;
    });
  }

  Future<void> _stopUsbDetection() async {
    if (mounted) {
      setState(() {
        _detectionRunning = false;
        _detections = [];
        _statusMessage = 'Detection stopped';
      });
    }
  }

  Future<String?> sendEspCommand(String command,
      {Map<String, dynamic>? args}) async {
    try {
      final result = await platform.invokeMethod<String>('sendEspCommand', {
        'command': command,
        ...?args,
      });
      debugPrint('[Bridge] ESP response: $result');
      return result;
    } on PlatformException catch (e) {
      debugPrint('[Bridge] sendEspCommand error: ${e.message}');
      return null;
    }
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
    if (cameras == null || index >= cameras!.length) return;
    if (_detectionRunning) await _stopDetection();
    await _stopUsbFrameStream();
    await _disposeUvcCamera();
    await _controller?.dispose();

    _controller = CameraController(
      cameras![index],
      ResolutionPreset.medium,
      enableAudio: false,
    );

    try {
      await _controller!.initialize();
      if (!mounted) return;
      setState(() {
        isCameraInitialized = true;
        selectedCameraIndex = index;
        _isUsbCamera = false;
        _isUvcCamera = false;
        _statusMessage = 'Model ready — press Start Detection';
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
      if (_isUsbCamera) {
        await _stopUsbDetection();
      } else {
        if (_controller?.value.isStreamingImages == true) {
          await _controller?.stopImageStream();
        }
      }
    } catch (_) {}
    if (mounted) {
      setState(() {
        _detectionRunning = false;
        _detections = [];
        _statusMessage =
            _isUsbCamera ? 'USB Detection stopped' : 'Detection stopped';
      });
    }
  }

  void _onFrame(CameraImage cameraImage) async {
    if (_isDetecting || !_modelLoaded || !_detectionRunning) return;
    _isDetecting = true;
    try {
      final jpegBytes = await _convertToJpeg(cameraImage);
      if (jpegBytes == null) {
        _isDetecting = false;
        return;
      }
      final results = await _detector.detect(jpegBytes);
      if (mounted) setState(() => _detections = results);
    } catch (e) {
      debugPrint('[CameraPage] Frame error: $e');
    } finally {
      _isDetecting = false;
    }
  }

  Future<Uint8List?> _convertToJpeg(CameraImage image) async {
    try {
      final format = image.format.group;
      if (format == ImageFormatGroup.jpeg) {
        return image.planes[0].bytes;
      }
      if (format == ImageFormatGroup.yuv420) {
        return await Isolate.run(() => _yuv420ToJpeg(image));
      }
      if (format == ImageFormatGroup.bgra8888) {
        return await Isolate.run(() => _bgraToJpeg(image));
      }
      if (format == ImageFormatGroup.nv21) {
        return await Isolate.run(() => _nv21ToJpeg(image));
      }
      return null;
    } catch (e) {
      debugPrint('[CameraPage] Convert error: $e');
      return null;
    }
  }

  Future<void> _openESP() async {
    final response = await sendEspCommand('open_esp');
    if (response == null) {
      final Uri url = Uri.parse('http://192.168.4.1');
      if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not reach ESP')),
          );
        }
      }
    }
  }

  Color _colorForLabel(String label) =>
      _boxColors[label.hashCode.abs() % _boxColors.length];

  String _labelForCamera(CameraDescription camera, int index) {
    switch (camera.lensDirection) {
      case CameraLensDirection.back:
        return 'Back Camera ($index)';
      case CameraLensDirection.front:
        return 'Front Camera ($index)';
      case CameraLensDirection.external:
        return 'USB Webcam ($index)';
    }
  }

  Widget _buildUsbPreview() {
    final controller = _uvcController;
    if (_isUvcCamera && controller != null) {
      return FutureBuilder<void>(
        future: _uvcInitializeFuture,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.done &&
              controller.value.isInitialized) {
            return Center(
              child: UvcCameraPreview(controller),
            );
          }

          if (snapshot.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  'USB webcam error: ${snapshot.error}',
                  style: const TextStyle(color: Colors.white70),
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }

          return const Center(
            child: CircularProgressIndicator(color: Colors.white),
          );
        },
      );
    }

    return Center(
      child: _latestUsbFrame != null
          ? Image.memory(
              _latestUsbFrame!,
              gaplessPlayback: true,
              fit: BoxFit.cover,
              width: double.infinity,
              height: double.infinity,
            )
          : const CircularProgressIndicator(color: Colors.white),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('Surface Cleaner'),
        backgroundColor: Colors.blue.shade800,
        actions: [
          if (cameras != null)
            PopupMenuButton<int>(
              icon: const Icon(Icons.cameraswitch, color: Colors.white),
              onSelected: (index) {
                if (index == 99) {
                  _startUsbCamera();
                } else {
                  _initCameraAtIndex(index);
                }
              },
              itemBuilder: (_) => [
                ...List.generate(
                  cameras!.length,
                  (i) => PopupMenuItem(
                    value: i,
                    child: Text(
                      _labelForCamera(cameras![i], i),
                      style: TextStyle(
                        fontWeight: selectedCameraIndex == i && !_isUsbCamera
                            ? FontWeight.bold
                            : FontWeight.normal,
                      ),
                    ),
                  ),
                ),
                PopupMenuItem(
                  value: 99,
                  child: Text(
                    'USB Webcam (OTG)',
                    style: TextStyle(
                      fontWeight:
                          _isUsbCamera ? FontWeight.bold : FontWeight.normal,
                    ),
                  ),
                ),
              ],
            ),
        ],
      ),
      body: _isUsbCamera
          ? isCameraInitialized || _detectionRunning
              ? Stack(
                  fit: StackFit.expand,
                  children: [
                    // USB Camera Feed
                    Container(
                      color: Colors.black,
                      child: _buildUsbPreview(),
                    ),
                    // Detection Overlay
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
                    // Controls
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
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 12),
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
                          GestureDetector(
                            onTap: _modelLoaded
                                ? (_detectionRunning
                                    ? _stopUsbDetection
                                    : _startUsbDetection)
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
                                      color:
                                          Colors.black.withValues(alpha: 0.4),
                                      blurRadius: 10,
                                      spreadRadius: 2)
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
                                      size: 28),
                                  const SizedBox(width: 8),
                                  Text(
                                    !_modelLoaded
                                        ? 'Loading...'
                                        : (_detectionRunning
                                            ? 'Stop'
                                            : 'Start Detection'),
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          GestureDetector(
                            onTap: () async {
                              await _stopUsbFrameStream();
                              await _disposeUvcCamera();
                              if (mounted) {
                                setState(() => _isUsbCamera = false);
                              }
                              await _initCameraAtIndex(selectedCameraIndex);
                            },
                            child: Container(
                              width: 180,
                              height: 50,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(25),
                                color: Colors.blue.shade700,
                                boxShadow: [
                                  BoxShadow(
                                      color:
                                          Colors.black.withValues(alpha: 0.4),
                                      blurRadius: 10,
                                      spreadRadius: 2)
                                ],
                              ),
                              child: const Center(
                                child: Text('Back to Phone Camera',
                                    style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 14,
                                        fontWeight: FontWeight.bold)),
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
                      const Icon(Icons.usb, color: Colors.white, size: 60),
                      const SizedBox(height: 16),
                      Text(
                        _statusMessage,
                        style: const TextStyle(color: Colors.white70),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 24),
                      ElevatedButton.icon(
                        onPressed: () async {
                          await _stopUsbFrameStream();
                          await _disposeUvcCamera();
                          if (mounted) {
                            setState(() => _isUsbCamera = false);
                          }
                          await _initCameraAtIndex(selectedCameraIndex);
                        },
                        icon: const Icon(Icons.camera_alt),
                        label: const Text('Switch to phone camera'),
                      ),
                    ],
                  ),
                )
          : isCameraInitialized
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
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 12),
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
                                      color:
                                          Colors.black.withValues(alpha: 0.4),
                                      blurRadius: 10,
                                      spreadRadius: 2)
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
                                      size: 28),
                                  const SizedBox(width: 8),
                                  Text(
                                    !_modelLoaded
                                        ? 'Loading...'
                                        : (_detectionRunning
                                            ? 'Stop'
                                            : 'Start Detection'),
                                    style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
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
                                      color:
                                          Colors.black.withValues(alpha: 0.4),
                                      blurRadius: 10,
                                      spreadRadius: 2)
                                ],
                              ),
                              child: const Center(
                                child: Text('Go to ESP',
                                    style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold)),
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
                      Text(_statusMessage,
                          style: const TextStyle(color: Colors.white70),
                          textAlign: TextAlign.center),
                    ],
                  ),
                ),
    );
  }
}

// ─── Format converters ────────────────────────────────────────────────────────

Uint8List? _yuv420ToJpeg(CameraImage image) {
  final yPlane = image.planes[0];
  final uPlane = image.planes[1];
  final vPlane = image.planes[2];
  final yBytes = yPlane.bytes;
  final uBytes = uPlane.bytes;
  final vBytes = vPlane.bytes;
  final int uvRowStride = uPlane.bytesPerRow;
  final int uvPixelStride = uPlane.bytesPerPixel ?? 2;
  final rgbImage = img.Image(width: image.width, height: image.height);
  for (int y = 0; y < image.height; y++) {
    for (int x = 0; x < image.width; x++) {
      final int yIndex = y * yPlane.bytesPerRow + x;
      final int uvIndex = (y ~/ 2) * uvRowStride + (x ~/ 2) * uvPixelStride;
      final int yVal = yBytes[yIndex];
      final int uVal = uBytes[uvIndex];
      final int vVal = vBytes[uvIndex];
      rgbImage.setPixelRgb(
          x,
          y,
          (yVal + 1.402 * (vVal - 128)).clamp(0, 255).toInt(),
          (yVal - 0.344136 * (uVal - 128) - 0.714136 * (vVal - 128))
              .clamp(0, 255)
              .toInt(),
          (yVal + 1.772 * (uVal - 128)).clamp(0, 255).toInt());
    }
  }
  return Uint8List.fromList(img.encodeJpg(rgbImage, quality: 85));
}

Uint8List? _bgraToJpeg(CameraImage image) {
  final bytes = image.planes[0].bytes;
  final rgbImage = img.Image(width: image.width, height: image.height);
  for (int y = 0; y < image.height; y++) {
    for (int x = 0; x < image.width; x++) {
      final int idx = (y * image.width + x) * 4;
      rgbImage.setPixelRgb(x, y, bytes[idx + 2], bytes[idx + 1], bytes[idx]);
    }
  }
  return Uint8List.fromList(img.encodeJpg(rgbImage, quality: 85));
}

Uint8List? _nv21ToJpeg(CameraImage image) {
  final yuvBytes = image.planes[0].bytes;
  final rgbImage = img.Image(width: image.width, height: image.height);
  for (int y = 0; y < image.height; y++) {
    for (int x = 0; x < image.width; x++) {
      final int yVal = yuvBytes[y * image.width + x];
      final int uvOffset =
          image.width * image.height + (y ~/ 2) * image.width + (x & ~1);
      final int vVal = yuvBytes[uvOffset];
      final int uVal = yuvBytes[uvOffset + 1];
      rgbImage.setPixelRgb(
          x,
          y,
          (yVal + 1.402 * (vVal - 128)).clamp(0, 255).toInt(),
          (yVal - 0.344136 * (uVal - 128) - 0.714136 * (vVal - 128))
              .clamp(0, 255)
              .toInt(),
          (yVal + 1.772 * (uVal - 128)).clamp(0, 255).toInt());
    }
  }
  return Uint8List.fromList(img.encodeJpg(rgbImage, quality: 85));
}

// ─── Painter ──────────────────────────────────────────────────────────────────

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
          det.boundingBox.bottom * size.height);
      canvas.drawRect(rect, boxPaint);
      final tp = TextPainter(
        text: TextSpan(
          text: ' ${det.label} ${(det.confidence * 100).toStringAsFixed(0)}% ',
          style: TextStyle(
              color: Colors.white,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              background: Paint()..color = color.withValues(alpha: 0.85)),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(rect.left, rect.top - tp.height - 2));
    }
  }

  @override
  bool shouldRepaint(DetectionPainter old) => old.detections != detections;
}

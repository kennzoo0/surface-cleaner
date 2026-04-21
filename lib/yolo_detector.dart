import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:image/image.dart' as img;
import 'package:tflite_flutter/tflite_flutter.dart';

class DetectionResult {
  final String label;
  final double confidence;
  final DetectionRect boundingBox;

  DetectionResult({
    required this.label,
    required this.confidence,
    required this.boundingBox,
  });
}

class DetectionRect {
  final double left, top, right, bottom;
  const DetectionRect(this.left, this.top, this.right, this.bottom);
  double get width => right - left;
  double get height => bottom - top;
}

class YoloDetector {
  static const int inputSize = 640;
  static const double confidenceThreshold = 0.25;
  static const double iouThreshold = 0.45;

  Interpreter? _interpreter;
  List<String> _labels = [];
  bool _isLoaded = false;
  bool _isUint8Input = false; // will be detected from model

  bool get isLoaded => _isLoaded;

  Future<void> loadModel() async {
    try {
      // Load labels
      final labelsData = await rootBundle.loadString('assets/COCO.txt');
      _labels = labelsData
          .split('\n')
          .where((line) => line.trim().isNotEmpty)
          .map((line) {
            final parts = line.trim().split(RegExp(r'\s+'));
            return parts.length >= 2 ? parts.sublist(1).join(' ') : parts[0];
          })
          .toList();

      final interpreterOptions = InterpreterOptions()..threads = 4;
      _interpreter = await Interpreter.fromAsset(
        'assets/yolov8s_int8.tflite',
        options: interpreterOptions,
      );

      // Detect input tensor type (INT8 quantized vs FLOAT32)
      final inputType = _interpreter!.getInputTensor(0).type;
      _isUint8Input = (inputType == TensorType.uint8);

      // Print tensor info for debugging
      final inShape = _interpreter!.getInputTensor(0).shape;
      final outShape = _interpreter!.getOutputTensor(0).shape;
      print('[YoloDetector] Input shape: $inShape type: $inputType');
      print('[YoloDetector] Output shape: $outShape');

      _isLoaded = true;
    } catch (e) {
      _isLoaded = false;
      rethrow;
    }
  }

  Future<List<DetectionResult>> detect(Uint8List imageBytes) async {
    if (_interpreter == null || !_isLoaded) return [];

    final decoded = img.decodeImage(imageBytes);
    if (decoded == null) return [];

    // Resize to 640x640 maintaining aspect ratio with letterboxing
    final resized = _letterbox(decoded, inputSize);

    final outputShape = _interpreter!.getOutputTensor(0).shape;
    // YOLOv8 TFLite output: [1, 84, 8400]
    final numRows = outputShape[1];    // 84 = 4 bbox + 80 classes
    final numAnchors = outputShape[2]; // 8400

    if (_isUint8Input) {
      // INT8 quantized model — input is uint8 [1, 640, 640, 3]
      final input = _imageToUint8(resized);
      final outputBuffer = List.generate(
        1,
        (_) => List.generate(numRows, (_) => List.filled(numAnchors, 0)),
      );
      _interpreter!.run(input, outputBuffer);

      // Dequantize output
      final outQuantParams = _interpreter!.getOutputTensor(0).params;
      final scale = outQuantParams.scale;
      final zeroPoint = outQuantParams.zeroPoint;

      final floatOutput = outputBuffer[0]
          .map((row) => row.map((v) => (v - zeroPoint) * scale).toList())
          .toList();

      return _processOutput(floatOutput, numAnchors, numRows - 4);
    } else {
      // Float32 model
      final input = _imageToFloat32(resized);
      final outputBuffer = List.generate(
        1,
        (_) => List.generate(numRows, (_) => List.filled(numAnchors, 0.0)),
      );
      _interpreter!.run(input, outputBuffer);
      return _processOutput(outputBuffer[0], numAnchors, numRows - 4);
    }
  }

  /// Letterbox resize: fit image into inputSize x inputSize with gray padding
  img.Image _letterbox(img.Image src, int size) {
    final scale = min(size / src.width, size / src.height);
    final scaledW = (src.width * scale).round();
    final scaledH = (src.height * scale).round();
    final resized = img.copyResize(src, width: scaledW, height: scaledH);

    final canvas = img.Image(width: size, height: size);
    img.fill(canvas, color: img.ColorRgb8(114, 114, 114)); // gray padding

    final padX = (size - scaledW) ~/ 2;
    final padY = (size - scaledH) ~/ 2;
    img.compositeImage(canvas, resized, dstX: padX, dstY: padY);
    return canvas;
  }

  List<List<List<List<int>>>> _imageToUint8(img.Image image) {
    return List.generate(
      1,
      (_) => List.generate(
        inputSize,
        (y) => List.generate(
          inputSize,
          (x) {
            final pixel = image.getPixel(x, y);
            return [pixel.r.toInt(), pixel.g.toInt(), pixel.b.toInt()];
          },
        ),
      ),
    );
  }

  List<List<List<List<double>>>> _imageToFloat32(img.Image image) {
    return List.generate(
      1,
      (_) => List.generate(
        inputSize,
        (y) => List.generate(
          inputSize,
          (x) {
            final pixel = image.getPixel(x, y);
            return [
              pixel.r / 255.0,
              pixel.g / 255.0,
              pixel.b / 255.0,
            ];
          },
        ),
      ),
    );
  }

  List<DetectionResult> _processOutput(
    List<List<double>> output, // [84, 8400]
    int numAnchors,
    int numClasses,
  ) {
    final List<DetectionResult> detections = [];

    for (int a = 0; a < numAnchors; a++) {
      // Find best class score
      double maxConf = 0.0;
      int maxIdx = 0;
      for (int c = 0; c < numClasses; c++) {
        final conf = output[4 + c][a];
        if (conf > maxConf) {
          maxConf = conf;
          maxIdx = c;
        }
      }

      if (maxConf < confidenceThreshold) continue;

      // cx, cy, w, h are in pixel coords relative to inputSize
      final cx = output[0][a] / inputSize;
      final cy = output[1][a] / inputSize;
      final w  = output[2][a] / inputSize;
      final h  = output[3][a] / inputSize;

      final left   = (cx - w / 2).clamp(0.0, 1.0);
      final top    = (cy - h / 2).clamp(0.0, 1.0);
      final right  = (cx + w / 2).clamp(0.0, 1.0);
      final bottom = (cy + h / 2).clamp(0.0, 1.0);

      final label = maxIdx < _labels.length ? _labels[maxIdx] : 'class_$maxIdx';

      detections.add(DetectionResult(
        label: label,
        confidence: maxConf,
        boundingBox: DetectionRect(left, top, right, bottom),
      ));
    }

    print('[YoloDetector] Raw detections before NMS: ${detections.length}');
    final result = _nms(detections);
    print('[YoloDetector] After NMS: ${result.length}');
    return result;
  }

  List<DetectionResult> _nms(List<DetectionResult> detections) {
    detections.sort((a, b) => b.confidence.compareTo(a.confidence));
    final List<DetectionResult> result = [];

    for (final det in detections) {
      bool suppressed = false;
      for (final kept in result) {
        if (_iou(det.boundingBox, kept.boundingBox) > iouThreshold) {
          suppressed = true;
          break;
        }
      }
      if (!suppressed) result.add(det);
    }

    return result;
  }

  double _iou(DetectionRect a, DetectionRect b) {
    final interLeft   = max(a.left,   b.left);
    final interTop    = max(a.top,    b.top);
    final interRight  = min(a.right,  b.right);
    final interBottom = min(a.bottom, b.bottom);

    if (interRight <= interLeft || interBottom <= interTop) return 0.0;

    final interArea = (interRight - interLeft) * (interBottom - interTop);
    final aArea = a.width * a.height;
    final bArea = b.width * b.height;

    return interArea / (aArea + bArea - interArea);
  }

  void dispose() {
    _interpreter?.close();
  }
}
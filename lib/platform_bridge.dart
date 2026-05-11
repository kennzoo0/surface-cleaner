import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class PlatformBridge {
  static const MethodChannel _channel = MethodChannel('camera_channel');

  /// Tell Kotlin to open the USB/ESP camera
  static Future<bool> startUsbCamera() async {
    try {
      final result = await _channel.invokeMethod<bool>('startUsbCamera');
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('[Bridge] startUsbCamera error: ${e.message}');
      return false;
    }
  }

  /// Tell Kotlin to stop the USB/ESP camera
  static Future<void> stopUsbCamera() async {
    try {
      await _channel.invokeMethod('stopUsbCamera');
    } on PlatformException catch (e) {
      debugPrint('[Bridge] stopUsbCamera error: ${e.message}');
    }
  }

  /// Send a command to ESP (e.g. motor speed, direction)
  static Future<String?> sendEspCommand(String command,
      {Map<String, dynamic>? args}) async {
    try {
      final result = await _channel.invokeMethod<String>('sendEspCommand', {
        'command': command,
        ...?args,
      });
      return result;
    } on PlatformException catch (e) {
      debugPrint('[Bridge] sendEspCommand error: ${e.message}');
      return null;
    }
  }

  /// Get a single JPEG frame from the USB/ESP camera via Kotlin
  static Future<Uint8List?> getUsbFrame() async {
    try {
      final result = await _channel.invokeMethod<Uint8List>('getUsbFrame');
      return result;
    } on PlatformException catch (e) {
      debugPrint('[Bridge] getUsbFrame error: ${e.message}');
      return null;
    }
  }
}

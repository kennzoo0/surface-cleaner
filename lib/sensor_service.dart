import 'package:sensors_plus/sensors_plus.dart';
import 'dart:async';

class SensorService {
  final _controller = StreamController<Map<String, double>>.broadcast();

  Stream<Map<String, double>> get sensorStream => _controller.stream;

  double gyroX = 0, gyroY = 0, gyroZ = 0;
  double accelX = 0, accelY = 0, accelZ = 0;
  double magX = 0, magY = 0, magZ = 0;

void start() {
  gyroscopeEventStream().listen((g) {
  print("GYRO TEST: ${g.x}, ${g.y}, ${g.z}"); // 👈 ADD THIS

  gyroX = g.x;
  gyroY = g.y;
  gyroZ = g.z;
  //_emit();
});

  accelerometerEventStream().listen((a) {
    accelX = a.x;
    accelY = a.y;
    accelZ = a.z;
   // _emit();
  });

  magnetometerEventStream().listen((m) {
    magX = m.x;
    magY = m.y;
    magZ = m.z;
    //_emit();
  });
}

  void _emit() {
    _controller.add({
      "gyroX": gyroX,
      "gyroY": gyroY,
      "gyroZ": gyroZ,
      "accelX": accelX,
      "accelY": accelY,
      "accelZ": accelZ,
      "magX": magX,
      "magY": magY,
      "magZ": magZ,
    });
  }



  void dispose() {
    _controller.close();
  }
}


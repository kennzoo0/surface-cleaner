package com.example.surface_cleaner

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import android.hardware.camera2.CameraAccessException
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.params.StreamConfigurationMap
import android.hardware.usb.UsbManager
import android.media.Image
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.util.Size
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    private val channelName = "camera_channel"

    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var imageReader: ImageReader? = null
    private var cameraThread: HandlerThread? = null
    private var cameraHandler: Handler? = null

    @Volatile
    private var latestUsbFrame: ByteArray? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            channelName
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "startCamera" -> result.success("Camera bridge ready")
                "getUsbDeviceInfo" -> result.success(getUsbDeviceInfo())
                "startUsbCamera" -> startUsbCamera(result)
                "getUsbFrame" -> result.success(latestUsbFrame)
                "stopUsbCamera" -> {
                    stopUsbCamera()
                    result.success(true)
                }
                "sendEspCommand" -> {
                    val command = call.argument<String>("command")
                    result.success("OK: $command")
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun getUsbDeviceInfo(): String {
        val usbManager = getSystemService(Context.USB_SERVICE) as UsbManager
        val usbDevices = usbManager.deviceList.values.toList()
        val externalCameraIds = findExternalCameraIds()

        if (usbDevices.isEmpty() && externalCameraIds.isEmpty()) {
            return "No USB devices connected"
        }

        val usbInfo = if (usbDevices.isEmpty()) {
            "USB devices: none"
        } else {
            usbDevices.joinToString(prefix = "USB devices: ") { device ->
                "vendor=${device.vendorId}, product=${device.productId}, class=${device.deviceClass}"
            }
        }

        val cameraInfo = if (externalCameraIds.isEmpty()) {
            "Camera2 external cameras: none"
        } else {
            externalCameraIds.joinToString(prefix = "Camera2 external cameras: ")
        }

        return "$usbInfo; $cameraInfo"
    }

    private fun startUsbCamera(result: MethodChannel.Result) {
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            result.error(
                "CAMERA_PERMISSION",
                "Camera permission is required before opening a USB webcam.",
                null
            )
            return
        }

        val cameraId = findExternalCameraIds().firstOrNull()
        if (cameraId == null) {
            result.error(
                "NO_EXTERNAL_CAMERA",
                "A USB device may be connected, but Android did not expose it as a Camera2 external camera.",
                null
            )
            return
        }

        stopUsbCamera()
        startCameraThread()

        val manager = getSystemService(Context.CAMERA_SERVICE) as CameraManager
        val didReply = AtomicBoolean(false)

        try {
            val previewSize = choosePreviewSize(manager, cameraId)
            val reader = ImageReader.newInstance(
                previewSize.width,
                previewSize.height,
                ImageFormat.YUV_420_888,
                3
            )

            reader.setOnImageAvailableListener({ availableReader ->
                var image: Image? = null
                try {
                    image = availableReader.acquireLatestImage()
                    if (image != null) {
                        latestUsbFrame = yuv420ToJpeg(image)
                    }
                } catch (_: Exception) {
                    // Dropping a bad frame is better than stopping the stream.
                } finally {
                    image?.close()
                }
            }, cameraHandler)

            imageReader = reader

            manager.openCamera(cameraId, object : CameraDevice.StateCallback() {
                override fun onOpened(device: CameraDevice) {
                    cameraDevice = device
                    createCaptureSession(device, reader, result, didReply)
                }

                override fun onDisconnected(device: CameraDevice) {
                    device.close()
                    if (didReply.compareAndSet(false, true)) {
                        result.error("CAMERA_DISCONNECTED", "USB webcam disconnected.", null)
                    }
                }

                override fun onError(device: CameraDevice, error: Int) {
                    device.close()
                    if (didReply.compareAndSet(false, true)) {
                        result.error("CAMERA_ERROR", "USB webcam error code: $error", null)
                    }
                }
            }, cameraHandler)
        } catch (e: Exception) {
            stopUsbCamera()
            if (didReply.compareAndSet(false, true)) {
                result.error("USB_CAMERA_START_FAILED", e.message, null)
            }
        }
    }

    private fun createCaptureSession(
        device: CameraDevice,
        reader: ImageReader,
        result: MethodChannel.Result,
        didReply: AtomicBoolean
    ) {
        try {
            device.createCaptureSession(
                listOf(reader.surface),
                object : CameraCaptureSession.StateCallback() {
                    override fun onConfigured(session: CameraCaptureSession) {
                        captureSession = session
                        try {
                            val requestBuilder =
                                device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW)
                            requestBuilder.addTarget(reader.surface)
                            requestBuilder.set(
                                CaptureRequest.CONTROL_MODE,
                                CaptureRequest.CONTROL_MODE_AUTO
                            )
                            session.setRepeatingRequest(
                                requestBuilder.build(),
                                null,
                                cameraHandler
                            )
                            if (didReply.compareAndSet(false, true)) {
                                result.success(true)
                            }
                        } catch (e: Exception) {
                            if (didReply.compareAndSet(false, true)) {
                                result.error("CAPTURE_START_FAILED", e.message, null)
                            }
                        }
                    }

                    override fun onConfigureFailed(session: CameraCaptureSession) {
                        if (didReply.compareAndSet(false, true)) {
                            result.error(
                                "CAPTURE_CONFIG_FAILED",
                                "Could not configure USB webcam stream.",
                                null
                            )
                        }
                    }
                },
                cameraHandler
            )
        } catch (e: Exception) {
            if (didReply.compareAndSet(false, true)) {
                result.error("CAPTURE_SESSION_FAILED", e.message, null)
            }
        }
    }

    private fun stopUsbCamera() {
        try {
            captureSession?.stopRepeating()
        } catch (_: Exception) {
        }
        try {
            captureSession?.close()
        } catch (_: Exception) {
        }
        try {
            cameraDevice?.close()
        } catch (_: Exception) {
        }
        try {
            imageReader?.close()
        } catch (_: Exception) {
        }

        captureSession = null
        cameraDevice = null
        imageReader = null
        latestUsbFrame = null
        stopCameraThread()
    }

    private fun findExternalCameraIds(): List<String> {
        val manager = getSystemService(Context.CAMERA_SERVICE) as CameraManager
        return try {
            manager.cameraIdList.filter { cameraId ->
                val characteristics = manager.getCameraCharacteristics(cameraId)
                characteristics.get(CameraCharacteristics.LENS_FACING) ==
                    CameraCharacteristics.LENS_FACING_EXTERNAL
            }
        } catch (_: CameraAccessException) {
            emptyList()
        }
    }

    private fun choosePreviewSize(manager: CameraManager, cameraId: String): Size {
        val characteristics = manager.getCameraCharacteristics(cameraId)
        val map = characteristics.get(
            CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP
        ) as StreamConfigurationMap
        val sizes = map.getOutputSizes(ImageFormat.YUV_420_888)
            ?: map.getOutputSizes(ImageFormat.JPEG)
            ?: return Size(640, 480)

        val targetPixels = 640 * 480
        return sizes.minByOrNull { size ->
            val pixels = size.width * size.height
            val overLimitPenalty = if (pixels > 1280 * 720) pixels else 0
            kotlin.math.abs(pixels - targetPixels) + overLimitPenalty
        } ?: Size(640, 480)
    }

    private fun yuv420ToJpeg(image: Image): ByteArray {
        val nv21 = yuv420ToNv21(image)
        val output = ByteArrayOutputStream()
        YuvImage(
            nv21,
            ImageFormat.NV21,
            image.width,
            image.height,
            null
        ).compressToJpeg(Rect(0, 0, image.width, image.height), 80, output)
        return output.toByteArray()
    }

    private fun yuv420ToNv21(image: Image): ByteArray {
        val width = image.width
        val height = image.height
        val planes = image.planes
        val nv21 = ByteArray(width * height * 3 / 2)

        var outputOffset = 0
        val yPlane = planes[0]
        val yBuffer = yPlane.buffer
        for (row in 0 until height) {
            val rowOffset = row * yPlane.rowStride
            for (col in 0 until width) {
                nv21[outputOffset++] = yBuffer.get(rowOffset + col * yPlane.pixelStride)
            }
        }

        val uPlane = planes[1]
        val vPlane = planes[2]
        val uBuffer = uPlane.buffer
        val vBuffer = vPlane.buffer
        val chromaWidth = width / 2
        val chromaHeight = height / 2

        for (row in 0 until chromaHeight) {
            val uRowOffset = row * uPlane.rowStride
            val vRowOffset = row * vPlane.rowStride
            for (col in 0 until chromaWidth) {
                nv21[outputOffset++] = vBuffer.get(vRowOffset + col * vPlane.pixelStride)
                nv21[outputOffset++] = uBuffer.get(uRowOffset + col * uPlane.pixelStride)
            }
        }

        return nv21
    }

    private fun startCameraThread() {
        if (cameraThread != null) return
        cameraThread = HandlerThread("UsbCameraThread").also { thread ->
            thread.start()
            cameraHandler = Handler(thread.looper)
        }
    }

    private fun stopCameraThread() {
        cameraThread?.quitSafely()
        try {
            cameraThread?.join()
        } catch (_: InterruptedException) {
        }
        cameraThread = null
        cameraHandler = null
    }
}

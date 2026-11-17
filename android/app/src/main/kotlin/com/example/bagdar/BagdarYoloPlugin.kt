package com.example.bagdar

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.vladih.computer_vision.flutter_vision.models.Yolov8
import com.vladih.computer_vision.flutter_vision.utils.utils as VisionUtils
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * Owns the pinned flutter_vision YOLOv8 model on one thread. The upstream
 * channel returns [] on busy and replies before clearing its busy flag.
 * This channel acknowledges completion after preprocessing, inference and
 * cleanup. Model creation and closing use the same thread as inference.
 */
class BagdarYoloPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private companion object {
        // Engine/channel callbacks and this claim run on the Android main looper.
        var owner: BagdarYoloPlugin? = null
    }

    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private lateinit var channel: MethodChannel
    private lateinit var assets: FlutterPlugin.FlutterAssets
    private lateinit var context: Context
    private var attached = false
    private var busy = false
    // Accessed only on worker.
    private var model: OwnedYolov8? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        assets = binding.flutterAssets
        attached = true
        channel = MethodChannel(binding.binaryMessenger, "bagdar/yolo")
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val method = call.method
        if (method != "loadYoloModel" && method != "closeYoloModel" && method != "yoloOnFrame") {
            result.notImplemented()
            return
        }
        if (!attached || busy || (owner != null && owner !== this)) {
            result.error("YOLO_OWNER_BUSY", "Previous YOLO operation still owns the model", null)
            return
        }
        if (owner == null && method != "loadYoloModel") {
            if (method == "closeYoloModel") {
                result.success(null)
            } else {
                result.error("MODEL_NOT_LOADED", "YOLO model is unavailable", null)
            }
            return
        }
        owner = this
        busy = true
        worker.execute {
            val completion = runCatching {
                when (method) {
                    "loadYoloModel" -> load(call)
                    "closeYoloModel" -> close()
                    else -> infer(call)
                }
            }
            main.post {
                busy = false
                if (attached) {
                    if (method == "closeYoloModel" && completion.isSuccess) owner = null
                    completion.fold(
                        { value -> result.success(if (value is Unit) null else value) },
                        { error -> result.error("YOLO_OPERATION_FAILED", error.message, null) },
                    )
                }
            }
        }
    }

    private fun load(call: MethodCall) {
        check(model == null) { "Close the previous YOLO model before loading" }
        require(call.argument<String>("modelVersion") == "yolov8")
        require(call.argument<Boolean>("isAsset") == true)
        val modelPath = assets.getAssetFilePathByName(requireNotNull(call.argument<String>("modelPath")))
        val labelPath = assets.getAssetFilePathByName(requireNotNull(call.argument<String>("labels")))
        val next = OwnedYolov8(
            context,
            modelPath,
            labelPath,
            requireNotNull(call.argument<Int>("numThreads")),
            call.argument<Boolean>("quantization") == true,
            call.argument<Boolean>("useGpu") == true,
            requireNotNull(call.argument<Int>("rotation")),
        )
        // Even a failed initializer may leave an interpreter for close to retire.
        model = next
        next.initialize_model()
    }

    private fun infer(call: MethodCall): List<Map<String, Any>> {
        val current = checkNotNull(model) { "YOLO model is unavailable" }
        val height = requireNotNull(call.argument<Int>("imageHeight"))
        val width = requireNotNull(call.argument<Int>("imageWidth"))
        val bytes = requireNotNull(call.argument<List<ByteArray>>("bytesList"))
        val bitmap = checkNotNull(VisionUtils.feedInputToBitmap(context, bytes, height, width, current.getRotation()))
        try {
            val shape = checkNotNull(current.getInputTensor()).shape()
            require(shape.size == 3 || shape.size == 4)
            val offset = shape.size - 3
            val input = VisionUtils.feedInputTensor(
                bitmap, shape[offset + 1], shape[offset], bitmap.width, bitmap.height, 0f, 255f,
            )
            return current.detect_task(
                input,
                bitmap.height,
                bitmap.width,
                requireNotNull(call.argument<Double>("iouThreshold")).toFloat(),
                requireNotNull(call.argument<Double>("confThreshold")).toFloat(),
                requireNotNull(call.argument<Double>("classThreshold")).toFloat(),
            )
        } finally {
            VisionUtils.safeRecycleBitmap(bitmap)
        }
    }

    private fun close() {
        model?.close()
        model = null
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        attached = false
        channel.setMethodCallHandler(null)
        if (owner === this) {
            // Queue one retirement behind any running task. Never interrupt JNI.
            worker.execute {
                try {
                    close()
                    main.post { if (owner === this) owner = null }
                } catch (error: Exception) {
                    Log.e("BagdarYolo", "YOLO close failed while retiring owner", error)
                }
            }
        }
        worker.shutdown()
    }

    private class OwnedYolov8(
        context: Context,
        modelPath: String,
        labelPath: String,
        threads: Int,
        quantized: Boolean,
        gpu: Boolean,
        rotation: Int,
    ) : Yolov8(context, modelPath, true, threads, quantized, gpu, labelPath, rotation) {
        override fun close() {
            // Keep the owner if the interpreter fails to acknowledge closing.
            interpreter?.close()
            interpreter = null
        }
    }
}

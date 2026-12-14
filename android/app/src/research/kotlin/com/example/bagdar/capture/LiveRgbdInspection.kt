package com.example.bagdar.capture

import android.content.Context
import android.graphics.ImageFormat
import android.media.Image
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Log
import com.google.ar.core.Config
import com.google.ar.core.Coordinates2d
import com.google.ar.core.Frame
import com.google.ar.core.Session
import com.google.ar.core.TrackingState
import com.google.ar.core.exceptions.NotTrackingException
import com.google.ar.core.exceptions.NotYetAvailableException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

internal fun Session.configureResearchRgbd() {
    check(isDepthModeSupported(Config.DepthMode.RAW_DEPTH_ONLY)) { "raw_depth_unsupported" }
    configure(Config(this).apply {
        depthMode = Config.DepthMode.RAW_DEPTH_ONLY
        updateMode = Config.UpdateMode.LATEST_CAMERA_IMAGE
        focusMode = Config.FocusMode.AUTO
        planeFindingMode = Config.PlaneFindingMode.DISABLED
        lightEstimationMode = Config.LightEstimationMode.DISABLED
        cloudAnchorMode = Config.CloudAnchorMode.DISABLED
        geospatialMode = Config.GeospatialMode.DISABLED
    })
}

/** Live research only. Session, images and GL stay on one worker. */
internal class LiveRgbdInspection(
    private val context: Context,
    inspectSides: Boolean = false,
    private val onClosed: (String) -> Unit,
) {
    private class Sample(
        val lane: LaneObservation,
        val pose: FloatArray? = null,
        val comparison: FloorComparison? = null,
    )

    private fun unavailable(reason: String) = Sample(LiveDepthLane.unavailable(reason))
    private val sideTracker = if (inspectSides) SideInspectionTracker() else null
    private val worker = HandlerThread("bagdar-live-rgbd")
    private lateinit var handler: Handler
    private val stopping = AtomicBoolean(false)
    private val latest = AtomicReference<LiveDepthReading?>()
    private val order = LiveDepthOrder()
    private val lowObstacles = LowObstacleConfirmation()
    private var session: Session? = null
    private var gl: CaptureGlContext? = null
    private var resumed = false
    private var closed = false
    private var lastLogNs = 0L

    fun start() {
        worker.start()
        handler = Handler(worker.looper)
        handler.post {
            if (stopping.get()) {
                close("stopped")
                return@post
            }
            try {
                val owner = Session(context)
                session = owner
                owner.configureResearchRgbd()
                val captureGl = CaptureGlContext().also { gl = it }
                captureGl.initialize()
                owner.setCameraTextureName(captureGl.textureId)
                owner.setDisplayGeometry(0, 640, 480)
                owner.resume()
                resumed = true
                handler.post(tick)
            } catch (error: Exception) {
                val reason = if (error.message == "raw_depth_unsupported") "raw_depth_unsupported"
                    else "camera_start_${error.javaClass.simpleName}"
                close(reason)
            }
        }
    }

    fun stop() {
        if (stopping.compareAndSet(false, true)) handler.post { close("stopped") }
    }

    fun reading(nowNs: Long): LiveDepthReading? =
        if (stopping.get()) null else latest.get()?.currentAt(nowNs)

    private val tick = object : Runnable {
        override fun run() {
            if (stopping.get()) return
            try {
                val frame = checkNotNull(session).update()
                val received = SystemClock.elapsedRealtimeNanos()
                if (stopping.get()) return
                val source = frame.timestamp
                val rejected = order.check(source)
                if (rejected == "source_clock_reversed") {
                    close(rejected)
                    return
                }
                val sample = if (rejected == null) inspect(frame) else unavailable(rejected)
                val observation = sample.lane
                // Between raw-depth updates ARCore routinely reprojects an older image.
                // This can neither publish a decision nor extend the last real sample's age.
                val newSample = observation.reason != "reprojected_depth_ignored" &&
                    observation.reason != "duplicate_camera_frame"
                val lowObstacleConfirmed = newSample && lowObstacles.observe(source, observation.lowObstacle)
                val inspection = if (newSample) sideTracker?.observe(source, received, observation,
                    lowObstacleConfirmed, sample.pose, sample.comparison) else null
                val decision = SystemClock.elapsedRealtimeNanos()
                if (stopping.get()) return
                val reading = LiveDepthReading(observation, source, received, decision, inspection)
                if (newSample) latest.set(reading)
                if (decision - lastLogNs >= 250_000_000L || observation.state == LaneState.OBSTACLE ||
                    lowObstacleConfirmed
                ) {
                    Log.i(TAG, "shadow state=${observation.state} reason=${observation.reason} " +
                        "sourceNs=$source receivedElapsedNs=$received decidedElapsedNs=$decision " +
                        "processingNs=${reading.processingNs} rangeM=${observation.nearRangeM} " +
                        "coverage=${observation.validFraction} cells=${observation.supportedCells} " +
                        "lowObstacleConfirmed=$lowObstacleConfirmed lowRangeM=${observation.lowObstacle?.nearRangeM} " +
                        "lowCells=${observation.lowObstacle?.supportedCells}" +
                        if (sideTracker != null) " patches=${sample.comparison} stable=${inspection?.side}" else "")
                    lastLogNs = decision
                }
                handler.postDelayed(this, 16)
            } catch (error: Exception) {
                close("camera_update_${error.javaClass.simpleName}")
            }
        }
    }

    private fun inspect(frame: Frame): Sample {
        val camera = frame.camera
        if (camera.trackingState != TrackingState.TRACKING) return unavailable("pose_not_tracking")
        val intrinsics = camera.imageIntrinsics
        val rgbSize = intrinsics.imageDimensions
        try {
            frame.acquireCameraImage().use { rgb ->
                frame.acquireRawDepthImage16Bits().use { depth ->
                    frame.acquireRawDepthConfidenceImage().use { confidence ->
                        val errors = CapturePairContract.reasons(
                            frame.timestamp, rgb.timestamp, depth.timestamp, confidence.timestamp, true,
                            rgb.width == rgbSize[0] && rgb.height == rgbSize[1],
                            depth.width == confidence.width && depth.height == confidence.height,
                        )
                        if (errors.isNotEmpty()) {
                            val reason = if (errors == listOf("depth_not_new_for_frame") &&
                                depth.timestamp in 1L until frame.timestamp) "reprojected_depth_ignored"
                            else errors.first()
                            return unavailable(reason)
                        }
                        if (rgb.format != ImageFormat.YUV_420_888 || depth.planes.size != 1 ||
                            confidence.planes.size != 1 || !fullCrop(depth) || !fullCrop(confidence) ||
                            depth.width !in 2..640 || depth.height !in 2..480
                        ) return unavailable("unsupported_image_layout")
                        return projectDepth(frame, depth, confidence)
                    }
                }
            }
        } catch (_: NotYetAvailableException) {
            return unavailable("waiting_for_depth")
        } catch (_: NotTrackingException) {
            return unavailable("pose_not_tracking")
        }
    }

    private fun fullCrop(image: Image) = image.cropRect.let {
        it.left == 0 && it.top == 0 && it.right == image.width && it.bottom == image.height
    }

    private fun projectDepth(frame: Frame, depth: Image, confidence: Image): Sample {
        val stride = maxOf(1, (depth.width + 159) / 160, (depth.height + 119) / 120)
        val width = (depth.width + stride - 1) / stride
        val height = (depth.height + stride - 1) / stride
        if (width < 2 || height < 2) return unavailable("unsupported_image_layout")
        val size = width * height
        val depthBytes = depth.planes[0].let {
            CapturePlanePacker.pack(it.buffer, depth.width, depth.height, it.rowStride, it.pixelStride, 2)
        }
        val confidenceBytes = confidence.planes[0].let {
            CapturePlanePacker.pack(it.buffer, confidence.width, confidence.height, it.rowStride, it.pixelStride, 1)
        }
        val depths = IntArray(size)
        val confidences = IntArray(size)
        val uv = FloatArray(size * 2)
        for (y in 0 until height) for (x in 0 until width) {
            val i = y * width + x
            val sourceX = x * stride
            val sourceY = y * stride
            val source = sourceY * depth.width + sourceX
            depths[i] = (depthBytes[2 * source].toInt() and 0xff) or
                ((depthBytes[2 * source + 1].toInt() and 0xff) shl 8)
            confidences[i] = confidenceBytes[source].toInt() and 0xff
            uv[2 * i] = (sourceX + 0.5f) / depth.width
            uv[2 * i + 1] = (sourceY + 0.5f) / depth.height
        }
        val imagePixels = FloatArray(uv.size) { Float.NaN }
        frame.transformCoordinates2d(Coordinates2d.TEXTURE_NORMALIZED, uv, Coordinates2d.IMAGE_PIXELS, imagePixels)
        val camera = frame.camera
        val intrinsics = camera.imageIntrinsics
        val matrix = FloatArray(16)
        camera.pose.toMatrix(matrix, 0)
        val lane = LiveDepthLane.observe(width, height, depths, confidences, imagePixels,
            intrinsics.focalLength, intrinsics.principalPoint, matrix)
        val range = lane.nearRangeM ?: lane.lowObstacle?.nearRangeM
        val floor = lane.floorBelowCameraM
        val comparison = if (sideTracker != null && range != null && floor != null) {
            FloorSideCheck.compare(range, floor, depths, confidences, imagePixels,
                intrinsics.focalLength, intrinsics.principalPoint, matrix)
        } else null
        return Sample(lane, matrix, comparison)
    }

    private fun close(reason: String) {
        if (closed) return
        closed = true
        stopping.set(true)
        latest.set(null)
        handler.removeCallbacks(tick)
        var finalReason = reason
        if (resumed) try { session?.pause() } catch (_: Exception) { finalReason += ":pause_error" }
        try { session?.close() } catch (_: Exception) { finalReason += ":close_error" }
        try { gl?.close() } catch (_: Exception) { finalReason += ":gl_close_error" }
        session = null
        gl = null
        Log.i(TAG, "session_closed reason=$finalReason")
        worker.quitSafely()
        onClosed(finalReason)
    }

    companion object { const val TAG = "BagdarLiveRgbd" }
}

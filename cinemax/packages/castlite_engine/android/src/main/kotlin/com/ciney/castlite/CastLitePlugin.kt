package com.ciney.castlite

import android.app.Activity
import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.os.Handler
import android.os.Looper
import android.webkit.WebView
import com.example.castlite.CastDeviceManager
import com.example.castlite.CastRequest
import com.example.castlite.CastSessionEvents
import com.example.castlite.CastingService
import com.example.castlite.FrameMediaObserver
import com.example.castlite.MainActivity
import com.example.castlite.RemoteControlActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject

class CastLitePlugin : FlutterPlugin, ActivityAware, MethodChannel.MethodCallHandler, EventChannel.StreamHandler {
    private lateinit var context: Context
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private lateinit var deviceEvents: EventChannel
    private lateinit var deviceManager: CastDeviceManager
    private var flutterEngine: FlutterEngine? = null
    private var frameObserver: FrameMediaObserver? = null
    private var observedWebViewId: Long? = null
    private var framePageId = 1L
    private var activity: Activity? = null
    private var sink: EventChannel.EventSink? = null
    private var deviceSink: EventChannel.EventSink? = null
    private val handler = Handler(Looper.getMainLooper())
    private val listener: (Map<String, Any?>) -> Unit = { state ->
        handler.post { sink?.success(state) }
    }
    private val devicesListener: (List<Map<String, Any?>>) -> Unit = { devices ->
        handler.post { deviceSink?.success(devices) }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        flutterEngine = binding.flutterEngine
        deviceManager = CastDeviceManager(context) { frameObserver }
        methods = MethodChannel(binding.binaryMessenger, "com.ciney/castlite")
        methods.setMethodCallHandler(this)
        events = EventChannel(binding.binaryMessenger, "com.ciney/castlite/events")
        events.setStreamHandler(this)
        deviceEvents = EventChannel(binding.binaryMessenger, "com.ciney/castlite/devices")
        deviceEvents.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
                deviceSink = eventSink
                deviceManager.addDevicesListener(devicesListener)
            }

            override fun onCancel(arguments: Any?) {
                deviceManager.removeDevicesListener(devicesListener)
                deviceSink = null
            }
        })
    }

    private fun available(): Boolean =
        context.getSystemService(UiModeManager::class.java)?.currentModeType != Configuration.UI_MODE_TYPE_TELEVISION

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "isAvailable") { result.success(available()); return }
        if (call.method == "getState") { result.success(CastSessionEvents.snapshot()); return }
        if (!available()) { result.error("unavailable", "Transmissão indisponível neste dispositivo.", null); return }
        try {
            when (call.method) {
                "open" -> open(call, result)
                "startDiscovery" -> result.success(deviceManager.startDiscovery(activity))
                "stopDiscovery" -> {
                    deviceManager.stopDiscovery()
                    result.success(null)
                }
                "getDevices" -> result.success(deviceManager.listDevices())
                "attachFrameObserver" -> attachFrameObserver(call, result)
                "detachFrameObserver" -> {
                    detachFrameObserver(call.argument<Number>("webViewId")?.toLong())
                    result.success(null)
                }
                "castDirect" -> castDirect(call, result)
                "showControls" -> {
                    val host = requireActivity()
                    if (CastingService.target == null) error("no_session")
                    host.startActivity(Intent(host, RemoteControlActivity::class.java))
                    result.success(null)
                }
                "play", "pause", "stop", "seek" -> {
                    val target = CastingService.target ?: error("no_session")
                    if (call.method in setOf("play", "seek") && CastingService.needsSourceAction()) {
                        result.error("source_access_denied", "Reabra a fonte ou escolha outro servidor.", null)
                        return
                    }
                    when (call.method) {
                        "play" -> {
                            CastingService.setUserPaused(false)
                            target.play()
                            CastSessionEvents.update(CastingService.target)
                        }
                        "pause" -> {
                            CastingService.setUserPaused(true)
                            target.pause()
                            CastSessionEvents.update(CastingService.target)
                        }
                        "stop" -> {
                            target.stop()
                            context.stopService(Intent(context, CastingService::class.java))
                            deviceManager.stopIfIdle()
                            CastSessionEvents.update(null)
                        }
                        "seek" -> {
                            val position = call.argument<Number>("positionMs")?.toLong() ?: -1
                            require(position >= 0) { "invalid_position" }
                            CastingService.seekTo(position)
                            CastSessionEvents.update(CastingService.target)
                        }
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (_: IllegalArgumentException) {
            result.error("invalid_request", "Dados de transmissão inválidos.", null)
        } catch (_: IllegalStateException) {
            result.error("unavailable", "Abra o CiNey ou conecte um dispositivo para continuar.", null)
        } catch (_: Exception) {
            result.error("cast_failed", "Não foi possível abrir a transmissão.", null)
        }
    }

    private fun requireActivity(): Activity = activity?.takeUnless { it.isFinishing || it.isDestroyed }
        ?: error("no_activity")

    private fun open(call: MethodCall, result: MethodChannel.Result) {
        val host = requireActivity()
        val request = CastRequest.fromMap(call.arguments as? Map<*, *> ?: error("invalid_request"))
        val payload = JSONObject(request.toMap()).toString()
        require(payload.toByteArray(Charsets.UTF_8).size <= 250_000) { "request_too_large" }
        host.startActivity(Intent(host, MainActivity::class.java).apply {
            putExtra(CastRequest.EXTRA, payload)
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        })
        result.success(null)
    }

    private fun attachFrameObserver(call: MethodCall, result: MethodChannel.Result) {
        val webViewId = call.argument<Number>("webViewId")?.toLong()
            ?: throw IllegalArgumentException("invalid_view")
        val engine = flutterEngine ?: run {
            result.success(false)
            return
        }
        val view = runCatching {
            val api = Class.forName("io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi")
            val getter = api.getMethod("getWebView", FlutterEngine::class.java, Long::class.javaPrimitiveType)
            getter.invoke(null, engine, webViewId) as? WebView
        }.getOrNull()
        if (view == null) {
            result.success(false)
            return
        }
        detachFrameObserver(null)
        val pageId = ++framePageId
        frameObserver = FrameMediaObserver(view, { pageId }) { _, _, _, _ -> }
        observedWebViewId = webViewId
        result.success(true)
    }

    private fun detachFrameObserver(webViewId: Long?) {
        if (webViewId != null && observedWebViewId != webViewId) return
        runCatching { frameObserver?.close() }
        frameObserver = null
        observedWebViewId = null
    }

    private fun castDirect(call: MethodCall, result: MethodChannel.Result) {
        val host = requireActivity()
        val deviceId = call.argument<String>("deviceId")?.takeIf { it.isNotBlank() }
            ?: throw IllegalArgumentException("invalid_device")
        val rawRequest = call.argument<Map<*, *>>("request")
            ?: throw IllegalArgumentException("invalid_request")
        val request = CastRequest.fromMap(rawRequest)
        val userAgent = call.argument<String>("userAgent")
        deviceManager.connectAndCast(host, deviceId, request, userAgent) { outcome ->
            outcome.onSuccess { result.success(null) }
                .onFailure { error ->
                    val code = when (error) {
                        is IllegalArgumentException -> "invalid_request"
                        else -> error.message?.takeIf { it.matches(Regex("[a-z0-9_]{1,48}")) } ?: "cast_failed"
                    }
                    result.error(code, "Não foi possível iniciar a transmissão direta.", null)
                }
        }
    }

    override fun onListen(arguments: Any?, eventSink: EventChannel.EventSink) {
        sink = eventSink
        CastSessionEvents.addListener(listener)
        eventSink.success(CastSessionEvents.snapshot())
    }

    override fun onCancel(arguments: Any?) {
        CastSessionEvents.removeListener(listener)
        sink = null
        handler.removeCallbacksAndMessages(null)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        onCancel(null)
        detachFrameObserver(null)
        deviceManager.removeDevicesListener(devicesListener)
        deviceManager.release()
        deviceSink = null
        flutterEngine = null
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        deviceEvents.setStreamHandler(null)
        activity = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity }
    override fun onDetachedFromActivityForConfigChanges() { activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) { activity = binding.activity }
    override fun onDetachedFromActivity() { activity = null }
}

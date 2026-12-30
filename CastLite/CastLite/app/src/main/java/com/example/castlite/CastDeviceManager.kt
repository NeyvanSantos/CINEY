package com.example.castlite

import android.app.Activity
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.webkit.WebSettings
import androidx.mediarouter.media.MediaRouter
import com.example.castlite.casting.CastProtocol
import com.example.castlite.casting.CastTarget
import com.example.castlite.casting.CastTargetListener
import com.example.castlite.casting.DeviceDiscovery
import com.example.castlite.casting.PlaybackState
import com.example.castlite.casting.dlna.DlnaDiscovery
import com.example.castlite.casting.google.GoogleCastTarget
import com.example.castlite.casting.roku.RokuDiscovery
import com.google.android.gms.cast.framework.CastContext
import com.google.android.gms.cast.framework.CastSession
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.atomic.AtomicLong

/**
 * Descoberta unificada e transmissão direta (headless) sem abrir MainActivity.
 * Reaproveita GoogleCastTarget, DlnaDiscovery, RokuDiscovery, LocalMediaProxy e CastingService.
 */
class CastDeviceManager(
    private val appContext: Context,
    private val frameObserverProvider: () -> FrameMediaObserver? = { null }
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val deviceDiscovery = DeviceDiscovery()
    private val listeners = CopyOnWriteArraySet<(List<Map<String, Any?>>) -> Unit>()
    private val directGeneration = AtomicLong(0L)

    private var discovering = false
    private var dlnaDiscovery: DlnaDiscovery? = null
    private var rokuDiscovery: RokuDiscovery? = null
    private var castContext: CastContext? = null
    private var castInitializing = false
    private var mediaRouter: MediaRouter? = null
    private var castRoutesRegistered = false
    private var castSessionListening = false

    private var pendingGoogleCast: PendingGoogleCast? = null
    private var pendingTimeout: Runnable? = null
    private var observedTarget: CastTarget? = null

    private data class PendingGoogleCast(
        val generation: Long,
        val routeId: String,
        val routeName: String,
        val request: CastRequest,
        val video: DetectedVideo,
        val userAgent: String,
        val onResult: (Result<Unit>) -> Unit
    )

    private val discoveryListener = DeviceDiscovery.OnDevicesChangedListener {
        notifyDevices()
    }

    private val routeCallback = object : MediaRouter.Callback() {
        override fun onRouteAdded(router: MediaRouter, route: MediaRouter.RouteInfo) = notifyDevices()
        override fun onRouteChanged(router: MediaRouter, route: MediaRouter.RouteInfo) = notifyDevices()
        override fun onRouteRemoved(router: MediaRouter, route: MediaRouter.RouteInfo) = notifyDevices()
        override fun onRouteSelected(router: MediaRouter, route: MediaRouter.RouteInfo) = notifyDevices()
        override fun onRouteUnselected(router: MediaRouter, route: MediaRouter.RouteInfo) = notifyDevices()
    }

    private val sessionListener = SimpleSessionListener(
        onChange = { mainHandler.post { onGoogleCastSessionChanged() } },
        onError = { code ->
            mainHandler.post {
                val pending = consumePendingGoogleCast() ?: return@post
                CastSessionEvents.error("cast_connect_$code")
                pending.onResult(Result.failure(IllegalStateException("cast_connect_$code")))
            }
        },
        onEnded = { error ->
            mainHandler.post {
                val pending = consumePendingGoogleCast() ?: return@post
                val code = if (error != 0) "cast_connect_$error" else "connect_failed"
                CastSessionEvents.error(code)
                pending.onResult(Result.failure(IllegalStateException(code)))
            }
        }
    )

    private val targetListener = object : CastTargetListener {
        override fun onStatusChanged(state: PlaybackState) {
            mainHandler.post { CastSessionEvents.update(observedTarget) }
        }
        override fun onPositionChanged(positionMs: Long, durationMs: Long) {}
        override fun onError(message: String) {
            mainHandler.post { CastSessionEvents.error("target_error") }
        }
    }

    init {
        deviceDiscovery.addOnDevicesChangedListener(discoveryListener)
    }

    fun addDevicesListener(listener: (List<Map<String, Any?>>) -> Unit) {
        listeners.add(listener)
        mainHandler.post { listener(listDevices()) }
    }

    fun removeDevicesListener(listener: (List<Map<String, Any?>>) -> Unit) {
        listeners.remove(listener)
    }

    fun startDiscovery(activity: Activity?): List<Map<String, Any?>> {
        mainHandler.post {
            if (!discovering) {
                discovering = true
                runCatching {
                    dlnaDiscovery = DlnaDiscovery(appContext, deviceDiscovery).also { it.start() }
                }.onFailure {
                    Log.w(TAG, "DLNA discovery failed: ${it.javaClass.simpleName}")
                }
                runCatching {
                    rokuDiscovery = RokuDiscovery(appContext, deviceDiscovery).also { it.start() }
                }.onFailure {
                    Log.w(TAG, "Roku discovery failed: ${it.javaClass.simpleName}")
                }
            } else {
                // Reaproveita descobertas ativas e força refresh rápido de Roku.
                runCatching { dlnaDiscovery?.start() }
                runCatching { rokuDiscovery?.start() }
            }
            ensureGoogleCast(activity)
            notifyDevices()
        }
        return listDevices()
    }

    fun stopIfIdle() {
        mainHandler.post {
            if (!discovering) {
                stopDiscovery(force = true)
            }
        }
    }

    fun stopDiscovery(force: Boolean = false) {
        mainHandler.post {
            discovering = false
            cancelPendingGoogleCast()
            detachCastListeners()
            detachCastRouteDiscovery()
            runCatching { rokuDiscovery?.stop() }
            rokuDiscovery = null
            val activeDlna = CastingService.target?.let {
                it.protocol == CastProtocol.DLNA && it.isConnected
            } == true
            if (force || !activeDlna) {
                runCatching { dlnaDiscovery?.stop() }
                dlnaDiscovery = null
                deviceDiscovery.clear()
            } else {
                deviceDiscovery.removeByProtocol(CastProtocol.ROKU)
            }
            notifyDevices()
        }
    }

    fun listDevices(): List<Map<String, Any?>> {
        val result = mutableListOf<Map<String, Any?>>()
        val active = CastingService.target?.takeIf { it.isConnected }
        val routes = googleCastRoutes()
        if (active?.protocol == CastProtocol.GOOGLE_CAST &&
            routes.none { it.isSelected && it.name == active.name }
        ) {
            result += mapOf(
                "id" to "gc:active:${active.name}",
                "name" to active.name,
                "protocol" to "google_cast",
                "connected" to true
            )
        }
        routes.forEach { route ->
            val connected = active?.protocol == CastProtocol.GOOGLE_CAST &&
                (route.isSelected || route.name == active.name)
            result += mapOf(
                "id" to "$GOOGLE_CAST_PREFIX${route.id}",
                "name" to route.name,
                "protocol" to "google_cast",
                "connected" to connected
            )
        }
        deviceDiscovery.allDevices
            .filter { it.protocol != CastProtocol.GOOGLE_CAST }
            .forEach { target ->
                val connected = active != null &&
                    active.protocol == target.protocol &&
                    active.name == target.name
                result += mapOf(
                    "id" to targetId(target),
                    "name" to target.name,
                    "protocol" to target.protocol.name.lowercase(),
                    "connected" to connected
                )
            }
        return result
    }

    fun connectAndCast(
        activity: Activity,
        deviceId: String,
        request: CastRequest,
        userAgent: String?,
        onResult: (Result<Unit>) -> Unit
    ) {
        val source = request.source
        if (source.isEmbed || !source.isDirect) {
            onResult(Result.failure(IllegalArgumentException("source_not_direct")))
            return
        }
        val mime = VideoDetector.mimeTypeFor(source.url, source.mimeType)
        if (mime == null) {
            onResult(Result.failure(IllegalArgumentException("unsupported_mime")))
            return
        }
        val effectiveUserAgent = userAgent?.takeIf { it.isNotBlank() }
            ?: runCatching { WebSettings.getDefaultUserAgent(appContext) }.getOrDefault("")
        val video = DetectedVideo(
            url = source.url,
            title = request.title,
            pageUrl = source.headers.entries
                .firstOrNull { it.key.equals("Referer", ignoreCase = true) }
                ?.value
                ?: source.url,
            mimeType = mime,
            requestHeaders = source.headers,
            posterUrl = request.posterUrl,
            audioLanguage = source.audioLanguage,
            resumePositionMs = request.positionMs
        )
        val generation = directGeneration.incrementAndGet()
        cancelPendingGoogleCast()

        if (deviceId.startsWith(GOOGLE_CAST_PREFIX) || deviceId.startsWith("gc:active:")) {
            ensureGoogleCast(activity)
            val currentSession = castContext?.sessionManager?.currentCastSession?.takeIf { it.isConnected }
            val routeId = deviceId.removePrefix(GOOGLE_CAST_PREFIX)
            val route = googleCastRoutes().firstOrNull { it.id == routeId }
            val targetName = route?.name
                ?: currentSession?.castDevice?.friendlyName
                ?: deviceId.removePrefix("gc:active:")
            CastSessionEvents.opening(request, targetName)
            if (currentSession != null && (deviceId.startsWith("gc:active:") || route?.isSelected == true)) {
                val target = (CastingService.target as? GoogleCastTarget)?.takeIf { it.matchesSession(currentSession) }
                    ?: GoogleCastTarget.fromSession(currentSession, appContext)
                if (target != null) {
                    loadOnTarget(generation, target, request, video, effectiveUserAgent, onResult)
                    return
                }
            }
            if (route == null) {
                CastSessionEvents.error("device_not_found")
                onResult(Result.failure(IllegalStateException("device_not_found")))
                return
            }
            val pending = PendingGoogleCast(generation, routeId, route.name, request, video, effectiveUserAgent, onResult)
            pendingGoogleCast = pending
            val timeout = Runnable {
                if (pendingGoogleCast?.generation == generation) {
                    consumePendingGoogleCast()
                    CastSessionEvents.error("connect_timeout")
                    onResult(Result.failure(IllegalStateException("connect_timeout")))
                }
            }
            pendingTimeout = timeout
            mainHandler.postDelayed(timeout, CONNECT_TIMEOUT_MS)
            try {
                attachCastListeners()
                route.select()
            } catch (error: Exception) {
                consumePendingGoogleCast()
                Log.w(TAG, "Google Cast route selection failed: ${error.javaClass.simpleName}")
                CastSessionEvents.error("connect_failed")
                onResult(Result.failure(error))
            }
            return
        }

        val target = deviceDiscovery.allDevices.firstOrNull { targetId(it) == deviceId }
            ?: CastingService.target?.takeIf { targetId(it) == deviceId && it.isConnected }
        if (target == null) {
            CastSessionEvents.error("device_not_found")
            onResult(Result.failure(IllegalStateException("device_not_found")))
            return
        }
        CastSessionEvents.opening(request, target.name)
        loadOnTarget(generation, target, request, video, effectiveUserAgent, onResult)
    }

    private fun loadOnTarget(
        generation: Long,
        target: CastTarget,
        request: CastRequest,
        video: DetectedVideo,
        userAgent: String,
        onResult: (Result<Unit>) -> Unit
    ) {
        if (generation != directGeneration.get()) return
        observeTarget(target)
        val proxy = LocalMediaProxy(appContext)
        proxy.frameTransport = frameObserverProvider()?.transport
        val pendingSeek = if (target.protocol == CastProtocol.GOOGLE_CAST) 0L else request.positionMs
        val loadGeneration: Long
        try {
            loadGeneration = CastingService.start(
                appContext,
                target,
                proxy,
                video,
                userAgent,
                pendingSeek,
                request
            )
            CastingService.retainCleanup(proxy) { proxy.close() }
        } catch (error: Exception) {
            proxy.close()
            CastSessionEvents.error("service_unavailable")
            onResult(Result.failure(error))
            return
        }
        target.loadMedia(video, proxy, userAgent) { success ->
            mainHandler.post {
                if (generation != directGeneration.get() ||
                    !CastingService.isCurrentLoad(target, proxy, loadGeneration)
                ) {
                    return@post
                }
                if (success) {
                    CastingService.mediaAccepted(target, loadGeneration)
                    proxy.frameTransport?.pauseLocalPlayback()
                    CastSessionEvents.update(target)
                    notifyDevices()
                    onResult(Result.success(Unit))
                } else {
                    CastingService.mediaFailed(target, loadGeneration)
                    CastSessionEvents.error("load_failed")
                    onResult(Result.failure(IllegalStateException("load_failed")))
                }
            }
        }
    }

    private fun observeTarget(target: CastTarget?) {
        if (observedTarget === target) return
        observedTarget?.removeListener(targetListener)
        observedTarget = target
        target?.addListener(targetListener)
    }

    private fun onGoogleCastSessionChanged() {
        val session = castContext?.sessionManager?.currentCastSession?.takeIf { it.isConnected }
        if (session == null) {
            notifyDevices()
            return
        }
        val pending = pendingGoogleCast ?: run {
            notifyDevices()
            return
        }
        val connectedName = session.castDevice?.friendlyName
        if (!matchesRouteName(pending.routeName, connectedName)) {
            notifyDevices()
            return
        }
        consumePendingGoogleCast()
        val target = (CastingService.target as? GoogleCastTarget)?.takeIf { it.matchesSession(session) }
            ?: GoogleCastTarget.fromSession(session, appContext)
        if (target == null) {
            CastSessionEvents.error("cast_session_unavailable")
            pending.onResult(Result.failure(IllegalStateException("cast_session_unavailable")))
            return
        }
        loadOnTarget(
            pending.generation,
            target,
            pending.request,
            pending.video,
            pending.userAgent,
            pending.onResult
        )
    }

    private fun consumePendingGoogleCast(): PendingGoogleCast? {
        pendingTimeout?.let { mainHandler.removeCallbacks(it) }
        pendingTimeout = null
        val current = pendingGoogleCast
        pendingGoogleCast = null
        return current
    }

    private fun cancelPendingGoogleCast() {
        consumePendingGoogleCast()
    }

    private fun ensureGoogleCast(activity: Activity?) {
        val existing = castContext
        if (existing != null) {
            attachCastListeners()
            attachCastRouteDiscovery()
            return
        }
        if (castInitializing || activity == null || activity.isFinishing || activity.isDestroyed) return
        if (!GoogleCastTarget.isAvailable(appContext)) return
        castInitializing = true
        GoogleCastTarget.initializeCastContext(
            activity,
            onSuccess = { context ->
                castInitializing = false
                castContext = context
                if (discovering || pendingGoogleCast != null) {
                    attachCastListeners()
                    attachCastRouteDiscovery()
                }
                notifyDevices()
            },
            onFailure = {
                castInitializing = false
                Log.w(TAG, "Google Cast context unavailable")
            }
        )
    }

    private fun attachCastListeners() {
        if (!castSessionListening && castContext != null) {
            runCatching {
                castContext?.sessionManager?.addSessionManagerListener(sessionListener, CastSession::class.java)
                castSessionListening = true
            }
        }
    }

    private fun detachCastListeners() {
        if (castSessionListening) {
            runCatching {
                castContext?.sessionManager?.removeSessionManagerListener(sessionListener, CastSession::class.java)
            }
            castSessionListening = false
        }
    }

    private fun attachCastRouteDiscovery() {
        val context = castContext ?: return
        val selector = runCatching { context.mergedSelector }.getOrNull() ?: return
        try {
            val router = mediaRouter ?: MediaRouter.getInstance(appContext).also { mediaRouter = it }
            if (!castRoutesRegistered) {
                router.addCallback(
                    selector,
                    routeCallback,
                    MediaRouter.CALLBACK_FLAG_REQUEST_DISCOVERY
                )
                castRoutesRegistered = true
            }
        } catch (error: Exception) {
            Log.w(TAG, "Google Cast route discovery failed: ${error.javaClass.simpleName}")
        }
    }

    private fun detachCastRouteDiscovery() {
        if (!castRoutesRegistered) return
        runCatching { mediaRouter?.removeCallback(routeCallback) }
        castRoutesRegistered = false
    }

    private fun googleCastRoutes(): List<MediaRouter.RouteInfo> {
        val router = mediaRouter ?: return emptyList()
        val selector = runCatching { castContext?.mergedSelector }.getOrNull() ?: return emptyList()
        return router.routes
            .filter { it.isEnabled && !it.isDefault && it.matchesSelector(selector) }
            .distinctBy { it.id }
    }

    private fun notifyDevices() {
        val snapshot = listDevices()
        mainHandler.post {
            listeners.forEach { it(snapshot) }
        }
    }

    fun release() {
        stopDiscovery(force = true)
        deviceDiscovery.removeOnDevicesChangedListener(discoveryListener)
        observeTarget(null)
    }

    companion object {
        private const val TAG = "CastLite-Direct"
        private const val GOOGLE_CAST_PREFIX = "gc:"
        private const val CONNECT_TIMEOUT_MS = 20_000L

        private fun targetId(target: CastTarget): String =
            "${target.protocol.name.lowercase()}:${target.name}"

        internal fun matchesRouteName(expectedName: String, actualName: String?): Boolean {
            if (actualName.isNullOrBlank()) return false
            return expectedName.trim().equals(actualName.trim(), ignoreCase = true)
        }
    }
}

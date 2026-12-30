import 'package:castlite_engine/castlite_engine.dart';
import 'package:ciney_core/core/platform/app_platform_services.dart';
import 'package:embed_media_observer/embed_media_observer.dart';
import 'mobile_announcements.dart';
import 'mobile_push_service.dart';
import 'notification_settings_screen.dart';

import '../features/auth/presentation/tv_pairing_scanner_screen.dart';

void configureMobileServices() {
  const casting = _NativeCastingSender();
  AppPlatformServices.current = AppPlatformServices(
    casting: casting,
    directCasting: casting,
    frameObserver: const _NativeFrameObserver(),
    scannerBuilder: (_) => const TvPairingScannerScreen(),
    announcements: MobileAnnouncements.instance,
    notificationSettingsBuilder: (_) => const NotificationSettingsScreen(),
    appWrapper: (_, child) => MobilePushHost(child: child),
    beforeSignOut: MobilePushService.instance.beforeSignOut,
  );
}

class _NativeCastingSender implements DirectCastingController {
  const _NativeCastingSender();

  @override
  Future<bool> isAvailable() => CastLiteEngine.isAvailable();

  @override
  Future<void> open(Map<String, Object?> request) =>
      CastLiteEngine.open(request);

  @override
  Stream<Map<String, dynamic>> get states => CastLiteEngine.states;

  @override
  Stream<List<CastDeviceInfo>> get devices => CastLiteEngine.devices.map(
    (list) => list
        .map(CastDeviceInfo.tryParse)
        .whereType<CastDeviceInfo>()
        .toList(growable: false),
  );

  @override
  Future<List<CastDeviceInfo>> startDiscovery() async =>
      (await CastLiteEngine.startDiscovery())
          .map(CastDeviceInfo.tryParse)
          .whereType<CastDeviceInfo>()
          .toList(growable: false);

  @override
  Future<void> stopDiscovery() => CastLiteEngine.stopDiscovery();

  @override
  Future<List<CastDeviceInfo>> getDevices() async =>
      (await CastLiteEngine.getDevices())
          .map(CastDeviceInfo.tryParse)
          .whereType<CastDeviceInfo>()
          .toList(growable: false);

  @override
  Future<Map<String, dynamic>> getState() => CastLiteEngine.getState();

  @override
  Future<bool> attachFrameObserver(int webViewId) =>
      CastLiteEngine.attachFrameObserver(webViewId);

  @override
  Future<void> detachFrameObserver(int webViewId) =>
      CastLiteEngine.detachFrameObserver(webViewId);

  @override
  Future<void> castDirect({
    required String deviceId,
    required Map<String, Object?> request,
    String? userAgent,
  }) => CastLiteEngine.castDirect(
    deviceId: deviceId,
    request: request,
    userAgent: userAgent,
  );

  @override
  Future<void> command(String action, {int? positionMs}) =>
      CastLiteEngine.command(action, positionMs: positionMs);
}

class _NativeFrameObserver implements MediaFrameObserver {
  const _NativeFrameObserver();

  @override
  Future<bool> install(int webViewId, String script) =>
      EmbedMediaObserver.install(webViewId, script);

  @override
  Future<void> remove(int webViewId) => EmbedMediaObserver.remove(webViewId);
}

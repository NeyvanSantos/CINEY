import 'package:flutter/widgets.dart';

/// Capacidades fornecidas pelo host. O núcleo não importa plugins de celular.
abstract interface class CastingSender {
  Future<bool> isAvailable();
  Future<void> open(Map<String, Object?> request);
}

/// Dispositivo descoberto na rede local para transmissão direta no player.
class CastDeviceInfo {
  const CastDeviceInfo({
    required this.id,
    required this.name,
    required this.protocol,
    this.connected = false,
  });

  final String id;
  final String name;
  final String protocol;
  final bool connected;

  static CastDeviceInfo? tryParse(Map<String, dynamic> data) {
    final id = data['id'];
    final name = data['name'];
    final protocol = data['protocol'];
    if (id is! String ||
        id.isEmpty ||
        name is! String ||
        name.isEmpty ||
        protocol is! String ||
        protocol.isEmpty) {
      return null;
    }
    return CastDeviceInfo(
      id: id,
      name: name,
      protocol: protocol,
      connected: data['connected'] == true,
    );
  }

  String get protocolLabel => switch (protocol) {
    'google_cast' => 'Google Cast',
    'dlna' => 'Smart TV (DLNA)',
    'roku' => 'Roku TV',
    'ciney_tv' => 'CiNey TV (Conta)',
    _ => protocol,
  };
}

/// Controle direto (headless) sem sair do player Flutter.
abstract interface class DirectCastingController implements CastingSender {
  Stream<Map<String, dynamic>> get states;
  Stream<List<CastDeviceInfo>> get devices;
  Future<List<CastDeviceInfo>> startDiscovery();
  Future<void> stopDiscovery();
  Future<List<CastDeviceInfo>> getDevices();
  Future<Map<String, dynamic>> getState();
  Future<bool> attachFrameObserver(int webViewId);
  Future<void> detachFrameObserver(int webViewId);
  Future<void> castDirect({
    required String deviceId,
    required Map<String, Object?> request,
    String? userAgent,
  });
  Future<void> command(String action, {int? positionMs});
}

abstract interface class MediaFrameObserver {
  Future<bool> install(int webViewId, String script);
  Future<void> remove(int webViewId);
}

abstract interface class AnnouncementPresenter {
  Future<void> initialize();
  Future<void> show({
    required int id,
    required String title,
    required String body,
  });
}

class AppPlatformServices {
  const AppPlatformServices({
    this.casting,
    this.directCasting,
    this.tvPlayback,
    this.frameObserver,
    this.scannerBuilder,
    this.announcements,
    this.notificationSettingsBuilder,
    this.appWrapper,
    this.beforeSignOut,
  });

  static AppPlatformServices current = const AppPlatformServices();

  final Future<Map<String, Object?>?> Function(
    Map<String, Object?> request,
    VoidCallback onReady,
  )?
  tvPlayback;
  final CastingSender? casting;
  final DirectCastingController? directCasting;
  final MediaFrameObserver? frameObserver;
  final WidgetBuilder? scannerBuilder;
  final AnnouncementPresenter? announcements;
  final WidgetBuilder? notificationSettingsBuilder;
  final Widget Function(BuildContext context, Widget child)? appWrapper;
  final Future<void> Function()? beforeSignOut;
}

class AppFrameObserver {
  static Future<bool> install(int webViewId, String script) async =>
      await AppPlatformServices.current.frameObserver?.install(
        webViewId,
        script,
      ) ??
      false;

  static Future<void> remove(int webViewId) async {
    await AppPlatformServices.current.frameObserver?.remove(webViewId);
  }
}

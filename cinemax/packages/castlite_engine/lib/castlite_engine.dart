import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// API interna: nenhuma URL ou credencial é enviada para outro aplicativo.
class CastLiteEngine {
  static const methods = MethodChannel('com.ciney/castlite');
  static const _events = EventChannel('com.ciney/castlite/events');
  static const _deviceEvents = EventChannel('com.ciney/castlite/devices');
  static final Stream<Map<String, dynamic>> states = _events
      .receiveBroadcastStream()
      .map((event) => Map<String, dynamic>.from(event as Map));
  static final Stream<List<Map<String, dynamic>>> devices = _deviceEvents
      .receiveBroadcastStream()
      .map(
        (event) => (event as List<dynamic>? ?? const [])
            .whereType<Map>()
            .map((entry) => Map<String, dynamic>.from(entry))
            .toList(growable: false),
      );

  static bool get supportsPlatform =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<bool> isAvailable() async =>
      supportsPlatform &&
      await methods.invokeMethod<bool>('isAvailable') == true;

  static Future<void> open(Map<String, Object?> request) async {
    if (!supportsPlatform) {
      throw UnsupportedError('Transmissão disponível no Android.');
    }
    await methods.invokeMethod<void>('open', request);
  }

  static Future<List<Map<String, dynamic>>> startDiscovery() async {
    if (!supportsPlatform) return const [];
    final raw = await methods.invokeListMethod<dynamic>('startDiscovery');
    return (raw ?? const [])
        .whereType<Map>()
        .map((entry) => Map<String, dynamic>.from(entry))
        .toList(growable: false);
  }

  static Future<void> stopDiscovery() async {
    if (!supportsPlatform) return;
    await methods.invokeMethod<void>('stopDiscovery');
  }

  static Future<List<Map<String, dynamic>>> getDevices() async {
    if (!supportsPlatform) return const [];
    final raw = await methods.invokeListMethod<dynamic>('getDevices');
    return (raw ?? const [])
        .whereType<Map>()
        .map((entry) => Map<String, dynamic>.from(entry))
        .toList(growable: false);
  }

  static Future<bool> attachFrameObserver(int webViewId) async {
    if (!supportsPlatform) return false;
    return await methods.invokeMethod<bool>('attachFrameObserver', {
          'webViewId': webViewId,
        }) ==
        true;
  }

  static Future<void> detachFrameObserver(int webViewId) async {
    if (!supportsPlatform) return;
    await methods.invokeMethod<void>('detachFrameObserver', {
      'webViewId': webViewId,
    });
  }

  static Future<void> castDirect({
    required String deviceId,
    required Map<String, Object?> request,
    String? userAgent,
  }) async {
    if (deviceId.trim().isEmpty) {
      throw ArgumentError('Dispositivo de transmissão inválido.');
    }
    if (!supportsPlatform) {
      throw UnsupportedError('Transmissão disponível no Android.');
    }
    await methods.invokeMethod<void>('castDirect', {
      'deviceId': deviceId,
      'request': request,
      'userAgent': ?userAgent,
    });
  }

  static Future<Map<String, dynamic>> getState() async {
    if (!supportsPlatform) return const {'state': 'unavailable'};
    final state = await methods.invokeMapMethod<String, dynamic>('getState');
    return state ?? const {'state': 'idle'};
  }

  static Future<void> command(String action, {int? positionMs}) async {
    const actions = {'play', 'pause', 'stop', 'seek', 'showControls'};
    if (!actions.contains(action) ||
        (action == 'seek' && (positionMs == null || positionMs < 0))) {
      throw ArgumentError('Comando de transmissão inválido.');
    }
    if (!supportsPlatform) return;
    await methods.invokeMethod<void>(action, {'positionMs': ?positionMs});
  }
}

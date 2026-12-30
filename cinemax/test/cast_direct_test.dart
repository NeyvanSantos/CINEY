import 'dart:convert';

import 'package:cinemax/mobile/mobile_services.dart';
import 'package:castlite_engine/castlite_engine.dart';
import 'package:ciney_core/core/platform/app_platform_services.dart';
import 'package:ciney_core/features/player/presentation/widgets/cast_control_sheet.dart';
import 'package:ciney_core/features/player/services/cast_media_candidate.dart';
import 'package:ciney_core/features/player/services/castlite_bridge_service.dart';
import 'package:ciney_core/plugin_engine/models/stream_source.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const provider = StreamSource(
    url: 'https://superflixapi.quest/filme/27205',
    quality: 'Auto',
    server: 'SuperFlix',
    isEmbed: true,
    isDirect: false,
    audioType: AudioType.dubbed,
    priority: 1,
  );

  setUp(configureMobileServices);

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(CastLiteEngine.methods, null);
  });

  group('CastMediaCandidate', () {
    test('parseia HLS válido, filtra cabeçalhos inseguros e cria fonte direta', () {
      final raw = jsonEncode({
        'event': 'castMedia',
        'url': 'https://cdn.example/master.m3u8?token=abc',
        'mimeType': 'application/vnd.apple.mpegurl',
        'referer': 'https://player.example/embed/1',
        'headers': {
          'Authorization': 'Bearer 123',
          'x-custom': 'ok',
          'Cookie': 'should-be-dropped',
          'x-bad': 'line1\nline2',
        },
      });
      final candidate = CastMediaCandidate.tryParse(raw);
      expect(candidate, isNotNull);
      expect(candidate!.isM3U8, isTrue);
      final source = candidate.toDirectSource(provider);
      expect(source.isEmbed, isFalse);
      expect(source.isDirect, isTrue);
      expect(source.isM3U8, isTrue);
      expect(source.server, 'SuperFlix');
      expect(source.audioType, AudioType.dubbed);
      expect(source.headers?['Referer'], 'https://player.example/embed/1');
      expect(source.headers?['Origin'], 'https://player.example');
      expect(source.headers?['authorization'], 'Bearer 123');
      expect(source.headers?['x-custom'], 'ok');
      expect(source.headers?.containsKey('cookie'), isFalse);
      expect(source.headers?.containsKey('x-bad'), isFalse);
    });

    test('rejeita URLs não HTTP ou com credenciais embutidas', () {
      expect(
        CastMediaCandidate.tryParse(
          jsonEncode({
            'event': 'castMedia',
            'url': 'blob:https://player.example/abc',
            'referer': 'https://player.example/',
            'mimeType': 'video/mp4',
          }),
        ),
        isNull,
      );
      expect(
        CastMediaCandidate.tryParse(
          jsonEncode({
            'event': 'castMedia',
            'url': 'https://user:pass@cdn.example/video.mp4',
            'referer': 'https://player.example/',
            'mimeType': 'video/mp4',
          }),
        ),
        isNull,
      );
    });
  });

  test('CastDeviceInfo valida formato e rótulo de protocolo', () {
    final device = CastDeviceInfo.tryParse({
      'id': 'dlna:TV Sala',
      'name': 'TV Sala',
      'protocol': 'dlna',
      'connected': true,
    });
    expect(device, isNotNull);
    expect(device!.protocolLabel, 'Smart TV (DLNA)');
    expect(device.connected, isTrue);
    expect(CastDeviceInfo.tryParse({'id': '', 'name': 'X', 'protocol': 'dlna'}), isNull);
  });

  testWidgets(
    'castDirect envia comando headless com deviceId, request e userAgent',
    (tester) async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(CastLiteEngine.methods, (call) async {
            calls.add(call);
            if (call.method == 'isAvailable') return true;
            return null;
          });
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                context = ctx;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      final directSource = CastMediaCandidate.tryParse(
        jsonEncode({
          'event': 'castMedia',
          'url': 'https://cdn.example/video.mp4',
          'mimeType': 'video/mp4',
          'referer': 'https://player.example/watch',
        }),
      )!.toDirectSource(provider);

      final error = await CastLiteBridgeService.castDirect(
        context: context,
        deviceId: 'gc:route_1',
        source: directSource,
        sources: [provider],
        title: 'A Origem',
        posterUrl: '',
        resumePositionMs: 45000,
        userAgent: 'CiNey-Test-UA',
      );
      expect(error, isNull);
      expect(calls.map((c) => c.method), ['isAvailable', 'castDirect']);
      final args = Map<String, dynamic>.from(calls.last.arguments as Map);
      expect(args['deviceId'], 'gc:route_1');
      expect(args['userAgent'], 'CiNey-Test-UA');
      final request = Map<String, dynamic>.from(args['request'] as Map);
      expect(request['positionMs'], 45000);
      expect(request['title'], 'A Origem');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'castDirect mapeia código PlatformException em mensagem amigável',
    (tester) async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(CastLiteEngine.methods, (call) async {
            if (call.method == 'isAvailable') return true;
            throw PlatformException(code: 'connect_timeout');
          });
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) {
                context = ctx;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      final directSource = CastMediaCandidate.tryParse(
        jsonEncode({
          'event': 'castMedia',
          'url': 'https://cdn.example/video.mp4',
          'mimeType': 'video/mp4',
          'referer': 'https://player.example/watch',
        }),
      )!.toDirectSource(provider);

      final error = await CastLiteBridgeService.castDirect(
        context: context,
        deviceId: 'gc:route_1',
        source: directSource,
        sources: [directSource],
        title: 'A Origem',
        posterUrl: '',
      );
      expect(error, contains('Tempo esgotado'));
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets('CastControlSheet exibe controles, erro de comando e mensagem específica', (tester) async {
    final devices = ValueNotifier<List<CastDeviceInfo>>(const [
      CastDeviceInfo(id: 'dlna:Sala', name: 'TV Sala', protocol: 'dlna'),
    ]);
    final state = ValueNotifier<Map<String, dynamic>>({
      'state': 'playing',
      'deviceName': 'TV Sala',
      'positionMs': 65000,
      'durationMs': 125000,
      'quality': 'resolution=1280x720 bandwidth=1792kbps',
    });
    final ready = ValueNotifier<bool>(true);
    addTearDown(() {
      devices.dispose();
      state.dispose();
      ready.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CastControlSheet(
            title: 'A Origem',
            devices: devices,
            castState: state,
            mediaReady: ready,
            hasCineyTvAccount: true,
            onRefresh: () async {},
            onSelectDevice: (_) async => 'TV recusou o vídeo.',
            onSendToCineyTv: () async => true,
            onOpenAssistedMode: () async {},
            onCommand: (action, {positionMs}) async {
              if (action == 'seek') {
                throw PlatformException(code: 'source_access_denied');
              }
            },
          ),
        ),
      ),
    );

    expect(find.text('Vídeo pronto — toque na TV para transmitir direto.'), findsOneWidget);
    expect(find.text('01:05 / 02:05'), findsOneWidget);
    expect(find.text('Qualidade solicitada: 720p • 1.8 Mbps'), findsOneWidget);
    expect(find.text('CiNey TV (esta conta)'), findsOneWidget);
    expect(CastControlSheet.formatQuality('resolution=1920x1080 bandwidth=4200kbps'), '1080p • 4.2 Mbps');
    expect(CastControlSheet.formatQuality('resolution=unknown bandwidth=850kbps'), '850 kbps');
    expect(CastControlSheet.formatQuality('invalid'), isNull);

    await tester.tap(find.byTooltip('Voltar 10s'));
    await tester.pump();
    expect(find.text('Reabra a fonte ou troque de servidor para continuar.'), findsOneWidget);

    await tester.tap(find.text('TV Sala').last);
    await tester.pumpAndSettle();
    expect(find.text('TV recusou o vídeo.'), findsOneWidget);

    state.value = {'state': 'resolving', 'deviceName': 'tv ney', 'positionMs': 0, 'durationMs': 0};
    await tester.pump();
    expect(find.text('Conectando a tv ney...'), findsOneWidget);
    expect(find.text('TV conectada'), findsNothing);
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, Icons.play_arrow_rounded)).onPressed, isNull);
  });
}

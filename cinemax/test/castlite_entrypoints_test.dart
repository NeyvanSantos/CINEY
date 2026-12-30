import 'package:cinemax/mobile/mobile_services.dart';
import 'package:cinemax/features/auth/services/account_repository.dart';
import 'package:cinemax/features/details/presentation/details_screen.dart';
import 'package:cinemax/features/details/presentation/widgets/server_selection_sheet.dart';
import 'package:cinemax/plugin_engine/manager/plugin_manager.dart';
import 'package:cinemax/plugin_engine/models/content_item.dart';
import 'package:cinemax/plugin_engine/models/stream_source.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_accounts.dart';

const _series = ContentDetail(
  id: 'tmdb_1_series',
  title: 'Série',
  posterUrl: '',
  type: ContentType.series,
  pluginId: 'test',
);

class _Catalog extends PluginManager {
  @override
  Future<ContentDetail?> getDetail(String contentId, String pluginId) async =>
      _series;

  @override
  Future<List<ContentItem>> getEpisodes(
    String contentId,
    String pluginId,
    int season,
  ) async => [
    ContentItem(
      id: 'ep9',
      title: 'Nono episódio',
      posterUrl: '',
      type: ContentType.series,
      pluginId: pluginId,
      episodeNumber: 9,
    ),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(configureMobileServices);
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  Future<void> pump(WidgetTester tester, Widget home) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final accounts = FakeAccounts();
    addTearDown(accounts.changes.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountRepositoryProvider.overrideWithValue(accounts),
          pluginManagerProvider.overrideWith((ref) => _Catalog()),
        ],
        child: MaterialApp(
          locale: const Locale('pt', 'BR'),
          supportedLocales: const [Locale('pt', 'BR')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: home,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'detalhes não exibe opções de transmitir antes de iniciar o player',
    (tester) async {
      await pump(
        tester,
        const DetailsScreen(
          contentId: 'tmdb_1_series',
          pluginId: 'test',
          initialDetail: _series,
        ),
      );
      expect(find.byKey(const ValueKey('details-cast-link')), findsNothing);
      expect(find.byKey(const ValueKey('cast-episode-9')), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'seletor de servidores não exibe ação de transmitir antes do player',
    (tester) async {
      const sources = [
        StreamSource(
          url: 'https://media.example/a.mp4',
          quality: 'Auto',
          server: 'A',
        ),
        StreamSource(
          url: 'https://media.example/b.mp4',
          quality: 'Auto',
          server: 'B',
        ),
      ];
      await pump(
        tester,
        Scaffold(
          body: ServerSelectionSheet(
            item: _series,
            sources: sources,
            isTv: false,
            onSelect: (_) {},
            season: 2,
            episode: 9,
          ),
        ),
      );
      expect(find.byTooltip('Transmitir este servidor para TV'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );
}

import 'package:ciney_core/features/details/presentation/details_screen.dart';
import 'package:ciney_core/plugin_engine/manager/plugin_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cinemax/features/auth/services/account_repository.dart';
import 'support/fake_accounts.dart';

void main() {
  testWidgets('detalhes não exibe botão Transmitir mesmo em fonte direta', (
    tester,
  ) async {
    final accounts = FakeAccounts();
    addTearDown(accounts.changes.close);
    await tester.binding.setSurfaceSize(const Size(1280, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          pluginManagerProvider.overrideWith((ref) => PluginManager()),
          accountRepositoryProvider.overrideWithValue(accounts),
        ],
        child: const MaterialApp(
          home: DetailsScreen(
            contentId: 'ia_sita_sings',
            pluginId: 'org.archive.publicdomain',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('details-cast-link')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}

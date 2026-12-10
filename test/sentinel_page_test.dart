import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:slash/core/storage/prefs.dart';
import 'package:slash/core/storage/vault.dart';
import 'package:slash/design/design.dart';
import 'package:slash/features/ops/sentinel_page.dart';

void main() {
  testWidgets('coding-agent setup stays folded until asked for', (tester) async {
    SharedPreferences.setMockInitialValues({
      PrefKeys.servers: '[{"id":"s1","name":"web","host":"10.0.0.5","username":"ops"}]',
    });
    final prefs = await Prefs.open();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [prefsProvider.overrideWithValue(prefs), vaultProvider.overrideWithValue(MemoryVault())],
        child: MaterialApp(
          theme: SlashTheme.dark(),
          home: const Scaffold(body: SingleChildScrollView(child: SentinelMcpSection(serverId: 's1'))),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Give Claude Code, Codex or Gemini CLI this server as tools'), findsOneWidget);
    expect(find.text('allow commands'), findsNothing);

    await tester.tap(find.text('Give Claude Code, Codex or Gemini CLI this server as tools'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('allow commands'), findsOneWidget);
    expect(find.textContaining('ops@10.0.0.5'), findsWidgets);
  });
}

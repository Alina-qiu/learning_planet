import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/io_client.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/data/family_repository.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'package:learning_planet/features/worksheets/data/worksheet_repository.dart';
import 'package:learning_planet/features/worksheets/presentation/worksheet_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _RealHttp extends HttpOverrides {}

void main() {
  LiveTestWidgetsFlutterBinding().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  final config =
      jsonDecode(Platform.environment['LP_WORKSHEET_CONFIG']!)
          as Map<String, dynamic>;
  final url = Uri.parse(config['url'] as String);
  if (url.scheme != 'http' || url.host != '127.0.0.1') {
    throw StateError('Disposable loopback backend required');
  }
  final family = config['family'] as String, child = config['child'] as String;
  final title = config['standaloneTitle'] as String;
  final sheet = config['standalone'] as String;

  Future<SupabaseClient> login(String name) async {
    final client = SupabaseClient(
      url.toString(),
      config['anon'] as String,
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      httpClient: IOClient(
        HttpOverrides.runWithHttpOverrides(() => HttpClient(), _RealHttp()),
      ),
    );
    addTearDown(client.dispose);
    await client.auth.recoverSession(jsonEncode(config[name]));
    return client;
  }

  testWidgets('a reopened history recovers only its single-PDF cleanup', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(900, 1500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final owner = await login('owner');
    final repository = SupabaseWorksheetRepository(owner);
    final directory = SupabaseFamilyRepository(owner);
    final pin = await directory.verifyParentPin(familyId: family, pin: '2468');
    expect(pin.verified, isTrue);
    final families = await directory.loadFamilies();
    final container = ProviderContainer(
      overrides: [
        taskRepositoryProvider.overrideWithValue(SupabaseTaskRepository(owner)),
        authAccountIdProvider.overrideWithValue(owner.auth.currentUser!.id),
        familiesProvider.overrideWith((_) async => families),
        activeParentFamilyProvider.overrideWithValue(family),
        parentAuthorizedUntilProvider.overrideWith((_) => pin.authorizedUntil),
        selectedChildIdProvider.overrideWith((_) => child),
      ],
    );
    addTearDown(container.dispose);
    await container.read(familiesProvider.future);

    Future<void> waitFor(Finder finder) async {
      final watch = Stopwatch()..start();
      while (finder.evaluate().isEmpty &&
          watch.elapsed < const Duration(seconds: 15)) {
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(finder, findsWidgets);
    }

    Future<void> openHistory() async {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: WorksheetScreen(childId: child, familyId: family),
          ),
        ),
      );
      await tester.tap(find.text('生成历史'));
      await tester.pumpAndSettle();
      await waitFor(find.text(title));
    }

    Finder action(String name, String text) => find.descendant(
      of: find.ancestor(of: find.text(name), matching: find.byType(Card)),
      matching: find.text(text),
    );
    Future<String> status() async =>
        (await repository.history(
              child,
            )).singleWhere((row) => row['id'] == sheet)['status']
            as String;

    await openHistory();
    await tester.tap(action(title, '永久删除 PDF'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认永久删除'));
    await waitFor(action(title, '查询 / 重试清理'));
    expect(await status(), 'deleting');
    final colleague = SupabaseWorksheetRepository(await login('colleague'));
    expect(
      await colleague.cleanup(child, sheet),
      WorksheetCleanupResult.otherParent,
    );
    final unrelated = SupabaseWorksheetRepository(await login('other'));
    await expectLater(unrelated.cleanup(child, sheet), throwsStateError);
    expect(
      await repository.cleanup(child, config['batchWorksheet'] as String),
      WorksheetCleanupResult.relatedCleanup,
    );
    expect(await status(), 'deleting');
    // Unmounting discards all ephemeral dialog state and request keys.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await openHistory();
    final deletedRows = find.textContaining('已删除 ·').evaluate().length;
    await tester.tap(action(title, '查询 / 重试清理'));
    await tester.pumpAndSettle();
    final watch = Stopwatch()..start();
    while (await status() == 'deleting' &&
        watch.elapsed < const Duration(seconds: 15)) {
      await tester.pump(const Duration(milliseconds: 80));
    }
    final finalStatus = await status();
    if (finalStatus != 'deleted') {
      final jobs = await owner
          .from('cleanup_jobs')
          .select('scope,status,attempts,error_code')
          .contains('worksheet_ids', [sheet]);
      fail('Worksheet still $finalStatus after recovery: $jobs');
    }
    expect(
      await repository.cleanup(child, sheet),
      WorksheetCleanupResult.completed,
    );
    await tester.tap(find.byTooltip('刷新生成历史'));
    await waitFor(find.textContaining('已删除 ·'));
    final refresh = Stopwatch()..start();
    while (find.textContaining('已删除 ·').evaluate().length <= deletedRows &&
        refresh.elapsed < const Duration(seconds: 10)) {
      await tester.pump(const Duration(milliseconds: 80));
    }
    expect(find.text(title), findsNothing);
    expect(find.textContaining('已删除 ·'), findsNWidgets(deletedRows + 1));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}

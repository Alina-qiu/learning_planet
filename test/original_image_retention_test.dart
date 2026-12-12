import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/data_management/data/original_image_retention.dart';
import 'package:learning_planet/features/data_management/presentation/original_image_retention_screen.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class _Repo extends Fake implements OriginalImageRetentionRepository {
  OriginalImageRetention policy = const OriginalImageRetention(
    'family',
    null,
    0,
    true,
  );
  final writes = <int?>[];
  bool fail = false;
  bool conflict = false;
  @override
  Future<OriginalImageRetention> load(String family) async => policy;
  @override
  Future<OriginalImageRetention> save(
    OriginalImageRetention previous,
    int? days,
  ) async {
    expect(previous, same(policy));
    writes.add(days);
    if (conflict) {
      policy = const OriginalImageRetention('family', 365, 1, true);
      throw const PostgrestException(message: 'stale policy', code: 'PT409');
    }
    policy = OriginalImageRetention(
      previous.familyId,
      days,
      previous.version + 1,
      true,
    );
    if (fail) throw TimeoutException('lost receipt');
    return policy;
  }
}

Future<ProviderContainer> _show(WidgetTester tester, _Repo repo) async {
  final container = ProviderContainer(
    overrides: [
      authAccountIdProvider.overrideWithValue('parent'),
      parentModeProvider.overrideWith((_) => true),
      parentFamilyIdProvider.overrideWith((_) => 'family'),
      parentAuthorizedUntilProvider.overrideWith(
        (_) => DateTime.now().add(const Duration(hours: 1)),
      ),
      originalImageRetentionRepositoryProvider.overrideWithValue(repo),
    ],
  );
  addTearDown(container.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(
        home: OriginalImageRetentionScreen(familyId: 'family'),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return container;
}

Future<void> _tap(WidgetTester tester, String label) async {
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester, String label) async {
  await tester.tap(find.byType(DropdownButtonFormField<int>));
  await tester.pumpAndSettle();
  await _tap(tester, label);
}

void main() {
  testWidgets(
    'the default is indefinite and shortening requires confirmation',
    (tester) async {
      final repo = _Repo();
      await _show(tester, repo);
      expect(find.text('长期保存'), findsOneWidget);
      await _choose(tester, '30 天');
      await _tap(tester, '保存原图设置');
      await _tap(tester, '取消');
      expect(repo.writes, isEmpty);
      await _tap(tester, '保存原图设置');
      await _tap(tester, '确认缩短');
      expect(repo.writes, [30]);
      await _choose(tester, '长期保存');
      await _tap(tester, '保存原图设置');
      expect(repo.writes, [30, null]);
    },
  );

  testWidgets('regular parents can read the setting without changing it', (
    tester,
  ) async {
    final repo = _Repo()
      ..policy = const OriginalImageRetention('family', 90, 2, false);
    await _show(tester, repo);
    expect(find.text('90 天'), findsOneWidget);
    expect(find.text('保存原图设置'), findsNothing);
  });

  testWidgets('a lost response requires a read before another change', (
    tester,
  ) async {
    final repo = _Repo()..fail = true;
    await _show(tester, repo);
    await _choose(tester, '365 天');
    await _tap(tester, '保存原图设置');
    await _tap(tester, '确认缩短');
    expect(find.textContaining('保存结果待核对'), findsOneWidget);
    expect(find.text('保存原图设置'), findsNothing);
    await _tap(tester, '刷新原图设置');
    expect(find.text('365 天'), findsOneWidget);
    expect(repo.writes, [365]);
  });

  testWidgets(
    'a stale change reloads the policy set by the other administrator',
    (tester) async {
      final repo = _Repo()..conflict = true;
      await _show(tester, repo);
      await _choose(tester, '90 天');
      await _tap(tester, '保存原图设置');
      await _tap(tester, '确认缩短');
      expect(find.textContaining('其他家长已修改'), findsOneWidget);
      await _tap(tester, '刷新原图设置');
      expect(find.text('365 天'), findsOneWidget);
      expect(repo.writes, [90]);
    },
  );

  testWidgets(
    'a confirmation opened before authorization changes cannot write',
    (tester) async {
      final repo = _Repo();
      final container = await _show(tester, repo);
      await _choose(tester, '90 天');
      await _tap(tester, '保存原图设置');
      container.read(parentAuthorizationRevisionProvider.notifier).state++;
      await tester.pump();
      await _tap(tester, '确认缩短');
      expect(repo.writes, isEmpty);
      expect(find.textContaining('重新验证家长 PIN'), findsOneWidget);
    },
  );

  test(
    'the RPC sends the family and version and checks a returned policy',
    () async {
      var returnedFamily = 'family';
      final calls = <http.Request>[];
      final client = SupabaseClient(
        'https://example.test',
        'local-key',
        httpClient: MockClient((request) async {
          calls.add(request);
          final write = request.url.path.endsWith(
            '/set_original_image_retention',
          );
          return http.Response(
            jsonEncode({
              'family_id': returnedFamily,
              'version': write ? 4 : 3,
              'retention_days': write ? null : 30,
              'can_edit': true,
            }),
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }),
      );
      addTearDown(client.dispose);
      final repo = OriginalImageRetentionRepository(client);
      final policy = await repo.load('family');
      expect(policy.days, 30);
      expect((await repo.save(policy, null)).days, isNull);
      expect(calls.first.url.path, endsWith('/get_original_image_retention'));
      expect(jsonDecode(calls.last.body), {
        'target_family_id': 'family',
        'retention_days': null,
        'expected_version': 3,
      });
      returnedFamily = 'sibling-family';
      await expectLater(repo.load('family'), throwsFormatException);
    },
  );
}

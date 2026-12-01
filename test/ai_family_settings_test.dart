import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/features/ai/data/ai_repository.dart';
import 'package:learning_planet/features/ai/presentation/ai_settings_screen.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Map<String, dynamic> _policy(int requests) => {
  'enabled': false,
  'available': true,
  'can_manage': true,
  'version': 2,
  'monthly_limit': 100,
  'budget_cents': 10000,
  'retention_days': 7,
  'requests': requests,
  'reserved_cents': 0,
  'reserve_cents': 100,
};

class _SettingsRepo implements AiRepository {
  final reads = <String>[];
  Map<String, dynamic>? saved;
  Future<Map<String, dynamic>> Function(String) read = (id) async =>
      _policy(id == 'first' ? 11 : 22);
  Completer<Map<String, dynamic>>? saving;

  @override
  Future<Map<String, dynamic>> settings(String familyId) {
    reads.add(familyId);
    return read(familyId);
  }

  @override
  Future<Map<String, dynamic>> updateSettings(
    String familyId,
    int version,
    Map<String, dynamic> changes,
  ) {
    saved = changes;
    return saving?.future ?? read(familyId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final _family = StateProvider<String>((ref) => 'first');
final _account = StateProvider<String>((ref) => 'parent-1');
final _clock = StateProvider<DateTime>((ref) => DateTime.utc(2026));
final _expires = DateTime.utc(2026, 1, 1, 0, 5);

ProviderContainer _container(_SettingsRepo repo) {
  final container = ProviderContainer(
    overrides: [
      aiRepositoryProvider.overrideWithValue(repo),
      parentAuthorizedUntilProvider.overrideWith((ref) => _expires),
      parentAuthorizationNowProvider.overrideWith(
        (ref) =>
            () => ref.read(_clock),
      ),
      activeParentFamilyProvider.overrideWith((ref) => ref.watch(_family)),
      authAccountIdProvider.overrideWith((ref) => ref.watch(_account)),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

Widget _app(ProviderContainer container, [String family = 'first']) =>
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(home: AiSettingsScreen(familyId: family)),
    );

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pump();
}

void main() {
  testWidgets('a late first household read cannot replace the next household', (
    tester,
  ) async {
    final repo = _SettingsRepo();
    final lateRead = Completer<Map<String, dynamic>>();
    repo.read = (id) =>
        id == 'first' ? lateRead.future : Future.value(_policy(22));
    final container = _container(repo);
    await tester.pumpWidget(_app(container));
    await tester.pump();
    container.read(_family.notifier).state = 'second';
    await tester.pumpWidget(_app(container, 'second'));
    lateRead.complete(_policy(11));
    await tester.pumpAndSettle();
    expect(repo.reads, ['first', 'second']);
    expect(find.textContaining('已用 22 次'), findsOneWidget);
    expect(find.textContaining('已用 11 次'), findsNothing);
  });

  for (final change in ['PIN', 'account', 'sign-out', 'expiry']) {
    testWidgets('delayed save is hidden after $change changes', (tester) async {
      final repo = _SettingsRepo()..saving = Completer();
      final container = _container(repo);
      await tester.pumpWidget(_app(container));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('保存设置'));
      expect(repo.saved, isNotNull);
      switch (change) {
        case 'PIN':
          container.read(parentAuthorizationRevisionProvider.notifier).state++;
        case 'account':
          container.read(_account.notifier).state = 'parent-2';
        case 'sign-out':
          container.read(signingOutProvider.notifier).state = true;
        case 'expiry':
          container.read(_clock.notifier).state = _expires;
      }
      repo.saving!.complete(_policy(91));
      await tester.pumpAndSettle();
      expect(find.textContaining('重新验证 PIN'), findsOneWidget);
      expect(find.textContaining('已用 91 次'), findsNothing);
      expect(find.text('AI 设置已保存'), findsNothing);
      expect(find.text('保存设置'), findsNothing);
    });
  }

  testWidgets('refresh can recover offline but a denied refresh hides usage', (
    tester,
  ) async {
    final repo = _SettingsRepo();
    await tester.pumpWidget(_app(_container(repo)));
    await tester.pumpAndSettle();
    repo.read = (_) async => throw TimeoutException('offline');
    await _tap(tester, find.text('刷新设置'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已用 11 次'), findsOneWidget);
    expect(find.text('刷新设置'), findsOneWidget);
    repo.read = (_) async =>
        throw const PostgrestException(message: 'denied', code: '42501');
    await _tap(tester, find.text('刷新设置'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已用 11 次'), findsNothing);
    expect(find.text('保存设置'), findsNothing);
    expect(find.textContaining('重新验证 PIN'), findsOneWidget);
  });

  testWidgets('a family can save one request and one yuan with AI still off', (
    tester,
  ) async {
    final repo = _SettingsRepo();
    await tester.pumpWidget(_app(_container(repo)));
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(const ValueKey('limit-100')));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('1 次').last);
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(const ValueKey('budget-10000')));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('¥1.0').last);
    await tester.pumpAndSettle();
    await _tap(tester, find.text('保存设置'));
    expect(repo.saved, containsPair('enabled', false));
    expect(repo.saved, containsPair('monthly_limit', 1));
    expect(repo.saved, containsPair('budget_cents', 100));
  });
}

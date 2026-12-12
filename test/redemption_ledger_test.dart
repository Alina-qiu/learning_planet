import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/economy/data/economy_repository.dart';
import 'package:learning_planet/features/economy/domain/redemption_ledger_details.dart';
import 'package:learning_planet/features/economy/presentation/economy_screen.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'economy_test.dart' show FakeEconomy;
import 'economy_snapshots_test.dart' show EconomyHarness;
import 'support/mock_supabase.dart';

const at = '2026-12-02T03:00:00Z';
Map<String, dynamic> entry(String id, {bool title = true}) => {
  'id': id,
  'child_id': 'child',
  'created_at': at,
  'source_type': 'redemption_freeze',
  'source_id': 'request-$id',
  'asset_type': 'coin',
  'amount': -20,
  'frozen_delta': 20,
  if (title) 'reward_title': id == 'B' ? '去公园' : '看电影',
};
Map<String, dynamic> request(String id) => {
  'id': 'request-$id',
  'child_id': 'child',
  'reward_title': id == 'B' ? '去公园' : '看电影',
  'created_at': at,
  'status': 'fulfilled',
  'fulfilled_at': at,
  'frozen_amount': 20,
  'reward_rules': '申请时规则 $id',
  'decision_reason': '已履约 $id',
};

class LedgerFake extends FakeEconomy implements RedemptionLedgerRepository {
  bool offline = false;
  Object? error;
  int live = 0, cached = 0;
  Completer<RedemptionLedgerDetails>? pending;
  @override
  Future<Map<String, dynamic>> load(String childId, String familyId) async => {
    ...await super.load(childId, familyId),
    'offline': offline,
    'fetched_at': at,
    'family_timezone': 'Asia/Shanghai',
    'ledger': [entry('B'), entry('A', title: false)],
    'redemptions': [request('A')],
  };
  @override
  Future<RedemptionLedgerDetails> redemptionDetails(
    String child,
    String family,
    String id,
    String? sourceId,
  ) async {
    live++;
    if (error != null) throw error!;
    return pending?.future ??
        Future.value(
          RedemptionLedgerDetails.fromRows(
            entry: entry(id),
            redemption: request(id),
            entryId: id,
            child: child,
            sourceId: sourceId,
            timezone: 'Asia/Shanghai',
          ),
        );
  }

  @override
  Future<RedemptionLedgerDetails> cachedRedemptionDetails(
    String child,
    String family,
    String id,
    String? sourceId,
  ) async {
    cached++;
    return RedemptionLedgerDetails.fromRows(
      entry: entry(id),
      redemption: id == 'A' ? request(id) : null,
      entryId: id,
      child: child,
      sourceId: sourceId,
      timezone: 'Asia/Shanghai',
      cachedAt: at,
    );
  }
}

void main() {
  Future<StateController<String?>> mount(
    WidgetTester tester,
    LedgerFake repo, {
    ValueNotifier<String>? child,
  }) async {
    final mode = StateProvider<String?>((ref) => 'family');
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeParentFamilyProvider.overrideWith((ref) => ref.watch(mode)),
          taskRepositoryProvider.overrideWithValue(
            const UnconfiguredTaskRepository(),
          ),
          economyRepositoryProvider.overrideWithValue(repo),
        ],
        child: MaterialApp(
          home: child == null
              ? const EconomyScreen(
                  childId: 'child',
                  familyId: 'family',
                  initialTab: 2,
                )
              : ValueListenableBuilder<String>(
                  valueListenable: child,
                  builder: (_, id, _) => EconomyScreen(
                    childId: id,
                    familyId: 'family',
                    initialTab: 2,
                  ),
                ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(EconomyScreen)),
    ).read(mode.notifier);
  }

  Future<void> tapLedger(WidgetTester tester, String id) async {
    final selected = find.byKey(ValueKey('ledger:$id'));
    await tester.ensureVisible(selected);
    await tester.tap(selected);
    await tester.pumpAndSettle();
  }

  testWidgets(
    'same-minute equal charges open the chosen request beyond the redemption first page',
    (tester) async {
      final repo = LedgerFake();
      final mode = await mount(tester, repo);
      expect(find.textContaining('兑换申请冻结 · 去公园'), findsOneWidget);
      expect(find.textContaining('兑换申请冻结 · 看电影'), findsOneWidget);
      await tapLedger(tester, 'B');
      expect(find.text('去公园'), findsOneWidget);
      expect(find.textContaining('申请时规则 B'), findsOneWidget);
      expect(find.textContaining('request-B'), findsOneWidget);
      expect(repo.live, 1);
      mode.state = null;
      await tester.pumpAndSettle();
      expect(find.text('兑换流水明细'), findsNothing);
      expect(
        tester.widget<ListTile>(find.byKey(const ValueKey('ledger:B'))).onTap,
        isNull,
      );
      expect(repo.calls, isEmpty);
    },
  );
  testWidgets(
    'switching children closes a pending source and discards its late reply',
    (tester) async {
      final repo = LedgerFake()..pending = Completer<RedemptionLedgerDetails>();
      final selected = ValueNotifier('child');
      addTearDown(selected.dispose);
      await mount(tester, repo, child: selected);
      final tile = find.byKey(const ValueKey('ledger:B'));
      await tester.ensureVisible(tile);
      await tester.tap(tile);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(repo.live, 1);
      selected.value = 'sibling';
      await tester.pumpAndSettle();
      expect(find.text('兑换流水明细'), findsNothing);
      repo.pending!.complete(
        RedemptionLedgerDetails.fromRows(
          entry: entry('B'),
          redemption: request('B'),
          entryId: 'B',
          child: 'child',
          sourceId: 'request-B',
          timezone: 'Asia/Shanghai',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('request-B'), findsNothing);
    },
  );

  testWidgets(
    'disconnection after opening the wallet reads the exact cached request or explains missing history',
    (tester) async {
      final repo = LedgerFake()..error = const SocketException('offline');
      await mount(tester, repo);
      await tapLedger(tester, 'A');
      expect(find.textContaining('离线记录'), findsOneWidget);
      expect(find.textContaining('申请时规则 A'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tapLedger(tester, 'B');
      expect(find.textContaining('尚未保存对应申请'), findsOneWidget);
      expect(repo.cached, 2);
      expect(repo.live, 2);
      expect(repo.calls, isEmpty);
    },
  );
  for (final error in [
    const PostgrestException(message: 'denied', code: '42501'),
    const FormatException(),
  ]) {
    testWidgets(
      'an online ${error.runtimeType} does not reveal cached details',
      (tester) async {
        final repo = LedgerFake()..error = error;
        await mount(tester, repo);
        await tapLedger(tester, 'A');
        expect(find.textContaining('暂时无法读取这笔兑换'), findsOneWidget);
        expect(repo.cached, 0);
      },
    );
  }
  test(
    'fresh repository restores an old scoped parent snapshot, and rejects substitutions and invalidated history',
    () async {
      final h = EconomyHarness()..parent = true;
      addTearDown(h.close);
      await h.api.signIn();
      await h.load();
      const key = 'economy-view:child:family:parent';
      final prior = (await h.store.read(MockSupabase.firstUser, key))!;
      await h.store.write(MockSupabase.firstUser, key, {
        ...prior,
        'ledger': [entry('B', title: false), entry('A', title: false)],
        'redemptions': [request('A')],
      });
      final reopened = SupabaseEconomyRepository(
        h.api.client,
        store: h.store,
        includeInactive: (_) => h.parent,
      );
      addTearDown(reopened.dispose);
      Future<RedemptionLedgerDetails> lookup(String id, String? source) =>
          reopened.cachedRedemptionDetails('child', 'family', id, source);
      expect(
        (await lookup('A', 'request-A')).redemption?['reward_title'],
        '看电影',
      );
      expect((await lookup('B', 'request-B')).redemption, isNull);
      await expectLater(
        lookup('missing', 'request-A'),
        throwsA(isA<UncachedLedgerEntry>()),
      );
      await expectLater(lookup('A', 'request-B'), throwsFormatException);
      h.parent = false;
      await expectLater(lookup('A', 'request-A'), throwsStateError);
      h.parent = true;
      await h.store.invalidateEconomyViews(MockSupabase.firstUser);
      await expectLater(lookup('A', 'request-A'), throwsStateError);
    },
  );
}

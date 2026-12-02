import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'package:learning_planet/features/economy/data/economy_repository.dart';
import 'package:learning_planet/features/economy/domain/xp_progress.dart';
import 'package:learning_planet/features/economy/presentation/economy_screen.dart';
import 'package:learning_planet/features/economy/presentation/reward_editor.dart';

class FakeEconomy implements EconomyRepository {
  final calls = <String>[];
  String status = 'requested';
  int requests = 0;
  List<Map<String, dynamic>> _pendingAwards = [], _ledgerRows = [];
  @override
  Future<Map<String, dynamic>> load(String childId, String familyId) async => {
    'overview': {
      'coin_balance': 300,
      'frozen_balance': 120,
      'xp': 300,
      'pending_coins': 0,
      'reconciled': true,
      'daily_soft_limit': 150,
      'month_income': 420,
      'month_spent': 0,
    },
    'rewards': [
      {
        'id': 'reward',
        'title': '家庭电影',
        'cost': 120,
        'version': 1,
        'active': true,
        'description': '一起看电影',
        'rules': '周末',
        'request_days': 7,
        'fulfillment_days': 30,
        'minimum_level': 1,
      },
    ],
    'redemptions': [
      {
        'id': 'redemption',
        'reward_title': '旧价格电影',
        'reward_rules': '旧规则',
        'status': status,
        'frozen_amount': 120,
        'expires_at': '2026-10-10',
      },
    ],
    'ledger': _ledgerRows,
    'pending': _pendingAwards,
  };
  @override
  Future<void> request(
    String childId,
    String rewardId,
    String key,
    int version,
  ) async {
    requests++;
    calls.add('request:$version:$key');
  }

  @override
  Future<void> transition(String id, String operation, String reason) async {
    calls.add('$operation:$reason');
    status = operation == 'approve' ? 'approved' : 'fulfilled';
  }

  @override
  Future<void> saveReward(
    String familyId,
    Map<String, dynamic> config, {
    String? rewardId,
  }) async {}
  @override
  Future<void> adjust(String childId, Map<String, dynamic> command) async {}
  @override
  Future<void> limit(String childId, int limit) async {}
  @override
  Future<void> decide(String id, bool approve, String reason) async {
    calls.add('$id:$approve:$reason');
  }

  @override
  Future<void> reconcile(String childId) async {}
}

class _DelayedTransition extends FakeEconomy {
  final reply = Completer<void>();

  @override
  Future<void> transition(String id, String operation, String reason) {
    calls.add(operation);
    return reply.future;
  }
}

void main() {
  test('XP level thresholds are1–50 with current-level progress', () {
    for (final pair in const [
      (0, 1),
      (99, 1),
      (100, 2),
      (299, 2),
      (300, 3),
      (122499, 49),
      (122500, 50),
      (999999, 50),
    ]) {
      expect(XpProgress(pair.$1).level, pair.$2);
    }
    expect(const XpProgress(150).earnedInLevel, 50);
    expect(const XpProgress(150).nextRequired, 200);
    expect(const XpProgress(150).fraction, 0.25);
    expect(const XpProgress(122500).fraction, 1);
  });
  Future<void> mount(
    WidgetTester tester,
    FakeEconomy live, {
    bool parent = false,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          economyRepositoryProvider.overrideWithValue(live),
          taskRepositoryProvider.overrideWithValue(
            const UnconfiguredTaskRepository(),
          ),
          activeParentFamilyProvider.overrideWithValue(
            parent ? 'family' : null,
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: const EconomyScreen(childId: 'child', familyId: 'family'),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'child mode can request rewards but never configures prices or approves claims',
    (tester) async {
      final live = FakeEconomy();
      await mount(tester, live);
      expect(find.text('新增奖励'), findsNothing);
      expect(find.textContaining('Lv.3'), findsOneWidget);
      await tester.tap(find.text('申请'));
      await tester.pumpAndSettle();
      expect(live.requests, 0);
      expect(find.textContaining('冻结 120 金币'), findsOneWidget);
      await tester.tap(find.text('确认申请'));
      await tester.pumpAndSettle();
      expect(live.requests, 1);
      expect(live.calls.first, startsWith('request:1:'));
      await tester.tap(find.text('兑换记录'));
      await tester.pumpAndSettle();
      expect(find.text('批准'), findsNothing);
      expect(find.text('确认已履约'), findsNothing);
      expect(find.text('取消申请'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'parent approval needs a reason and fulfillment is a separate confirmation',
    (tester) async {
      final live = FakeEconomy();
      await mount(tester, live, parent: true);
      await tester.tap(find.text('兑换记录'));
      await tester.pumpAndSettle();
      expect(find.text('确认已履约'), findsNothing);
      await tester.tap(find.text('批准'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      expect(live.calls, isEmpty);
      await tester.enterText(find.byType(TextField), '周末兑现');
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      expect(live.calls, ['approve:周末兑现']);
      expect(find.text('确认已履约'), findsOneWidget);
      expect(find.text('取消申请'), findsNothing);
      await tester.tap(find.text('确认已履约'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '已看电影');
      await tester.tap(find.text('确认'));
      await tester.pumpAndSettle();
      expect(live.calls.last, 'fulfill:已看电影');
      expect(find.text('确认已履约'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'approved snapshot is visible while child cannot cancel or fulfill it',
    (tester) async {
      await mount(tester, FakeEconomy()..status = 'approved');
      await tester.tap(find.text('兑换记录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('旧价格电影'), findsOneWidget);
      expect(find.textContaining('旧规则'), findsOneWidget);
      expect(find.text('取消申请'), findsNothing);
      expect(find.text('确认已履约'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'wallet ledger exposes soft limit but child has no adjustment controls',
    (tester) async {
      await mount(tester, FakeEconomy());
      await tester.tap(find.text('金币与XP账本'));
      await tester.pumpAndSettle();
      expect(find.textContaining('每日软上限 150'), findsOneWidget);
      expect(find.text('家长调账'), findsNothing);
      expect(find.text('按账本重算钱包'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'same-amount approvals show the selected task and send only its decision',
    (tester) async {
      const base = {
        'source_type': 'task_completion',
        'amount': 20,
        'status': 'pending',
        'task_due_date': '2026-09-18',
        'created_at': '2026-09-18T18:50:00Z',
      };
      final live = FakeEconomy()
        .._pendingAwards = [
          {...base, 'id': 'first', 'task_title': '阅读二十分钟'},
          {...base, 'id': 'second', 'task_title': '整理书包'},
        ]
        .._ledgerRows = [
          {
            ...base,
            'id': 'xp',
            'amount': 4,
            'asset_type': 'xp',
            'task_title': '阅读二十分钟',
          },
          {...base, 'id': 'legacy', 'asset_type': 'coin'}
            ..remove('task_due_date'),
        ];
      await mount(tester, live, parent: true);
      await tester.tap(find.text('金币与XP账本'));
      await tester.pumpAndSettle();
      for (final (title, button, approve, id) in [
        ('整理书包', '拒绝超额', false, 'second'),
        ('阅读二十分钟', '确认发放', true, 'first'),
      ]) {
        final tile = find
            .ancestor(
              of: find.textContaining('$title · 任务日期 2026-09-18').first,
              matching: find.byType(ListTile),
            )
            .first;
        final action = find.descendant(
          of: tile,
          matching: find.byTooltip(button),
        );
        await tester.ensureVisible(action);
        await tester.tap(action);
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog);
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining(
              '20 金币 · 任务完成奖励\n$title · 任务日期 2026-09-18',
            ),
          ),
          findsOneWidget,
        );
        await tester.enterText(find.byType(TextField), '已核对');
        await tester.tap(find.text('确认'));
        await tester.pumpAndSettle();
        expect(live.calls.last, '$id:$approve:已核对');
      }
      final xp = find.byKey(const ValueKey('ledger:xp'));
      await tester.scrollUntilVisible(
        xp,
        120,
        scrollable: find.byType(Scrollable).last,
      );
      expect(
        find.descendant(
          of: xp,
          matching: find.textContaining('阅读二十分钟 · 任务日期 2026-09-18'),
        ),
        findsOneWidget,
      );
      final old = find.byKey(const ValueKey('ledger:legacy'));
      await tester.ensureVisible(old);
      expect(
        find.descendant(of: old, matching: find.textContaining('任务完成奖励')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: old, matching: find.textContaining('任务日期')),
        findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
    },
  );
  testWidgets('reward editor presets populate transparent prices', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: const RewardEditor(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('动画片30分钟 120金币'));
    await tester.pump();
    expect(find.text('动画片30分钟'), findsOneWidget);
    expect(find.text('120'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'switching children retires the previous redemption confirmation',
    (tester) async {
      final live = FakeEconomy();
      final child = ValueNotifier('first');
      addTearDown(child.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            economyRepositoryProvider.overrideWithValue(live),
            taskRepositoryProvider.overrideWithValue(
              const UnconfiguredTaskRepository(),
            ),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder<String>(
              valueListenable: child,
              builder: (_, id, _) =>
                  EconomyScreen(childId: id, familyId: 'family'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('申请'));
      await tester.pumpAndSettle();
      expect(find.text('确认申请'), findsOneWidget);
      child.value = 'second';
      await tester.pumpAndSettle();
      if (find.text('确认申请').evaluate().isNotEmpty) {
        await tester.tap(find.text('确认申请'));
        await tester.pumpAndSettle();
      }
      expect(live.requests, 0);
      await tester.tap(find.text('申请'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认申请'));
      await tester.pumpAndSettle();
      expect(live.requests, 1);
    },
  );

  testWidgets(
    'expiring the PIN closes an open fulfillment form and discards its reason',
    (tester) async {
      final live = FakeEconomy()..status = 'approved';
      final container = ProviderContainer(
        overrides: [
          economyRepositoryProvider.overrideWithValue(live),
          taskRepositoryProvider.overrideWithValue(
            const UnconfiguredTaskRepository(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final grant = container.read(parentAuthorizedUntilProvider.notifier);
      final until = DateTime.now().add(const Duration(minutes: 10));
      container.read(parentModeProvider.notifier).state = true;
      container.read(parentFamilyIdProvider.notifier).state = 'family';
      grant.state = until;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            home: EconomyScreen(
              childId: 'child',
              familyId: 'family',
              initialTab: 1,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认已履约'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '本次履约说明');
      grant.state = null;
      await tester.pumpAndSettle();
      expect(find.text('本次履约说明'), findsNothing);
      expect(find.text('确认'), findsNothing);
      grant.state = until;
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认已履约'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      expect(find.text('本次履约说明'), findsNothing);
      expect(live.calls, isEmpty);
    },
  );

  for (final renewed in [false, true]) {
    testWidgets(
      'server PIN rejection only expires the matching fulfillment grant (renewed=$renewed)',
      (tester) async {
        final live = _DelayedTransition()..status = 'approved';
        final container = ProviderContainer(
          overrides: [
            economyRepositoryProvider.overrideWithValue(live),
            taskRepositoryProvider.overrideWithValue(
              const UnconfiguredTaskRepository(),
            ),
          ],
        );
        addTearDown(container.dispose);
        final until = DateTime.now().add(const Duration(minutes: 10));
        container.read(parentModeProvider.notifier).state = true;
        container.read(parentFamilyIdProvider.notifier).state = 'family';
        container.read(parentAuthorizedUntilProvider.notifier).state = until;
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: const MaterialApp(
              home: EconomyScreen(
                childId: 'child',
                familyId: 'family',
                initialTab: 1,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('确认已履约'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '已兑现');
        await tester.tap(find.text('确认'));
        await tester.pumpAndSettle();
        expect(live.calls, ['fulfill']);
        final later = until.add(const Duration(minutes: 1));
        if (renewed) {
          container.read(parentAuthorizedUntilProvider.notifier).state = later;
        }
        live.reply.completeError(
          const PostgrestException(
            code: '42501',
            message: 'Parent authorization required or expired',
          ),
        );
        await tester.pumpAndSettle();
        expect(
          container.read(parentAuthorizedUntilProvider),
          renewed ? later : null,
        );
        expect(find.text('确认已履约'), renewed ? findsOneWidget : findsNothing);
        expect(find.textContaining('旧价格电影'), findsOneWidget);
      },
    );
  }
}

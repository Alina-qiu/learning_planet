import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/economy/data/economy_repository.dart';
import 'package:learning_planet/features/economy/domain/review_reward_statement.dart';
import 'package:learning_planet/features/economy/presentation/economy_screen.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'economy_test.dart' show FakeEconomy;

Map<String, dynamic> row(String id) => {
  'id': id,
  'child_id': 'child',
  'created_at': '2026-12-02T12:30:00Z',
  'source_type': id == 'approval' ? 'coin_approval' : 'task_completion',
  'source_id': id == 'approval'
      ? 'excess'
      : (id == 'ordinary' ? 'reading' : 'task'),
  if (id != 'ordinary') 'review_task_id': 'task',
  'asset_type': id == 'xp' ? 'xp' : 'coin',
  'amount': switch (id) {
    'approval' => 25,
    'xp' => 30,
    _ => 15,
  },
};

Map<String, dynamic> statement(
  String id, {
  bool legacy = false,
  String excess = 'pending',
}) => {
  'owner_id': 'parent',
  'family_id': 'family',
  'child_id': 'child',
  'family_timezone': 'Asia/Shanghai',
  'entry': row(id),
  'task': {
    'id': 'task',
    'title': '今天的错题复习',
    'due_date': '2026-12-02',
    'review_reward_policy': legacy ? 1 : 2,
  },
  'totals': {
    'earned_coins': 40,
    'earned_xp': 30,
    'credited_coins': excess == 'approved' ? 40 : 15,
    'credited_xp': 30,
    'pending_coins': excess == 'pending' ? 25 : 0,
    'rejected_coins': excess == 'rejected' ? 25 : 0,
  },
  'items': [
    {
      'sequence': 1,
      'prompt': '化简 8/12',
      'result': true,
      'reward_coins': legacy ? null : 40,
      'reward_xp': legacy ? null : 30,
    },
    {
      'sequence': 2,
      'prompt': '计算 9 × 8',
      'result': false,
      'reward_coins': legacy ? null : 0,
      'reward_xp': legacy ? null : 0,
    },
  ],
};

ReviewRewardStatement read(Map<String, dynamic> data, {String id = 'coin'}) =>
    ReviewRewardStatement.fromJson(
      data,
      owner: 'parent',
      child: 'child',
      family: 'family',
      entryId: id,
      taskId: 'task',
    );

class StatementFake extends FakeEconomy implements ReviewStatementRepository {
  bool offline = false, disconnected = false, legacy = false;
  String excess = 'pending';
  List<Map<String, dynamic>>? retained;
  final reads = <String>[];

  @override
  Future<Map<String, dynamic>> load(String childId, String familyId) async => {
    ...await super.load(childId, familyId),
    'ledger': [row('coin'), row('xp'), row('approval'), row('ordinary')],
    'offline': offline,
    'fetched_at': '2026-12-02T13:00:00Z',
    'family_timezone': 'Asia/Shanghai',
  };

  @override
  Future<ReviewRewardStatement> reviewRewardStatement(
    String child,
    String family,
    String entryId,
    String taskId,
  ) async {
    reads.add('$child/$family/$entryId/$taskId');
    if (disconnected) throw const SocketException('offline');
    return read({
      ...statement(entryId, legacy: legacy, excess: excess),
      if (retained != null) 'items': retained,
    }, id: entryId);
  }
}

void main() {
  Future<StateController<String?>> mount(
    WidgetTester tester,
    StatementFake repo, {
    bool parent = true,
  }) async {
    final mode = StateProvider<String?>((ref) => parent ? 'family' : null);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeParentFamilyProvider.overrideWith((ref) => ref.watch(mode)),
          economyRepositoryProvider.overrideWithValue(repo),
          taskRepositoryProvider.overrideWithValue(
            const UnconfiguredTaskRepository(),
          ),
        ],
        child: const MaterialApp(
          home: EconomyScreen(
            childId: 'child',
            familyId: 'family',
            initialTab: 2,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(
      tester.element(find.byType(EconomyScreen)),
    ).read(mode.notifier);
  }

  Finder tile(String id) => find.byKey(ValueKey('ledger:$id'));
  Future<void> open(WidgetTester tester, String id) async {
    await tester.ensureVisible(tile(id));
    await tester.tap(tile(id));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'parent ledger opens exact review source and keeps pending separate from each earned amount',
    (tester) async {
      final repo = StatementFake();
      final mode = await mount(tester, repo);
      expect(tester.widget<ListTile>(tile('ordinary')).onTap, isNull);
      expect(
        find.descendant(
          of: tile('ordinary'),
          matching: find.textContaining('错题复习'),
        ),
        findsNothing,
      );
      await open(tester, 'xp');
      expect(repo.reads, ['child/family/xp/task']);
      expect(find.text('整次应得 40 金币 · 30 XP'), findsOneWidget);
      expect(find.text('已到账 15 金币 · 30 XP'), findsOneWidget);
      expect(find.text('待家长确认 25 金币'), findsOneWidget);
      expect(find.text('1. 化简 8/12'), findsOneWidget);
      expect(find.text('2. 计算 9 × 8'), findsOneWidget);
      expect(find.text('答对'), findsOneWidget);
      expect(find.text('答错'), findsOneWidget);
      expect(find.text('本题应得 40 金币 · 30 XP'), findsOneWidget);
      expect(find.text('本题应得 0 金币 · 0 XP'), findsOneWidget);
      mode.state = null;
      await tester.pumpAndSettle();
      expect(find.text('复习奖励明细'), findsNothing);
      expect(tester.widget<ListTile>(tile('xp')).onTap, isNull);
      expect(repo.calls, isEmpty);
    },
  );

  testWidgets(
    'approved excess opens original statement and rejected excess is never displayed as credited',
    (tester) async {
      final repo = StatementFake()..excess = 'approved';
      await mount(tester, repo);
      await open(tester, 'approval');
      expect(repo.reads, ['child/family/approval/task']);
      expect(find.text('已到账 40 金币 · 30 XP'), findsOneWidget);
      expect(find.text('待家长确认 0 金币'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      repo.excess = 'rejected';
      await open(tester, 'coin');
      expect(find.text('家长已拒绝 25 金币'), findsOneWidget);
      expect(find.text('已到账 15 金币 · 30 XP'), findsOneWidget);
      expect(find.text('待家长确认 0 金币'), findsOneWidget);
    },
  );

  testWidgets(
    'disconnection and retry preserve legacy results without invented per-item amounts',
    (tester) async {
      final repo = StatementFake()
        ..disconnected = true
        ..legacy = true;
      await mount(tester, repo);
      await open(tester, 'coin');
      expect(find.textContaining('复习奖励明细需联网读取'), findsOneWidget);
      expect(find.textContaining('整次应得'), findsNothing);
      repo.disconnected = false;
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.textContaining('逐题金额未保存'), findsOneWidget);
      expect(find.textContaining('本题应得'), findsNothing);
      expect(find.text('答对'), findsOneWidget);
      expect(repo.reads, ['child/family/coin/task', 'child/family/coin/task']);
    },
  );

  testWidgets(
    'partial and deleted history retains original totals and marks unavailable facts',
    (tester) async {
      final repo = StatementFake()
        ..retained = [
          {
            'sequence': 2,
            'prompt': null,
            'result': null,
            'reward_coins': 0,
            'reward_xp': 0,
          },
        ];
      await mount(tester, repo);
      await open(tester, 'coin');
      expect(find.textContaining('部分逐题记录已不可用'), findsOneWidget);
      expect(find.text('2. 历史题干未保存'), findsOneWidget);
      expect(find.text('作答结果未保存'), findsOneWidget);
      expect(find.text('整次应得 40 金币 · 30 XP'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      repo.retained = [];
      await open(tester, 'coin');
      expect(find.textContaining('这次复习的逐题记录已不可用'), findsOneWidget);
      expect(find.textContaining('本题应得'), findsNothing);
      expect(find.text('整次应得 40 金币 · 30 XP'), findsOneWidget);
    },
  );

  for (final parent in [true, false]) {
    testWidgets(
      'offline wallet or child mode cannot open private statement (parent=$parent)',
      (tester) async {
        final repo = StatementFake()..offline = parent;
        await mount(tester, repo, parent: parent);
        expect(tester.widget<ListTile>(tile('coin')).onTap, isNull);
        expect(
          find.textContaining('联网后可查看逐题奖励'),
          parent ? findsWidgets : findsNothing,
        );
        expect(repo.reads, isEmpty);
      },
    );
  }

  test(
    'statement scope, ledger, task, and persisted amount provenance are checked',
    () {
      final base = statement('coin');
      for (final invalid in [
        {...base, 'owner_id': 'other'},
        {...base, 'family_id': 'other'},
        {...base, 'child_id': 'other'},
        {
          ...base,
          'entry': {...row('coin'), 'id': 'other'},
        },
        {
          ...base,
          'entry': {...row('coin'), 'source_id': 'other'},
        },
        {
          ...base,
          'entry': {...row('coin'), 'source_type': 'parent_adjustment'},
        },
        {
          ...base,
          'task': {...base['task'], 'id': 'other'},
        },
        {
          ...base,
          'totals': {...base['totals'], 'pending_coins': null},
        },
        {
          ...base,
          'items': [
            {'sequence': 1, 'reward_coins': null, 'reward_xp': 0},
          ],
        },
      ]) {
        expect(() => read(invalid), throwsFormatException);
      }
      final partial = read({
        ...base,
        'items': [(base['items'] as List).last],
      });
      expect(partial.items.single['sequence'], 2);
      expect(partial.totals['earned_coins'], 40);
      expect(read({...base, 'items': []}).items, isEmpty);
    },
  );
}

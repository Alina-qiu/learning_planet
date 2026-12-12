import 'dart:async';
import 'dart:io';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:learning_planet/core/offline/family_access_state.dart';
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/domain/family.dart';
import 'package:learning_planet/features/worksheets/data/child_worksheet_receipts.dart';
import 'package:learning_planet/features/worksheets/data/child_worksheet_repository.dart';
import 'package:learning_planet/features/worksheets/presentation/worksheet_pdf_screen.dart';
import 'package:learning_planet/features/wrong_questions/data/question_catalog.dart';
import 'question_catalog_test.dart'
    show ScriptedCatalog, ScriptedChildWorksheets, mountCatalog, row;

const _scope = (owner: 'first', family: 'family', child: 'child');

class _Server extends ScriptedChildWorksheets {
  final jobs = <String, List<String>>{};
  Object? statusError, createError;

  @override
  Future<String> create(String child, List<String> ids, String key) {
    if (createError case final Object error) throw error;
    final saved = jobs.putIfAbsent(key, () => List.of(ids));
    expect(ids, orderedEquals(saved));
    return super.create(child, ids, key);
  }

  @override
  Future<Map<String, dynamic>> status(String child, String job) async {
    if (statusError case final Object error) throw error;
    return super.status(child, job);
  }
}

void main() {
  test(
    'a lost reply to a cleaned worksheet is terminal; quota and expired login can be retried',
    () {
      for (final message in ['组卷标识已用于其他内容', '题目不属于当前孩子或已经移除']) {
        expect(
          isChildWorksheetRequestUnavailable(
            PostgrestException(message: message, code: 'P0001'),
          ),
          isTrue,
        );
      }
      for (final error in [
        const PostgrestException(message: '今日组卷已达50次，请明日再试', code: 'P0001'),
        const PostgrestException(message: 'expired token', code: 'PGRST301'),
        const PostgrestException(message: 'temporary', code: '503'),
        TimeoutException('offline'),
      ]) {
        expect(isChildWorksheetRequestUnavailable(error), isFalse);
      }
    },
  );
  test(
    'late acknowledgements and removals cannot overwrite newer requests',
    () async {
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      final receipts = ChildWorksheetReceipts(store);
      final old = ChildWorksheetRequest(['1', '2']),
          current = ChildWorksheetRequest(['2', '1']);
      await receipts.start(_scope, old);
      await receipts.start(_scope, current);
      await receipts.acknowledge(_scope, old);
      await receipts.forget(_scope, old);
      await receipts.start(_scope, old);
      final latest = (await receipts.latest(_scope))!;
      expect(latest.key, current.key);
      expect(latest.questionIds, ['2', '1']);
      expect(latest.jobId, isNull);
      await receipts.acknowledge(_scope, current);
      expect((await receipts.latest(_scope))!.jobId, current.key);
    },
  );

  test(
    'account, family and child isolate receipts and deletion physically purges them',
    () async {
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      final receipts = ChildWorksheetReceipts(store);
      const sibling = (owner: 'first', family: 'family', child: 'sibling');
      const otherFamily = (
        owner: 'first',
        family: 'other-family',
        child: 'other-child',
      );
      const otherOwner = (owner: 'second', family: 'family', child: 'child');
      for (final scope in [_scope, sibling, otherFamily, otherOwner]) {
        expect(await receipts.latest(scope), isNull);
        await receipts.start(
          scope,
          ChildWorksheetRequest(['only-${scope.child}']),
        );
      }
      await store.removeChildData('child');
      expect(await receipts.latest(_scope), isNull);
      expect(await receipts.latest(otherOwner), isNull);
      expect(await receipts.latest(sibling), isNotNull);
      await expectLater(
        receipts.start(_scope, ChildWorksheetRequest(['1'])),
        throwsStateError,
      );
      await store.applyFamilyAccess('first', [
        FamilyAccessState(
          familyId: 'family',
          version: 2,
          active: false,
          lastRevokedVersion: 2,
          childIds: {'sibling'},
        ),
      ]);
      expect(await receipts.latest(sibling), isNull);
      expect(await receipts.latest(otherFamily), isNotNull);
      await expectLater(
        receipts.start(sibling, ChildWorksheetRequest(['1'])),
        throwsStateError,
      );
      await store.removeAccountData('first', 'deletion-receipt');
      expect(await receipts.latest(otherFamily), isNull);
      await expectLater(
        receipts.start(otherFamily, ChildWorksheetRequest(['1'])),
        throwsStateError,
      );
      final rows = await store
          .customSelect(
            "SELECT cache_key FROM offline_cache WHERE cache_key LIKE 'child-worksheet:%'",
          )
          .get();
      expect(rows, isEmpty);
    },
  );

  Future<void> mount(
    WidgetTester tester,
    ChildWorksheetReceipts? receipts,
    _Server server, {
    String owner = 'first',
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1500);
    await mountCatalog(
      tester,
      ScriptedCatalog(
        (_, __) async =>
            QuestionCatalogPage(items: [row(1)], syncedAt: DateTime.utc(2026)),
      ),
      authorized: false,
      families: () async => [
        const Family(
          id: 'family',
          name: '家庭',
          timezone: 'Asia/Shanghai',
          children: [
            ChildProfile(
              id: 'child',
              familyId: 'family',
              nickname: '甲',
              grade: 2,
            ),
          ],
        ),
      ],
      overrides: [
        authAccountIdProvider.overrideWithValue(owner),
        childWorksheetReceiptsProvider.overrideWithValue(receipts),
        childWorksheetRepositoryProvider.overrideWithValue(server),
        worksheetPreviewBuilderProvider.overrideWithValue(
          (_) => const Text('无答案 PDF 预览'),
        ),
      ],
    );
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> selectAndGenerate(
    WidgetTester tester, {
    bool another = false,
  }) async {
    await tap(tester, find.text(another ? '新建无答案练习卷' : '选题组练习卷'));
    await tap(tester, find.byKey(const ValueKey('child-worksheet-question-1')));
    await tap(tester, find.text('查看练习卷（1）'));
    await tap(tester, find.text('生成无答案 PDF'));
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
  }

  testWidgets(
    'a lost receipt survives a new app and database connection; resume and explicit new are distinct',
    (tester) async {
      addTearDown(tester.view.reset);
      final dir = Directory.systemTemp.createTempSync('worksheet-recovery-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/offline.sqlite');
      var store = OfflineStore(NativeDatabase(file));
      final server = _Server()
        ..loseFirstReceipt = true
        ..state = 'ready';
      await mount(tester, ChildWorksheetReceipts(store), server);
      await selectAndGenerate(tester);
      expect(find.text('重试同一份练习卷'), findsOneWidget);
      final original = server.jobs.keys.single;
      final pending = await ChildWorksheetReceipts(store).latest(_scope);
      expect(pending!.key, original);
      expect(pending.jobId, isNull);
      await unmount(tester);
      await store.close();
      store = OfflineStore(NativeDatabase(file));
      addTearDown(store.close);
      await mount(
        tester,
        ChildWorksheetReceipts(store),
        server,
        owner: 'other',
      );
      expect(find.text('继续上次的无答案卷'), findsNothing);
      await unmount(tester);
      await mount(tester, ChildWorksheetReceipts(store), server);
      await tap(tester, find.text('继续上次的无答案卷'));
      expect(find.text('无答案 PDF 预览'), findsOneWidget);
      expect(server.createKeys, [original, original]);
      expect(server.jobs.length, 1);
      await unmount(tester);
      await mount(tester, ChildWorksheetReceipts(store), server);
      server.statusError = TimeoutException('offline');
      await tap(tester, find.text('继续上次的无答案卷'));
      expect(find.text('重试同一份练习卷'), findsOneWidget);
      server.statusError = null;
      await tap(tester, find.text('重试同一份练习卷'));
      expect(find.text('无答案 PDF 预览'), findsOneWidget);
      expect(server.createKeys, [original, original]);
      await tester.pageBack();
      await tester.pumpAndSettle();
      await selectAndGenerate(tester, another: true);
      expect(server.jobs.keys, hasLength(2));
      expect(server.createKeys.last, isNot(original));
      await unmount(tester);
      await mount(tester, ChildWorksheetReceipts(store), server);
      server.statusError = const PostgrestException(
        message: 'unavailable',
        code: '42501',
      );
      await tap(tester, find.text('继续上次的无答案卷'));
      expect(find.text('重试同一份练习卷'), findsNothing);
      await tap(tester, find.text('返回重新选题'));
      expect(find.text('继续上次的无答案卷'), findsNothing);
      expect(find.text('选题组练习卷'), findsOneWidget);
      expect(await ChildWorksheetReceipts(store).latest(_scope), isNull);
      await unmount(tester);
    },
  );

  testWidgets(
    'a lost receipt replayed after server cleanup clears the saved intent on PT410',
    (tester) async {
      addTearDown(tester.view.reset);
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      final receipts = ChildWorksheetReceipts(store);
      final request = ChildWorksheetRequest(['question-1']);
      await receipts.start(_scope, request);
      final server = _Server()
        ..createError = const PostgrestException(message: '已清理', code: 'PT410');
      await mount(tester, receipts, server);
      await tap(tester, find.text('继续上次的无答案卷'));
      expect(find.text('重试同一份练习卷'), findsNothing);
      await tap(tester, find.text('返回重新选题'));
      expect(find.text('继续上次的无答案卷'), findsNothing);
      expect(await receipts.latest(_scope), isNull);
      await unmount(tester);
    },
  );

  testWidgets('an unavailable durable store prevents remote submission', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    final server = _Server();
    await mount(tester, null, server);
    await selectAndGenerate(tester);
    expect(find.textContaining('选题尚未提交'), findsOneWidget);
    await tap(tester, find.text('重试同一份练习卷'));
    expect(server.createKeys, isEmpty);
    await unmount(tester);
  });
}

import 'dart:async';
import 'dart:io';
import 'dart:ui' show SemanticsAction, Tristate;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' hide Family;
import 'package:flutter_test/flutter_test.dart';
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/domain/family.dart';
import 'package:learning_planet/features/wrong_questions/data/cleanup_repository.dart';
import 'package:learning_planet/features/wrong_questions/presentation/cleanup_screen.dart';

final _viewer = StateProvider<String?>((_) => 'owner');

class FakeCleanup implements CleanupRepository {
  int requests = 0;
  int jobReads = 0;
  Completer<void>? pendingRetry;
  Completer<void>? pendingPreview;
  String? retried;
  String? submittedDigest;
  String status = 'failed';
  String? previewDigest = digest;
  Object? nextRequestError;
  final keys = <String>[];
  String? jobError;
  static const digest =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  @override
  Future<Map<String, dynamic>> preview(
    String child,
    String scope,
    List<String> ids,
  ) async {
    await pendingPreview?.future;
    return {
      if (previewDigest != null) 'preview_digest': previewDigest,
      'questions': ids.length,
      'drafts': 1,
      'files': 2,
      'unfinished_reviews': 1,
      'worksheets': 2,
      'ai_requests': 3,
      'exports': 4,
      'review_items': 5,
    };
  }

  @override
  Future<void> request(
    String child,
    String scope,
    List<String> ids,
    String key,
    String expectedDigest, {
    void Function()? checkAccess,
  }) async {
    checkAccess?.call();
    requests++;
    submittedDigest = expectedDigest;
    keys.add(key);
    final error = nextRequestError;
    nextRequestError = null;
    if (error != null) throw error;
    status = 'completed';
  }

  @override
  Future<void> retry(String jobId, {void Function()? checkAccess}) async {
    checkAccess?.call();
    retried = jobId;
    await pendingRetry?.future;
    status = 'completed';
  }

  @override
  Future<List<Map<String, dynamic>>> jobs(String child) async {
    jobReads++;
    return [
      {
        'id': 'same-persisted-job',
        'scope': 'questions',
        'status': status,
        'attempts': 1,
        'created_at': '2026-09-17',
        'error_code': jobError,
      },
    ];
  }
}

void main() {
  Future<void> mount(
    WidgetTester tester,
    FakeCleanup repo, {
    bool parent = true,
  }) async {
    final until = DateTime.now().add(const Duration(hours: 1));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          cleanupRepositoryProvider.overrideWithValue(repo),
          authAccountIdProvider.overrideWith((ref) => ref.watch(_viewer)),
          familiesProvider.overrideWith(
            (ref) async => const [
              Family(
                id: 'family',
                name: '家庭',
                timezone: 'Asia/Shanghai',
                children: [
                  ChildProfile(
                    id: 'child',
                    familyId: 'family',
                    nickname: '小一',
                    grade: 2,
                  ),
                  ChildProfile(
                    id: 'sibling',
                    familyId: 'family',
                    nickname: '小二',
                    grade: 2,
                  ),
                ],
              ),
            ],
          ),
          selectedChildIdProvider.overrideWith((_) => 'child'),
          parentAuthorizedUntilProvider.overrideWith(
            (_) => parent ? until : null,
          ),
          activeParentFamilyProvider.overrideWithValue(
            parent ? 'family' : null,
          ),
        ],
        child: MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: const CleanupScreen(
            childId: 'child',
            familyId: 'family',
            questionIds: ['q'],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('permanent cleanup is unavailable without current family PIN', (
    tester,
  ) async {
    final repo = FakeCleanup();
    await mount(tester, repo, parent: false);
    expect(
      tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, '永久删除所选 1 道题'),
          )
          .onPressed,
      isNull,
    );
    expect(find.text('重试 / 查询'), findsNothing);
    expect(repo.requests, 0);
  });
  testWidgets(
    'preview requires exact irreversible confirmation before requesting deletion',
    (tester) async {
      final repo = FakeCleanup();
      await mount(tester, repo);
      await tester.tap(find.text('永久删除所选 1 道题'));
      await tester.pumpAndSettle();
      expect(find.textContaining('1 个未完成复习'), findsOneWidget);
      expect(find.textContaining('4 份关联导出、3 条 AI 记录'), findsOneWidget);
      await tester.tap(find.text('确认永久删除'));
      await tester.pumpAndSettle();
      expect(repo.requests, 0);
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.enterText(find.byType(TextField), '永久删除');
      await tester.tap(find.text('确认永久删除'));
      await tester.pumpAndSettle();
      expect(repo.requests, 1);
      expect(repo.submittedDigest, FakeCleanup.digest);
      expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
    },
  );
  testWidgets(
    'older backend missing the preview digest does not open a destructive dialog',
    (tester) async {
      final repo = FakeCleanup()..previewDigest = null;
      await mount(tester, repo);
      await tester.tap(find.text('永久删除所选 1 道题'));
      await tester.pumpAndSettle();
      expect(find.textContaining('请更新服务'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(repo.requests, 0);
    },
  );
  testWidgets(
    'lost receipt reuses the same confirmed request; a server conflict requires a new preview',
    (tester) async {
      final repo = FakeCleanup()
        ..nextRequestError = const SocketException('reply lost');
      await mount(tester, repo);
      await tester.tap(find.text('永久删除所选 1 道题'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '永久删除');
      await tester.tap(find.text('确认永久删除'));
      await tester.pumpAndSettle();
      expect(repo.requests, 1);
      repo.nextRequestError = const CleanupPreviewChanged();
      await tester.tap(find.text('查询或重试上次清理'));
      await tester.pumpAndSettle();
      expect(repo.keys[1], repo.keys.first);
      expect(find.text('查询或重试上次清理'), findsNothing);
      await tester.tap(find.text('永久删除所选 1 道题'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(repo.requests, 2);
    },
  );
  testWidgets(
    'unknown job errors show a generic reason without server paths or tokens',
    (tester) async {
      final repo = FakeCleanup()..jobError = 'internal-private-file-name';
      await mount(tester, repo);
      expect(find.textContaining('internal-private-file-name'), findsNothing);
      expect(find.textContaining('清理结果尚未确认'), findsOneWidget);
    },
  );
  testWidgets(
    'switching home child during preview discards the response before showing a dialog',
    (tester) async {
      final repo = FakeCleanup()..pendingPreview = Completer<void>();
      await mount(tester, repo);
      await tester.tap(find.text('永久删除所选 1 道题'));
      await tester.pump();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(CleanupScreen)),
      );
      container.read(selectedChildIdProvider.notifier).state = 'sibling';
      await tester.pump();
      repo.pendingPreview!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(repo.requests, 0);
    },
  );
  testWidgets(
    'switching accounts clears the first parent’s dialog and job list',
    (tester) async {
      final repo = FakeCleanup();
      await mount(tester, repo);
      await tester.tap(find.text('永久删除所选 1 道题'));
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(CleanupScreen)),
      );
      container.read(_viewer.notifier).state = 'other-parent';
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.textContaining('关联导出'), findsNothing);
      expect(find.text('所选错题及关联记录 · 清理失败'), findsNothing);
      expect(repo.requests, 0);
    },
  );
  testWidgets(
    'relocking and authorizing again removes the open confirmation and its typed phrase',
    (tester) async {
      final repo = FakeCleanup();
      await mount(tester, repo);
      await tester.tap(find.text('永久删除所选 1 道题'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '永久删除');
      final container = ProviderScope.containerOf(
        tester.element(find.byType(CleanupScreen)),
      );
      container.read(parentAuthorizationRevisionProvider.notifier).state++;
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('永久删除'), findsNothing);
      expect(repo.requests, 0);
      expect(find.textContaining('请返回错题本重新打开'), findsOneWidget);
      expect(find.text('永久删除所选 1 道题'), findsNothing);
      expect(find.text('所选错题及关联记录 · 清理失败'), findsNothing);
    },
  );
  testWidgets(
    'failed cleanup retries persisted job instead of duplicating the request',
    (tester) async {
      final repo = FakeCleanup();
      await mount(tester, repo);
      await tester.tap(find.text('重试 / 查询'));
      await tester.pumpAndSettle();
      expect(repo.retried, 'same-persisted-job');
      expect(repo.requests, 0);
      expect(find.byIcon(Icons.check_circle_outline), findsOneWidget);
    },
  );
  testWidgets(
    'a completed job can still be used to reconcile this device after a lost reply',
    (tester) async {
      final repo = FakeCleanup()..status = 'completed';
      await mount(tester, repo);
      await tester.tap(find.text('核对本机记录'));
      await tester.pumpAndSettle();
      expect(repo.retried, 'same-persisted-job');
      expect(repo.requests, 0);
    },
  );
  testWidgets(
    'iOS accessibility refresh reads the latest cleanup status and is disabled during retry',
    (tester) async {
      final repo = FakeCleanup();
      await mount(tester, repo);
      final refresh = find.semantics.byLabel('刷新清理记录');
      expect(refresh, findsOne);
      final ready = refresh.evaluate().single.getSemanticsData();
      expect(ready.flagsCollection.isButton, isTrue);
      expect(ready.flagsCollection.isEnabled, Tristate.isTrue);
      expect(ready.hasAction(SemanticsAction.tap), isTrue);

      final previousReads = repo.jobReads;
      repo.status = 'running';
      tester.semantics.tap(refresh);
      await tester.pumpAndSettle();
      expect(repo.jobReads, previousReads + 1);
      expect(find.text('所选错题及关联记录 · 执行中'), findsOneWidget);
      expect(repo.requests, 0);
      expect(repo.retried, isNull);

      final retry = repo.pendingRetry = Completer<void>();
      await tester.tap(find.text('重试 / 查询'));
      await tester.pump();
      final busy = refresh.evaluate().single.getSemanticsData();
      expect(busy.flagsCollection.isButton, isTrue);
      expect(busy.flagsCollection.isEnabled, Tristate.isFalse);
      expect(busy.hasAction(SemanticsAction.tap), isFalse);

      retry.complete();
      await tester.pumpAndSettle();
      expect(find.text('所选错题及关联记录 · 清理完成'), findsOneWidget);
      expect(
        refresh.evaluate().single.getSemanticsData().hasAction(
          SemanticsAction.tap,
        ),
        isTrue,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
  test(
    'privacy purge clears review caches only for the current account',
    () async {
      final store = OfflineStore(NativeDatabase.memory());
      try {
        await store.write('a', 'review-task:task', {'prompt': 'private'});
        await store.write('a', 'review-questions:child', {
          'items': ['private'],
        });
        await store.write('a', 'wallet:child', {'coins': 20});
        await store.write('b', 'review-task:task', {'prompt': 'other account'});
        await store.removeReviewCache('a');
        expect(await store.read('a', 'review-task:task'), isNull);
        expect(await store.read('a', 'review-questions:child'), isNull);
        expect(await store.read('a', 'wallet:child'), {'coins': 20});
        expect(await store.read('b', 'review-task:task'), {
          'prompt': 'other account',
        });
      } finally {
        await store.close();
      }
    },
  );
}

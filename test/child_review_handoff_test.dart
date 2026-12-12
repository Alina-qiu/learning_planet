import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/domain/family.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/application/task_start_provider.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'package:learning_planet/features/tasks/domain/task_start_origin.dart';
import 'package:learning_planet/features/wrong_questions/data/child_question_submissions.dart';
import 'package:learning_planet/features/wrong_questions/data/review_repository.dart';
import 'package:learning_planet/features/wrong_questions/presentation/child_question_submissions_screen.dart';
import 'package:learning_planet/features/wrong_questions/presentation/review_session_screen.dart';
import 'child_question_submissions_test.dart' show SubmissionHarness;
import 'onboarding_test.dart' show HandoffFamily;
import 'review_module_test.dart' show FakeReviewRepository;

final _owner = StateProvider((_) => 'owner');

class _Review extends FakeReviewRepository implements AttributedTaskStarter {
  final origins = <TaskStartOrigin>[];
  @override
  Future<void> startWithOrigin(String taskId, TaskStartOrigin origin) async {
    origins.add(origin);
    await transition(taskId, 'start');
  }
}

class _App {
  _App(this.tester);
  final WidgetTester tester;
  final data = SubmissionHarness();
  final family = HandoffFamily();
  final review = _Review();
  late final state = ProviderContainer(
    overrides: [
      authAccountIdProvider.overrideWith((ref) => ref.watch(_owner)),
      familyRepositoryProvider.overrideWithValue(family),
      taskRepositoryProvider.overrideWithValue(
        const UnconfiguredTaskRepository(),
      ),
      reviewRepositoryProvider.overrideWithValue(review),
      childQuestionSubmissionsProvider.overrideWith(
        (ref) => ChildQuestionSubmissions(
          store: data.store,
          remote: data.remote,
          owner: () => ref.read(authAccountIdProvider),
          parent: (id) => ref.read(activeParentFamilyProvider) == id,
          revision: () => ref.read(parentAuthorizationRevisionProvider),
        ),
      ),
    ],
  );

  Future<void> open({bool parent = false}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(550, 4700);
    addTearDown(tester.view.reset);
    addTearDown(data.close);
    addTearDown(state.dispose);
    state.read(selectedChildIdProvider.notifier).state = 'child';
    if (parent) {
      state.read(parentFamilyIdProvider.notifier).state = 'family';
      state.read(parentAuthorizedUntilProvider.notifier).state = DateTime.now()
          .add(const Duration(minutes: 10));
      state.read(parentModeProvider.notifier).state = true;
    }
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: state,
        child: MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Column(
                children: [
                  TextButton(
                    onPressed: () => Navigator.push<void>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const ChildQuestionSubmissionsScreen(
                          childId: 'child',
                          familyId: 'family',
                        ),
                      ),
                    ),
                    child: const Text('孩子提交'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.push<void>(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const ReviewSessionScreen(
                          childId: 'child',
                          familyId: 'family',
                          taskId: 'review',
                        ),
                      ),
                    ),
                    child: const Text('孩子复习'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tap('孩子提交');
  }

  Future<void> settle() async {
    // Submission reads cross the real asynchronous Drift database boundary.
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 60)),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tap(String label) async {
    final target = find.text(label);
    expect(target, findsOneWidget);
    await tester.ensureVisible(target);
    await tester.tap(target);
    await settle();
  }

  Future<void> pin() async {
    await tap('家长验证 PIN 后确认');
    await tester.enterText(find.byType(TextField), '2468');
    await tap('验证');
    await tester.pump(const Duration(seconds: 5));
    await settle();
    expect(state.read(activeParentFamilyProvider), 'family');
  }

  Future<void> editor() async {
    await tap('2+2=?');
    await tap('核对标准答案并确认入库');
  }

  Future<void> save({bool waitForReply = true}) async {
    final field = find.ancestor(
      of: find.text('标准答案（一行一个可接受答案）'),
      matching: find.byType(TextFormField),
    );
    await tester.enterText(field, '4');
    FocusManager.instance.primaryFocus?.unfocus();
    await settle();
    await tap('已核对题干的文字与字段归属');
    await tap('我已逐项核对原图、所有题目文字（含低置信/未知置信内容）及标准答案');
    if (waitForReply) {
      await tap('保存');
    } else {
      await tester.tap(find.text('保存'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump();
    }
  }

  void expectReturned() {
    expect(state.read(activeParentFamilyProvider), isNull);
    expect(
      state.read(taskStartOriginProvider('family')),
      TaskStartOrigin.childMode,
    );
    expect(family.released, [('family', family.serverDeadline)]);
  }
}

void main() {
  testWidgets('孩子提交的错题由家长确认，交回后孩子自主开始复习', (tester) async {
    final app = _App(tester);
    await app.open();
    await app.pin();
    await app.editor();
    await app.save();
    expect(app.data.remote.requests.single.config['answers'], ['4']);
    app.expectReturned();
    await tester.pageBack();
    await app.settle();
    await app.tap('孩子复习');
    await app.tap('开始复习');
    expect(app.review.origins, [TaskStartOrigin.childMode]);
  });

  for (final outcome in [
    '取消校对',
    '读取失败',
    '确认回执丢失',
    '服务端授权到期',
    '退出提交页',
    '切换孩子',
  ]) {
    testWidgets('$outcome时只归还本次核对取得的授权', (tester) async {
      final app = _App(tester);
      await app.open();
      await app.pin();
      switch (outcome) {
        case '取消校对':
          await app.editor();
          await tester.pageBack();
        case '读取失败':
          app.data.remote.loading = () async => throw StateError('offline');
          await app.tap('2+2=?');
        case '确认回执丢失':
          app.data.remote.saving = () async =>
              throw TimeoutException('lost receipt');
          await app.editor();
          await app.save();
          expect(app.data.remote.requests, hasLength(1));
        case '服务端授权到期':
          app.data.remote.loading = () async => throw const PostgrestException(
            code: '42501',
            message: 'Parent authorization expired',
          );
          await app.tap('2+2=?');
        case '退出提交页':
          await tester.pageBack();
        case '切换孩子':
          await app.editor();
          app.state.read(selectedChildIdProvider.notifier).state = 'sibling';
      }
      await app.settle();
      app.expectReturned();
      if (outcome != '确认回执丢失') expect(app.data.remote.requests, isEmpty);
    });
  }

  testWidgets('取消 PIN 不授予权限，可以再打开确认', (tester) async {
    final app = _App(tester);
    await app.open();
    await app.tap('家长验证 PIN 后确认');
    await app.tap('取消');
    expect(app.state.read(parentModeProvider), isFalse);
    expect(app.family.released, isEmpty);
    await app.pin();
    await tester.pageBack();
    await app.settle();
    app.expectReturned();
  });

  testWidgets('从已主动开启的家长模式确认保留原有授权', (tester) async {
    final app = _App(tester);
    await app.open(parent: true);
    expect(find.text('家长验证 PIN 后确认'), findsNothing);
    final deadline = app.state.read(parentAuthorizedUntilProvider);
    await app.editor();
    await app.save();
    await tester.pageBack();
    await app.settle();
    expect(app.state.read(activeParentFamilyProvider), 'family');
    expect(app.state.read(parentAuthorizedUntilProvider), deadline);
    expect(app.family.released, isEmpty);
  });

  testWidgets('提交页已关闭时迟到的 PIN 只归还旧回执', (tester) async {
    final app = _App(tester);
    await app.open();
    final delayed = Completer<ParentPinVerification>();
    app.family.pendingPin = delayed;
    await app.tap('家长验证 PIN 后确认');
    await tester.enterText(find.byType(TextField), '2468');
    await app.tap('验证');
    await tester.pageBack();
    await app.settle();
    delayed.complete(
      ParentPinVerification(
        verified: true,
        remainingAttempts: 5,
        authorizedUntil: DateTime.now().add(const Duration(minutes: 10)),
        serverAuthorizedUntil: app.family.serverDeadline,
      ),
    );
    await app.settle();
    app.expectReturned();
    expect(app.data.remote.requests, isEmpty);
  });

  testWidgets('第一份核对的迟到回执不能结束重新验证后的第二次核对', (tester) async {
    final app = _App(tester);
    await app.open();
    await app.pin();
    final waiting = Completer<Map<String, dynamic>>();
    app.data.remote.saving = () => waiting.future;
    await app.editor();
    await app.save(waitForReply: false);
    expect(app.data.remote.requests, hasLength(1));
    await tester.binding.handlePopRoute();
    await app.settle();
    app.expectReturned();
    await app.tap('孩子提交');
    await app.pin();
    waiting.completeError(TimeoutException('late'));
    await app.settle();
    expect(app.state.read(activeParentFamilyProvider), 'family');
    expect(app.family.released, hasLength(1));
    await tester.pageBack();
    await app.settle();
    expect(app.family.released, hasLength(2));
  });

  for (final change in ['account', 'revision', 'family', 'renewal']) {
    testWidgets('临时核对不能清除之后的授权 $change', (tester) async {
      final app = _App(tester);
      await app.open();
      await app.pin();
      final old = app.state.read(parentAuthorizedUntilProvider)!;
      switch (change) {
        case 'account':
          app.state.read(_owner.notifier).state = 'another-owner';
        case 'revision':
          app.state.read(parentAuthorizationRevisionProvider.notifier).state++;
        case 'family':
          app.state.read(parentFamilyIdProvider.notifier).state =
              'other-family';
        case 'renewal':
          app.state.read(parentAuthorizedUntilProvider.notifier).state = old
              .add(const Duration(minutes: 1));
      }
      await tester.pageBack();
      await app.settle();
      expect(app.family.released, isEmpty);
      expect(app.state.read(parentModeProvider), isTrue);
    });
  }
}

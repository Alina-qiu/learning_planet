import 'dart:async';
import 'dart:io';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/data/offline_task_repository.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'package:learning_planet/features/tasks/data/task_sync_remote.dart';
import 'package:learning_planet/features/tasks/domain/task_start_origin.dart';
import 'package:learning_planet/features/wrong_questions/data/review_repository.dart';
import 'package:learning_planet/features/wrong_questions/presentation/review_session_screen.dart';
import 'offline_tasks_test.dart' show FakeTaskRemote, clone;

class ReviewRemote extends FakeTaskRemote implements ReviewTaskSyncRemote {
  ReviewRemote(super.now) {
    seed('child');
    tasks['task-child']!['source_type'] = 'automatic_wrong_review';
  }
  final item = <String, dynamic>{
    'wrong_question_id': 'question',
    'question_version': 0,
    'sequence': 1,
    'prompt': '2+2',
    'result': null,
    'review_kind': 'question',
  };
  bool conflictNext = false;
  Completer<void>? applyEntered, applyBarrier;
  Completer<Map<String, dynamic>>? nextReview;
  Completer<void>? reviewEntered;
  Completer<void>? snapshotEntered;
  int snapshotReads = 0;
  @override
  Future<Map<String, dynamic>> snapshot(String childId) {
    snapshotReads++;
    if (snapshotEntered != null && !snapshotEntered!.isCompleted) {
      snapshotEntered!.complete();
    }
    return super.snapshot(childId);
  }

  Map<String, dynamic> review() => clone({
    'task': tasks['task-child'],
    'items': tasks['task-child']!['review_waiting_for_due'] == true
        ? []
        : [item],
  });
  @override
  Future<Map<String, dynamic>> reviewSnapshot(String taskId) async {
    final delayed = nextReview;
    if (delayed != null) {
      nextReview = null;
      reviewEntered?.complete();
      return delayed.future;
    }
    check();
    return review();
  }

  @override
  Future<Map<String, dynamic>> apply(Map<String, dynamic> command) async {
    check();
    requests.add(clone(command));
    if (applyEntered != null && !applyEntered!.isCompleted) {
      applyEntered!.complete();
    }
    await applyBarrier?.future;
    final task = tasks['task-child']!, wallet = wallets['child']!;
    Map<String, dynamic> response(String outcome) => clone({
      'outcome': outcome,
      'reason': '另一台设备已修改复习',
      'task': task,
      'wallet': wallet,
      'server_at': now().toIso8601String(),
      'review': review(),
    });
    if (conflictNext ||
        (command['kind'] == 'review_start' &&
            !receipts.containsKey(command['command_id']) &&
            command['expected_version'] != task['sync_version'])) {
      return response('conflict');
    }
    if (!receipts.containsKey(command['command_id'])) {
      switch (command['kind']) {
        case 'review_start' || 'review_resume':
          task['status'] = 'in_progress';
        case 'review_pause':
          task['status'] = 'paused';
        case 'review_answer':
          item.addAll({
            'result': true,
            'answer_text': command['answer'],
            'accepted_answers': ['4'],
          });
        case 'review_complete':
          task['status'] = 'completed';
          wallet['coin_balance'] += 5;
          wallet['xp'] += 5;
        default:
          throw StateError('Unexpected test request');
      }
      task['sync_version'] = (task['sync_version'] as int) + 1;
      receipts[command['command_id'] as String] = clone(command);
    }
    if (failAfterCommit) {
      failAfterCommit = false;
      throw const SocketException('Reply lost');
    }
    return response('applied');
  }
}

class LiveReview implements ReviewRepository {
  LiveReview(this.remote);
  final ReviewRemote remote;
  Map<String, dynamic> Function(Map<String, dynamic>)? onOverview;
  @override
  Future<Map<String, dynamic>> overview(String childId) async {
    remote.check();
    final data = <String, dynamic>{
      'task_id': 'task-child',
      'due': 3,
      'backlog': 0,
      'family_day': '2026-11-04',
      'timezone': 'Asia/Shanghai',
      'server_at': '2026-11-04T15:59:50Z',
      'valid_until': '2026-11-04T16:00:00Z',
    };
    return onOverview?.call(data) ?? data;
  }

  @override
  Future<Map<String, dynamic>> task(String taskId) =>
      remote.reviewSnapshot(taskId);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late OfflineStore store;
  late OfflineTaskRepository tasks;
  late CachedReviewRepository reviews;
  late ReviewRemote remote;
  late DateTime now;
  String? owner;
  void repositories() {
    tasks = OfflineTaskRepository(
      store: store,
      remote: remote,
      live: const UnconfiguredTaskRepository(),
      accountId: () => owner,
      clock: () => now,
      autoSync: false,
    )..setForeground(false);
    reviews = CachedReviewRepository(
      LiveReview(remote),
      store,
      () => owner,
      tasks: tasks,
    );
  }

  setUp(() async {
    now = DateTime.utc(2026, 11, 4, 8);
    owner = 'parent';
    store = OfflineStore(NativeDatabase.memory());
    remote = ReviewRemote(() => now);
    repositories();
    await tasks.loadTasks('child');
    await reviews.task('task-child');
    remote.online = false;
  });
  tearDown(() async {
    await tasks.dispose();
    await store.close();
  });

  test(
    'offline today overview retires at family midnight across a restart',
    () async {
      remote.online = true;
      expect((await reviews.overview('child'))['due'], 3);
      remote.online = false;
      now = now.add(const Duration(seconds: 9));
      final sameDay = await reviews.overview('child');
      expect(sameDay['task_id'], 'task-child');
      expect(sameDay['offline_cache'], isTrue);
      now = now.add(const Duration(seconds: 1));
      final reopened = CachedReviewRepository(
        LiveReview(remote),
        store,
        () => owner,
        tasks: tasks,
      );
      await expectLater(reopened.overview('child'), throwsStateError);
    },
  );

  test(
    'undated legacy overview cannot present yesterday as today offline',
    () async {
      await store.write(owner!, 'review-overview:child', {
        'task_id': 'old',
        'due': 3,
        'backlog': 0,
      });
      await expectLater(reviews.overview('child'), throwsStateError);
    },
  );

  test(
    'an online read spanning generation retries once and returns the current family day',
    () async {
      remote.online = true;
      var calls = 0;
      final live = LiveReview(remote)
        ..onOverview = (data) {
          now = now.add(const Duration(seconds: 12));
          if (++calls == 1) return data;
          return {
            ...data,
            'task_id': 'new-task',
            'family_day': '2026-11-05',
            'server_at': '2026-11-04T16:05:00Z',
            'valid_until': '2026-11-05T16:00:00Z',
          };
        };
      final repo = CachedReviewRepository(
        live,
        store,
        () => owner,
        tasks: tasks,
      );
      expect((await repo.overview('child'))['task_id'], 'new-task');
      expect(calls, 2);
      remote.online = false;
      expect((await repo.overview('child'))['task_id'], 'new-task');
    },
  );

  test(
    'a continuously stale online response offers a retry without an infinite loop',
    () async {
      remote.online = true;
      var calls = 0;
      final live = LiveReview(remote)
        ..onOverview = (data) {
          calls++;
          now = now.add(const Duration(seconds: 12));
          return data;
        };
      final repo = CachedReviewRepository(
        live,
        store,
        () => owner,
        tasks: tasks,
      );
      await expectLater(
        repo.overview('child'),
        throwsA(
          isA<ReviewOverviewExpired>().having(
            (error) => error.message,
            'current day retry',
            '复习安排已更新，请重试',
          ),
        ),
      );
      expect(calls, 2);
    },
  );

  test(
    'offline today link needs the same confirmed timezone and a usable clock',
    () async {
      remote.online = true;
      await reviews.overview('child');
      remote.online = false;
      final original = now;
      now = now.subtract(const Duration(minutes: 2));
      await expectLater(
        reviews.overview('child'),
        throwsA(isA<ReviewOverviewExpired>()),
      );
      now = original;
      final taskCache = (await store.read(owner!, 'tasks:child'))!;
      await store.write(owner!, 'tasks:child', {
        ...taskCache,
        'timezone': 'America/New_York',
      });
      await expectLater(
        reviews.overview('child'),
        throwsA(isA<ReviewOverviewExpired>()),
      );
    },
  );

  test(
    'a late previous-day overview cannot displace the new family day',
    () async {
      final fresh = {
        'task_id': 'today',
        'due': 1,
        'backlog': 0,
        'timezone': 'Asia/Shanghai',
        'family_day': '2026-11-05',
        'server_at': '2026-11-04T16:05:00Z',
        'valid_until': '2026-11-05T16:00:00Z',
        'requested_at': now.toIso8601String(),
      };
      await store.write(owner!, 'review-overview:child', fresh);
      remote.online = true;
      expect((await reviews.overview('child'))['task_id'], 'today');
      remote.online = false;
      expect((await reviews.overview('child'))['task_id'], 'today');
    },
  );
  Future<void> queueAnswer() async {
    await reviews.transition('task-child', 'start');
    await reviews.answer('task-child', 'question', '4', 'answer-command');
  }

  test(
    'an explicitly opened review keeps its child while the home shows a sibling',
    () async {
      remote.online = true;
      remote.seed('sibling');
      await tasks.loadTasks('sibling');
      remote.online = false;
      await reviews.transition('task-child', 'start');
      await tasks.start('task-sibling');
      final rows = await store.commands('parent');
      expect(rows.map((row) => row['child_id']), ['child', 'sibling']);
      expect(rows.map((row) => row['task_id']), ['task-child', 'task-sibling']);
    },
  );

  Future<void> restoreAfterHiddenSnapshot() async {
    remote.online = true;
    final original = remote.tasks.remove('task-child')!;
    await tasks.synchronize('child');
    expect(await tasks.loadTasks('child'), isEmpty);
    remote.tasks['task-child'] = {...original, 'sync_version': 2};
  }

  test(
    'revived review starts directly from the hub with the withdrawn task list still cached',
    () async {
      await restoreAfterHiddenSnapshot();
      final preview = await reviews.task('task-child');
      expect(preview['items'], hasLength(1));
      await startReviewWithOrigin(
        reviews,
        'task-child',
        TaskStartOrigin.childMode,
      );
      expect(remote.requests.single['kind'], 'review_start');
      expect(remote.requests.single['expected_version'], 2);
      expect(
        (await reviews.task('task-child'))['task']['status'],
        'in_progress',
      );
      expect(await store.commands('parent'), isEmpty);
    },
  );

  test(
    'a revived review cannot borrow a missing task lease or start under a different account',
    () async {
      await restoreAfterHiddenSnapshot();
      await reviews.task('task-child');
      remote.online = false;
      final before = remote.snapshotReads;
      await expectLater(
        reviews.transition('task-child', 'start'),
        throwsStateError,
      );
      expect(remote.snapshotReads, before);
      expect(await store.commands('parent'), isEmpty);

      remote.online = true;
      remote.snapshotEntered = Completer();
      remote.snapshotBarrier = Completer();
      final starting = expectLater(
        reviews.transition('task-child', 'start'),
        throwsStateError,
      );
      await remote.snapshotEntered!.future;
      owner = 'other';
      tasks.scopeChanged();
      remote.snapshotBarrier!.complete();
      await starting;
      expect(remote.requests, isEmpty);
      expect(await store.commands('parent'), isEmpty);
      expect(await store.commands('other'), isEmpty);
      expect(await store.read('other', 'tasks:child'), isNull);
    },
  );

  test(
    'losing connectivity during a refresh leaves the withdrawn task list empty',
    () async {
      await restoreAfterHiddenSnapshot();
      remote.snapshotEntered = Completer();
      remote.snapshotBarrier = Completer();
      final starting = expectLater(
        reviews.transition('task-child', 'start'),
        throwsStateError,
      );
      await remote.snapshotEntered!.future;
      remote.online = false;
      remote.snapshotBarrier!.completeError(const SocketException('offline'));
      await starting;
      expect((await store.read('parent', 'tasks:child'))!['tasks'], isEmpty);
      expect(remote.requests, isEmpty);
      expect(await store.commands('parent'), isEmpty);
    },
  );

  test(
    'a permission denial during the new list read removes the review and propagates',
    () async {
      await restoreAfterHiddenSnapshot();
      remote.snapshotEntered = Completer();
      remote.snapshotBarrier = Completer();
      final starting = expectLater(
        reviews.transition('task-child', 'start'),
        throwsA(
          isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
        ),
      );
      await remote.snapshotEntered!.future;
      remote.snapshotBarrier!.completeError(
        const PostgrestException(
          message: 'Child access required',
          code: '42501',
        ),
      );
      await starting;
      expect(await store.read('parent', 'tasks:child'), isNull);
      expect(await store.read('parent', 'review-task:task-child'), isNull);
      expect(remote.requests, isEmpty);
      expect(await store.commands('parent'), isEmpty);
    },
  );

  test(
    'a fresh review task-list read waits for a request begun earlier and fetches again',
    () async {
      remote.online = true;
      remote.snapshotEntered = Completer();
      remote.snapshotBarrier = Completer();
      final inFlight = tasks.synchronize('child');
      await remote.snapshotEntered!.future;
      final before = remote.snapshotReads;
      final fresh = tasks.synchronize('child', freshSnapshot: true);
      remote.snapshotBarrier!.complete();
      await Future.wait([inFlight, fresh]);
      expect(remote.snapshotReads, before + 1);
    },
  );

  test(
    'online start refreshes a previously cached preview and confirms it',
    () async {
      remote.online = true;
      remote.tasks['task-child']!['sync_version'] = 8;
      remote.item.addAll({'prompt': '7+6', 'question_version': 2});
      await startReviewWithOrigin(
        reviews,
        'task-child',
        TaskStartOrigin.childMode,
      );
      final start = remote.requests.single;
      expect(start['expected_version'], 8);
      expect(start['start_origin'], 'child_mode');
      expect(await store.commands('parent'), isEmpty);
      final data = await reviews.task('task-child');
      expect(data['task']['status'], 'in_progress');
      expect(data['items'][0]['prompt'], '7+6');
      await expectLater(
        reviews.answer(
          'task-child',
          'question',
          '4',
          'old',
          questionVersion: 0,
        ),
        throwsStateError,
      );
      expect(await store.commands('parent'), isEmpty);
    },
  );

  test(
    'an open preview with no remaining due questions cannot start',
    () async {
      remote.online = true;
      remote.tasks['task-child']!.addAll({
        'review_waiting_for_due': true,
        'sync_version': 8,
        'status': 'skipped',
      });
      await expectLater(
        reviews.transition('task-child', 'start'),
        throwsStateError,
      );
      expect(remote.requests, isEmpty);
      expect(await store.commands('parent'), isEmpty);
      remote.online = false;
      final data = await reviews.task('task-child');
      expect(data['items'], isEmpty);
      expect(data['task']['review_waiting_for_due'], true);
      await expectLater(
        reviews.transition('task-child', 'start'),
        throwsStateError,
      );
    },
  );

  test(
    'a changed question keeps the offline draft attached to the old prompt until adoption',
    () async {
      await queueAnswer();
      await reviews.complete('task-child', 'finish');
      remote.tasks['task-child']!['sync_version'] = 8;
      remote.item.addAll({'prompt': '7+6', 'question_version': 2});
      remote.online = true;
      await tasks.synchronize('child');
      final conflict = await reviews.task('task-child');
      expect(conflict['sync_conflict'], true);
      expect(conflict['items'][0]['prompt'], '2+2');
      expect(conflict['items'][0]['question_version'], 0);
      expect(conflict['items'][0]['conflict_answer'], '4');
      expect(remote.requests.map((row) => row['kind']), ['review_start']);
      expect(remote.receipts, isEmpty);
      expect((await tasks.loadWallet('child')).coins, 100);
      await tasks.acceptServer('child', 'task-child');
      final fresh = await reviews.task('task-child');
      expect(fresh['sync_conflict'], false);
      expect(fresh['items'][0]['prompt'], '7+6');
      expect(fresh['items'][0]['conflict_answer'], isNull);
      expect(fresh['items'][0]['result'], isNull);
      expect(await store.commands('parent'), isEmpty);
    },
  );

  test(
    'a late preview cannot replace the snapshot after the offline start',
    () async {
      final pending = Completer<Map<String, dynamic>>();
      remote.nextReview = pending;
      remote.reviewEntered = Completer<void>();
      final reading = reviews.task('task-child');
      await remote.reviewEntered!.future;
      await queueAnswer();
      remote.item.addAll({'prompt': '7+6', 'question_version': 2});
      remote.tasks['task-child']!['sync_version'] = 8;
      pending.complete(remote.review());
      final original = await reading;
      expect(original['items'][0]['prompt'], '2+2');
      expect(original['items'][0]['pending_answer'], '4');
      expect(original['items'][0]['question_version'], 0);
    },
  );

  test(
    'offline review saves answers immediately without grading or changing the wallet',
    () async {
      await queueAnswer();
      final data = await reviews.task('task-child'),
          item = (data['items'] as List).single as Map;
      expect(item['result'], isNull);
      expect(item['pending_answer'], '4');
      expect(item['accepted_answers'], isNull);
      expect((await tasks.loadWallet('child')).coins, 100);
      expect((await store.commands('parent')).length, 2);
      expect(
        (await store.read(
          'parent',
          'review-task:task-child',
        ))!['items'][0]['pending_answer'],
        isNull,
      );
      await reviews.answer('task-child', 'question', '4', 'duplicate-command');
      expect((await store.commands('parent')).length, 2);
      await expectLater(
        reviews.answer('task-child', 'question', '5', 'changed-command'),
        throwsStateError,
      );
      await reviews.complete('task-child', 'completion');
      await reviews.complete('task-child', 'duplicate');
      expect((await reviews.task('task-child'))['local_completion'], true);
      expect((await tasks.loadWallet('child')).coins, 100);
    },
  );
  test(
    'review cannot finish unanswered, pause then answer, or use an expired lease',
    () async {
      await reviews.transition('task-child', 'start');
      await expectLater(
        reviews.complete('task-child', 'finish'),
        throwsStateError,
      );
      await reviews.transition('task-child', 'pause');
      await expectLater(
        reviews.answer('task-child', 'question', '4', 'answer'),
        throwsStateError,
      );
      await reviews.transition('task-child', 'resume');
      now = now.add(const Duration(days: 8));
      await expectLater(
        reviews.answer('task-child', 'question', '4', 'answer'),
        throwsStateError,
      );
      expect((await store.commands('parent')).length, 3);
    },
  );
  test(
    'review answer UUID and completion survive a real SQLite restart',
    () async {
      final dir = await Directory.systemTemp.createTemp('planet-review-');
      final file = File('${dir.path}/review.sqlite');
      await tasks.dispose();
      await store.close();
      store = OfflineStore(NativeDatabase(file));
      repositories();
      remote.online = true;
      await tasks.loadTasks('child');
      await reviews.task('task-child');
      remote.online = false;
      await queueAnswer();
      await reviews.complete('task-child', 'finish');
      final before = await store.commands('parent');
      await tasks.dispose();
      await store.close();
      store = OfflineStore(NativeDatabase(file));
      repositories();
      expect(
        (await store.commands('parent')).map((r) => r['command_id']),
        before.map((r) => r['command_id']),
      );
      expect((await reviews.task('task-child'))['local_completion'], true);
      remote.online = true;
      await tasks.synchronize('child');
      expect(await store.commands('parent'), isEmpty);
      expect((await tasks.loadWallet('child')).coins, 105);
      await tasks.dispose();
      await store.close();
      store = OfflineStore(NativeDatabase.memory());
      repositories();
      await dir.delete(recursive: true);
    },
  );
  test(
    'lost reply retries original UUID and commits server answer with queue acknowledgement',
    () async {
      await queueAnswer();
      await reviews.complete('task-child', 'finish');
      remote.online = true;
      remote.failAfterCommit = true;
      await tasks.synchronize('child');
      expect((await store.commands('parent')).length, 3);
      await tasks.synchronize('child');
      expect(await store.commands('parent'), isEmpty);
      expect(
        remote.requests[0]['command_id'],
        remote.requests[1]['command_id'],
      );
      final data = await reviews.task('task-child');
      expect(data['local_completion'], false);
      expect(data['items'][0]['result'], true);
      expect(data['items'][0]['pending_answer'], isNull);
      expect((await tasks.loadWallet('child')).coins, 105);
      await tasks.synchronize('child');
      expect((await tasks.loadWallet('child')).coins, 105);
    },
  );
  test(
    'conflict keeps local answer until successful server adoption, including offline failures',
    () async {
      await queueAnswer();
      remote.online = true;
      remote.conflictNext = true;
      await tasks.synchronize('child');
      expect(
        (await store.commands('parent')).every((r) => r['state'] == 'conflict'),
        true,
      );
      expect((await reviews.task('task-child'))['sync_conflict'], true);
      await expectLater(
        reviews.transition('task-child', 'start'),
        throwsStateError,
      );
      remote.online = false;
      await expectLater(
        tasks.acceptServer('child', 'task-child'),
        throwsA(isA<SocketException>()),
      );
      expect((await store.commands('parent')).length, 2);
      remote.online = true;
      await tasks.acceptServer('child', 'task-child');
      expect(await store.commands('parent'), isEmpty);
      expect((await reviews.task('task-child'))['sync_conflict'], false);
    },
  );
  test(
    'privacy cleanup removes answers and blocks an in-flight reply from resurrecting them',
    () async {
      await queueAnswer();
      await store.enqueue('other', 'child', {
        'command_id': 'other',
        'task_id': 'other',
        'kind': 'review_answer',
      });
      await store.enqueue('parent', 'sibling', {
        'command_id': 'ordinary',
        'task_id': 'ordinary',
        'kind': 'start',
      });
      remote.online = true;
      remote.applyEntered = Completer();
      remote.applyBarrier = Completer();
      final syncing = tasks.synchronize('child');
      await remote.applyEntered!.future;
      await store.removeReviewCache('parent');
      remote.applyBarrier!.complete();
      // The ordinary fixture is deliberately unsynchronized and has no snapshot.
      await syncing;
      expect(await store.read('parent', 'review-task:task-child'), isNull);
      expect((await store.commands('parent')).map((r) => r['command_id']), [
        'ordinary',
      ]);
      expect((await store.commands('other')).single['command_id'], 'other');
      expect(
        remote.requests.where((r) => r['kind'] == 'review_answer'),
        isEmpty,
      );
    },
  );
  test(
    'server adoption cannot silently discard commands queued while fetching',
    () async {
      await queueAnswer();
      remote.online = true;
      remote.snapshotEntered = Completer();
      remote.snapshotBarrier = Completer();
      final adoption = tasks.acceptServer('child', 'task-child');
      final rejected = expectLater(adoption, throwsStateError);
      await remote.snapshotEntered!.future;
      await reviews.complete('task-child', 'finish');
      remote.snapshotBarrier!.complete();
      await rejected;
      expect((await store.commands('parent')).length, 3);
    },
  );
  test(
    'account switch and child deletion cannot access or replay cached review answers',
    () async {
      await queueAnswer();
      owner = 'other';
      tasks.scopeChanged();
      await expectLater(
        reviews.task('task-child'),
        throwsA(isA<SocketException>()),
      );
      await expectLater(
        reviews.answer('task-child', 'question', '4', 'new'),
        throwsStateError,
      );
      expect((await store.commands('parent')).length, 2);
      owner = 'parent';
      tasks.scopeChanged();
      await tasks.forgetChild('child');
      expect(await store.commands('parent'), isEmpty);
      expect(await store.read('parent', 'review-task:task-child'), isNull);
    },
  );
  test(
    'late older review snapshot cannot roll back a confirmed answer',
    () async {
      final older = remote.review();
      await queueAnswer();
      remote.online = true;
      await tasks.synchronize('child');
      await store.writeReviewCache(
        'parent',
        'review-task:task-child',
        older,
        store.reviewGeneration('parent'),
      );
      expect(
        (await store.read(
          'parent',
          'review-task:task-child',
        ))!['items'][0]['result'],
        true,
      );
    },
  );
  testWidgets(
    'pending review completion shows saved answer and no confirmed reward at narrow width',
    (tester) async {
      await tester.runAsync(() async {
        await queueAnswer();
        await reviews.complete('task-child', 'finish');
      });
      final data = await tester.runAsync(() => reviews.task('task-child'));
      final localTasks = await tester.runAsync(() => tasks.loadTasks('child'));
      tester.view.physicalSize = const Size(320, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRepositoryProvider.overrideWithValue(tasks),
            reviewRepositoryProvider.overrideWithValue(reviews),
            reviewTaskProvider.overrideWith((ref, taskId) async => data!),
            tasksProvider.overrideWith((ref, childId) async => localTasks!),
            taskSyncStateProvider.overrideWith(
              (ref) => Stream.value(tasks.state),
            ),
          ],
          child: MaterialApp(
            theme: ThemeData(splashFactory: InkRipple.splashFactory),
            home: const ReviewSessionScreen(
              taskId: 'task-child',
              childId: 'child',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('完成操作已保存在本机，等待服务端判题与结算。'), findsOneWidget);
      expect(find.text('你的答案：4'), findsOneWidget);
      expect(find.text('复习已完成，奖励已由服务端确认'), findsNothing);
      expect(find.text('回答正确 ✓'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}

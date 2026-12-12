import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:learning_planet/core/offline/network_failure.dart';
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/auth_family/data/offline_family_repository.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/data/offline_task_repository.dart';
import 'package:learning_planet/features/tasks/data/task_repository.dart';
import 'package:learning_planet/features/tasks/data/task_sync_remote.dart';
import 'package:learning_planet/features/tasks/domain/task.dart';
import 'package:learning_planet/features/tasks/domain/task_start_origin.dart';
import 'package:learning_planet/features/tasks/domain/task_sync_state.dart';
import 'package:learning_planet/features/tasks/presentation/task_sync_banner.dart';

Map<String, dynamic> clone(Map<String, dynamic> data) =>
    jsonDecode(jsonEncode(data)) as Map<String, dynamic>;

class FakeTaskRemote implements TaskSyncRemote {
  FakeTaskRemote(this.now);
  final DateTime Function() now;
  bool online = true, failAfterCommit = false, forbidden = false;
  Completer<void>? snapshotBarrier;
  final receipts = <String, Map<String, dynamic>>{};
  final requests = <Map<String, dynamic>>[];
  String timezone = 'Asia/Shanghai';
  final tasks = <String, Map<String, dynamic>>{};
  final wallets = <String, Map<String, dynamic>>{};

  void seed(String child, {int minimum = 0}) {
    tasks['task-$child'] = {
      'id': 'task-$child',
      'child_id': child,
      'title': '学习任务',
      'status': 'ready',
      'coin_reward': 10,
      'xp_reward': 20,
      'due_date': '2026-09-16',
      'accumulated_seconds': 0,
      'active_started_at': null,
      'minimum_seconds': minimum,
      'sync_version': 0,
    };
    wallets[child] = {'coin_balance': 100, 'frozen_balance': 0, 'xp': 200};
  }

  void check() {
    if (forbidden) {
      throw const PostgrestException(
        message: 'Child access required',
        code: '42501',
      );
    }
    if (!online) throw const SocketException('Offline');
  }

  @override
  Future<Map<String, dynamic>> snapshot(String childId) async {
    check();
    await snapshotBarrier?.future;
    return clone({
      'lease_id': 'lease-$childId',
      'lease_expires_at': now().add(const Duration(days: 7)).toIso8601String(),
      'server_at': now().toIso8601String(),
      'timezone': timezone,
      'day': '2026-09-16',
      'tasks': tasks.values
          .where((task) => task['child_id'] == childId)
          .toList(),
      'wallet': wallets[childId],
    });
  }

  @override
  Future<Map<String, dynamic>> apply(Map<String, dynamic> command) async {
    check();
    requests.add(clone(command));
    final task = tasks[command['task_id']]!;
    final wallet = wallets[task['child_id']]!;
    Map<String, dynamic> result(String outcome) => clone({
      'outcome': outcome,
      'reason': '另一台设备已修改任务',
      'task': task,
      'wallet': wallet,
      'server_at': now().toIso8601String(),
    });
    final id = command['command_id'] as String;
    if (receipts.containsKey(id)) {
      return result(receipts[id]!['outcome'] as String);
    }
    final expected = command['predecessor_id'] == null
        ? command['expected_version']
        : receipts[command['predecessor_id']]?['version'];
    if (task['status'] == 'completed') {
      receipts[id] = {
        'outcome': 'already_completed',
        'version': task['sync_version'],
      };
      return result('already_completed');
    }
    if (task['status'] == 'abandoned') {
      if (command['kind'] != 'abandon') return result('conflict');
      receipts[id] = {
        'outcome': 'already_abandoned',
        'version': task['sync_version'],
      };
      return result('already_abandoned');
    }
    if (expected != task['sync_version'] || task['status'] == 'skipped') {
      return result('conflict');
    }
    final at = DateTime.parse(command['occurred_at'] as String);
    if (['pause', 'complete', 'abandon'].contains(command['kind'])) {
      final active = task['active_started_at'];
      task['accumulated_seconds'] =
          (task['accumulated_seconds'] as int) +
          (active == null
              ? 0
              : at.difference(DateTime.parse(active as String)).inSeconds);
    }
    task['status'] = switch (command['kind']) {
      'start' || 'resume' => 'in_progress',
      'pause' => 'paused',
      'complete' => 'completed',
      'abandon' => 'abandoned',
      _ => throw StateError('Invalid command'),
    };
    task['active_started_at'] =
        command['kind'] == 'start' || command['kind'] == 'resume'
        ? command['occurred_at']
        : null;
    task['sync_version'] = (task['sync_version'] as int) + 1;
    if (command['kind'] == 'abandon') {
      task['abandoned_at'] = command['occurred_at'];
    }
    if (command['kind'] == 'complete') {
      wallet['coin_balance'] = (wallet['coin_balance'] as int) + 10;
      wallet['xp'] = (wallet['xp'] as int) + 20;
    }
    receipts[id] = {'outcome': 'applied', 'version': task['sync_version']};
    if (failAfterCommit) {
      failAfterCommit = false;
      throw const SocketException('Lost acknowledgement');
    }
    return result('applied');
  }
}

class _HeldSnapshotReply extends FakeTaskRemote {
  _HeldSnapshotReply(super.now);
  final captured = Completer<void>();
  final deliver = Completer<void>();
  int snapshots = 0;

  @override
  Future<Map<String, dynamic>> snapshot(String childId) async {
    final response = await super.snapshot(childId);
    if (++snapshots == 1) {
      captured.complete();
      await deliver.future;
    }
    return response;
  }
}

class _MeasuredTaskStore extends OfflineStore {
  _MeasuredTaskStore(super.executor);
  int fullReads = 0, summaries = 0;
  final queues = <String?>[];
  Future<void> Function()? afterSummary;
  Future<void> Function()? afterEnqueue;
  Future<void> Function(String child)? afterDeletionRead;
  void Function()? afterTasks;

  void resetCounts() {
    fullReads = summaries = 0;
    queues.clear();
  }

  @override
  Future<Map<String, dynamic>?> read(String owner, String key) async {
    final value = await super.read(owner, key);
    if (key.startsWith('tasks:')) {
      fullReads++;
      afterTasks?.call();
    }
    return value;
  }

  @override
  Future<Map<String, dynamic>?> readTaskSummary(
    String owner,
    String childId,
  ) async {
    final value = await super.readTaskSummary(owner, childId);
    summaries++;
    await afterSummary?.call();
    return value;
  }

  @override
  Future<List<Map<String, dynamic>>> commands(String owner, {String? childId}) {
    queues.add(childId);
    return super.commands(owner, childId: childId);
  }

  @override
  Future<bool> isChildDeleted(String childId) async {
    final deleted = await super.isChildDeleted(childId);
    await afterDeletionRead?.call(childId);
    return deleted;
  }

  @override
  Future<void> enqueue(
    String owner,
    String childId,
    Map<String, dynamic> command,
  ) async {
    await super.enqueue(owner, childId, command);
    await afterEnqueue?.call();
  }
}

void main() {
  late OfflineStore store;
  late _MeasuredTaskStore measured;
  late OfflineTaskRepository repository;
  late FakeTaskRemote remote;
  late DateTime now;
  String? owner;
  OfflineTaskRepository make({bool automatic = false}) => OfflineTaskRepository(
    store: store,
    remote: remote,
    live: const UnconfiguredTaskRepository(),
    accountId: () => owner,
    clock: () => now,
    autoSync: automatic,
    syncInterval: const Duration(milliseconds: 30),
  );

  setUp(() async {
    now = DateTime.utc(2026, 9, 16, 8);
    owner = 'user-a';
    store = measured = _MeasuredTaskStore(NativeDatabase.memory());
    remote = FakeTaskRemote(() => now)..seed('child');
    repository = make()..setForeground(false);
    await repository.loadTasks('child');
  });
  tearDown(() async {
    await repository.dispose();
    await store.close();
  });

  Future<void> offline() async {
    remote.online = false;
    now = now.add(const Duration(seconds: 11));
    await repository.synchronize('child');
  }

  test(
    'cold home readers share one guarded snapshot and ordered outbox; wallet-only stays small',
    () async {
      remote.seed('second');
      await repository.loadTasks('second');
      await repository.start('task-second');
      await repository.loadTasks('child');
      await repository.start('task-child');
      await repository.complete('task-child');
      await repository.dispose();
      repository = make()..setForeground(false);
      measured.resetCounts();

      final (wallet, day, tasks) = await (
        repository.loadWallet('child'),
        repository.today('child'),
        repository.loadTasks('child'),
      ).wait;
      expect(tasks.single.id, 'task-child');
      expect(tasks.single.status, TaskStatus.completed);
      expect((wallet.coins, wallet.xp), (100, 200));
      expect(day, DateTime(2026, 9, 16));
      expect(repository.state.pending, 3);
      expect(repository.displayTime('child'), now);
      expect((measured.fullReads, measured.summaries), (1, 0));
      expect(measured.queues, [null]);

      measured.resetCounts();
      now = now.add(const Duration(hours: 9));
      final (balance, tomorrow) = await (
        repository.loadWallet('child'),
        repository.today('child'),
      ).wait;
      expect(balance.coins, 100);
      expect(tomorrow, DateTime(2026, 9, 17));
      expect((measured.fullReads, measured.summaries), (0, 1));
      expect(measured.queues, isEmpty);
    },
  );

  test(
    'tasks joining an active wallet summary get a complete snapshot',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      measured.afterSummary = () {
        entered.complete();
        return release.future;
      };
      final balance = repository.loadWallet('child');
      await entered.future;
      final tasks = repository.loadTasks('child');
      release.complete();
      expect((await balance).coins, 100);
      expect((await tasks).single.id, 'task-child');
    },
  );

  test(
    'an owner or privacy change during a shared read hides all home fields',
    () async {
      for (final changeOwner in [false, true]) {
        owner = 'user-a';
        measured.afterTasks = () {
          if (changeOwner) {
            owner = 'user-b';
          } else {
            store.privacyGeneration++;
          }
        };
        await Future.wait([
          expectLater(repository.loadWallet('child'), throwsStateError),
          expectLater(repository.today('child'), throwsStateError),
          expectLater(repository.loadTasks('child'), throwsStateError),
        ]);
      }
    },
  );

  test(
    'offline intervals persist, exclude pauses, and do not mint local rewards',
    () async {
      remote.tasks['task-child']!['minimum_seconds'] = 60;
      await repository.synchronize('child');
      await offline();
      await repository.start('task-child');
      now = now.add(const Duration(seconds: 20));
      await repository.pause('task-child');
      now = now.add(const Duration(seconds: 100));
      await repository.resume('task-child');
      now = now.add(const Duration(seconds: 60));
      await repository.complete('task-child');
      await repository.complete('task-child');
      final task = (await repository.loadTasks('child')).single;
      expect(task.status, TaskStatus.completed);
      expect(task.accumulatedSeconds, 80);
      expect((await repository.loadWallet('child')).coins, 100);
      final rows = await store.commands('user-a');
      expect(rows.length, 4);
      expect(rows.map((row) => row['command_id']).toSet().length, 4);
      expect(
        (rows[1]['command'] as Map)['predecessor_id'],
        rows[0]['command_id'],
      );
      remote.online = true;
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect((await repository.loadWallet('child')).coins, 110);
      expect(remote.tasks['task-child']!['accumulated_seconds'], 80);
      await repository.synchronize('child');
      expect((await repository.loadWallet('child')).coins, 110);
    },
  );

  test(
    'SQLite file survives repository and database restart with original UUIDs',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'learning-planet-offline-test-',
      );
      final file = File(
        '${directory.path}${Platform.pathSeparator}cache.sqlite',
      );
      await repository.dispose();
      await store.close();
      store = OfflineStore(NativeDatabase(file));
      repository = make()..setForeground(false);
      await repository.loadTasks('child');
      await offline();
      await repository.start('task-child');
      await repository.complete('task-child');
      final ids = (await store.commands(
        'user-a',
      )).map((row) => row['command_id']).toList();
      await repository.dispose();
      await store.close();
      store = OfflineStore(NativeDatabase(file));
      repository = make()..setForeground(false);
      expect(
        (await repository.loadTasks('child')).single.status,
        TaskStatus.completed,
      );
      expect(
        (await store.commands(
          'user-a',
        )).map((row) => row['command_id']).toList(),
        ids,
      );
      remote.online = true;
      await repository.synchronize('child');
      expect((await repository.loadWallet('child')).coins, 110);
      await repository.dispose();
      await store.close();
      await directory.delete(recursive: true);
      store = OfflineStore(NativeDatabase.memory());
      repository = make()..setForeground(false);
    },
  );

  test(
    'offline abandonment persists elapsed time, survives restart and lost acknowledgement without payout',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'learning-planet-abandon-',
      );
      await repository.dispose();
      await store.close();
      final file = File(
        '${directory.path}${Platform.pathSeparator}cache.sqlite',
      );
      store = OfflineStore(NativeDatabase(file));
      repository = make()..setForeground(false);
      await repository.loadTasks('child');
      await offline();
      await repository.start('task-child');
      now = now.add(const Duration(seconds: 35));
      await repository.abandon('task-child');
      await repository.abandon('task-child');
      final commands = await store.commands('user-a');
      expect(commands.length, 2);
      final id = commands.last['command_id'];
      expect((await repository.loadWallet('child')).coins, 100);
      await repository.dispose();
      await store.close();
      store = OfflineStore(NativeDatabase(file));
      repository = make()..setForeground(false);
      now = now.add(const Duration(hours: 1));
      final abandoned = (await repository.loadTasks('child')).single;
      expect(abandoned.status, TaskStatus.abandoned);
      expect(abandoned.activeStartedAt, isNull);
      expect(abandoned.elapsedSeconds(now), 35);
      expect(abandoned.abandonedAt, isNotNull);
      expect((await store.commands('user-a')).last['command_id'], id);
      await expectLater(repository.complete('task-child'), throwsStateError);
      await expectLater(repository.resume('task-child'), throwsStateError);
      remote.online = true;
      remote.failAfterCommit = true;
      await repository.synchronize('child');
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect(remote.tasks['task-child']!['status'], 'abandoned');
      expect(remote.tasks['task-child']!['accumulated_seconds'], 35);
      expect(remote.receipts.length, 2);
      expect((await repository.loadWallet('child')).coins, 100);
      await repository.dispose();
      await store.close();
      await directory.delete(recursive: true);
      store = OfflineStore(NativeDatabase.memory());
      repository = make()..setForeground(false);
    },
  );

  test(
    'remote completion overrides pending abandonment and server abandonment rejects pending completion',
    () async {
      await offline();
      await repository.abandon('task-child');
      remote.tasks['task-child']!.addAll({
        'status': 'completed',
        'sync_version': 9,
      });
      remote.wallets['child']!['coin_balance'] = 110;
      remote.online = true;
      await repository.synchronize('child');
      expect(
        (await repository.loadTasks('child')).single.status,
        TaskStatus.completed,
      );
      expect((await repository.loadWallet('child')).coins, 110);
      expect(await store.commands('user-a'), isEmpty);
      remote.seed('second');
      await repository.loadTasks('second');
      remote.online = false;
      await repository.start('task-second');
      await repository.complete('task-second');
      remote.tasks['task-second']!.addAll({
        'status': 'abandoned',
        'sync_version': 9,
      });
      remote.online = true;
      await repository.synchronize('second');
      expect(repository.state.conflicts.length, 2);
      expect(
        (await repository.loadTasks('second')).single.status,
        TaskStatus.abandoned,
      );
      expect((await repository.loadWallet('second')).coins, 100);
      await repository.acceptServer('second', 'task-second');
      expect(await store.commands('user-a'), isEmpty);
    },
  );

  test(
    'automatic review permits offline abandonment but cannot bypass answer-based completion',
    () async {
      remote.tasks['task-child']!.addAll({
        'source_type': 'automatic_wrong_review',
        'status': 'in_progress',
        'active_started_at': now.toIso8601String(),
      });
      await repository.synchronize('child');
      await offline();
      await expectLater(repository.complete('task-child'), throwsStateError);
      await repository.abandon('task-child');
      expect(
        (await repository.loadTasks('child')).single.status,
        TaskStatus.abandoned,
      );
      remote.online = true;
      remote.tasks['task-child']!.addAll({
        'status': 'abandoned',
        'active_started_at': null,
        'sync_version': 2,
      });
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect((await repository.loadWallet('child')).coins, 100);
    },
  );

  test(
    'lost server acknowledgement retries same UUID without a second reward',
    () async {
      await offline();
      await repository.start('task-child');
      await repository.complete('task-child');
      remote.online = true;
      remote.failAfterCommit = true;
      await repository.synchronize('child');
      expect(repository.state.phase, TaskSyncPhase.offline);
      expect((await store.commands('user-a')).first['attempts'], 1);
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect(
        remote.requests[0]['command_id'],
        remote.requests[1]['command_id'],
      );
      expect((await repository.loadWallet('child')).coins, 110);
      // Lose acknowledgement specifically for the reward-bearing command as well.
      remote.seed('second');
      await repository.loadTasks('second');
      await repository.start('task-second');
      await repository.synchronize('second');
      await repository.complete('task-second');
      remote.failAfterCommit = true;
      await repository.synchronize('second');
      expect(remote.wallets['second']!['coin_balance'], 110);
      expect((await store.commands('user-a')).length, 1);
      await repository.synchronize('second');
      expect((await repository.loadWallet('second')).coins, 110);
    },
  );

  test(
    'lost abandonment acknowledgement retries the original UUID with no additional state change',
    () async {
      await offline();
      await repository.abandon('task-child');
      remote.online = true;
      remote.failAfterCommit = true;
      await repository.synchronize('child');
      expect((await store.commands('user-a')).length, 1);
      expect(remote.tasks['task-child']!['sync_version'], 1);
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect(
        remote.requests.map((request) => request['command_id']).toSet().length,
        1,
      );
      expect(remote.tasks['task-child']!['sync_version'], 1);
      expect((await repository.loadWallet('child')).coins, 100);
    },
  );

  test(
    'conflicts block whole task chain; offline resolution never discards it',
    () async {
      await offline();
      await repository.start('task-child');
      await repository.complete('task-child');
      remote.tasks['task-child']!.addAll({
        'status': 'paused',
        'sync_version': 99,
      });
      remote.online = true;
      await repository.synchronize('child');
      expect(repository.state.phase, TaskSyncPhase.conflict);
      expect(repository.state.conflicts.length, 2);
      expect(
        (await repository.loadTasks('child')).single.status,
        TaskStatus.paused,
      );
      await expectLater(repository.resume('task-child'), throwsStateError);
      remote.online = false;
      await expectLater(
        repository.acceptServer('child', 'task-child'),
        throwsA(isA<SocketException>()),
      );
      expect((await store.commands('user-a')).length, 2);
      remote.online = true;
      await repository.acceptServer('child', 'task-child');
      expect(await store.commands('user-a'), isEmpty);
      expect((await repository.loadWallet('child')).coins, 100);
    },
  );

  test(
    'a PostgREST pool timeout preserves queued check-ins for automatic replay',
    () async {
      await offline();
      await repository.start('task-child');
      await repository.complete('task-child');
      final ids = (await store.commands(
        'user-a',
      )).map((row) => row['command_id']).toList();
      await repository.dispose();
      remote.online = true;
      final submissions = <String>[];
      final client = SupabaseClient(
        'https://local.test',
        'public-test-key',
        httpClient: MockClient((request) async {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          if (request.url.path.endsWith('/apply_task_command')) {
            final command = body['command'] as Map<String, dynamic>;
            submissions.add(command['command_id'] as String);
            if (submissions.length == 1) {
              return http.Response(
                jsonEncode({
                  'code': 'PGRST003',
                  'message':
                      'Timed out acquiring connection from connection pool.',
                  'details': null,
                  'hint': null,
                }),
                504,
                headers: {'content-type': 'application/json'},
                request: request,
                reasonPhrase: 'Gateway Timeout',
              );
            }
            return http.Response(
              jsonEncode(await remote.apply(command)),
              200,
              headers: {'content-type': 'application/json'},
              request: request,
            );
          }
          expect(request.url.path, endsWith('/task_sync_snapshot'));
          return http.Response(
            jsonEncode(await remote.snapshot('child')),
            200,
            headers: {'content-type': 'application/json'},
            request: request,
          );
        }),
      );
      addTearDown(client.dispose);
      repository = OfflineTaskRepository(
        store: store,
        remote: SupabaseTaskSyncRemote(client),
        live: const UnconfiguredTaskRepository(),
        accountId: () => owner,
        clock: () => now,
        syncInterval: const Duration(milliseconds: 30),
      )..setForeground(false);
      await repository.synchronize('child');
      expect((await store.commands('user-a')).map((row) => row['state']), [
        'pending',
        'pending',
      ]);
      expect(repository.state.conflicts, isEmpty);
      expect(remote.wallets['child']!['coin_balance'], 100);
      now = now.add(const Duration(seconds: 3));
      final synced = repository.changes.firstWhere(
        (state) => state.phase == TaskSyncPhase.synced && state.pending == 0,
      );
      repository.setForeground(true);
      await synced.timeout(const Duration(seconds: 5));
      expect(submissions, [ids.first, ...ids]);
      expect(await store.commands('user-a'), isEmpty);
      expect((await repository.loadWallet('child')).coins, 110);
    },
  );

  test(
    'another device completion merges pending chain without additional rewards',
    () async {
      await offline();
      await repository.start('task-child');
      await repository.complete('task-child');
      remote.tasks['task-child']!.addAll({
        'status': 'completed',
        'sync_version': 7,
      });
      remote.wallets['child']!['coin_balance'] = 110;
      remote.online = true;
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect((await repository.loadWallet('child')).coins, 110);
      expect(repository.state.conflicts, isEmpty);
    },
  );

  test(
    'logout and account switch hide caches and never replay another user outbox',
    () async {
      await offline();
      await repository.start('task-child');
      owner = null;
      repository.scopeChanged();
      expect(repository.state.pending, 0);
      await expectLater(repository.loadTasks('child'), throwsStateError);
      owner = 'user-b';
      repository.scopeChanged();
      await expectLater(repository.loadTasks('child'), throwsStateError);
      expect(await store.commands('user-b'), isEmpty);
      expect((await store.commands('user-a')).length, 1);
      expect(remote.requests, isEmpty);
      owner = 'user-a';
      repository.scopeChanged();
      expect(
        (await repository.loadTasks('child')).single.status,
        TaskStatus.inProgress,
      );
      remote.online = true;
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
    },
  );

  test(
    'switching accounts while the queued child is checked prevents sending the old command',
    () async {
      await offline();
      await repository.start('task-child');
      remote.seed('sibling');
      remote.online = true;
      final checked = Completer<void>(), release = Completer<void>();
      measured.afterDeletionRead = (child) async {
        if (child == 'child' && !checked.isCompleted) {
          checked.complete();
          await release.future;
        }
      };
      final interrupted = expectLater(
        repository.synchronize('sibling'),
        throwsStateError,
      );
      await checked.future.timeout(const Duration(seconds: 3));
      owner = 'user-b';
      repository.scopeChanged();
      release.complete();
      await interrupted;
      expect(
        remote.requests,
        isEmpty,
        reason: 'A saved command must never be sent by the next account',
      );
      expect(await store.commands('user-b'), isEmpty);
      expect(await store.commands('user-a'), hasLength(1));
    },
  );

  for (final replaceLogin in [false, true]) {
    test(
      'the task transport binds a refreshed session to the queued user; switch: $replaceLogin',
      () async {
        final refreshing = Completer<void>(), released = Completer<void>();
        final sentOwners = <String>[];
        Map<String, dynamic> session(String id, {bool expiring = false}) {
          final expires =
              DateTime.now().millisecondsSinceEpoch ~/ 1000 +
              (expiring ? 1 : 3600);
          final claims = base64Url.encode(
            utf8.encode(jsonEncode({'sub': id, 'exp': expires})),
          );
          return {
            'access_token': 'header.$claims.signature',
            'refresh_token': 'refresh-$id',
            'token_type': 'bearer',
            'user': {
              'id': id,
              'app_metadata': {},
              'user_metadata': {},
              'aud': 'authenticated',
              'created_at': '2026-01-01T00:00:00Z',
            },
          };
        }

        final client = SupabaseClient(
          'https://test.invalid',
          'fixture',
          authOptions: const AuthClientOptions(autoRefreshToken: false),
          httpClient: MockClient((request) async {
            http.Response json(Object data, {int status = 200}) =>
                http.Response(
                  jsonEncode(data),
                  status,
                  headers: {'content-type': 'application/json'},
                  request: request,
                  reasonPhrase: status == 200 ? 'OK' : 'Bad request',
                );
            if (request.url.path.endsWith('/token')) {
              if (request.url.queryParameters['grant_type'] == 'password') {
                return json(session('original', expiring: true));
              }
              refreshing.complete();
              await released.future;
              if (replaceLogin) {
                return json({
                  'code': 'refresh_token_already_used',
                  'message': 'Fixture refresh already used',
                }, status: 400);
              }
              return json(session('original'));
            }
            expect(request.url.path, endsWith('/apply_task_command'));
            final token = request.headers['Authorization']!.split('.')[1];
            final claims = utf8.decode(
              base64Url.decode(base64Url.normalize(token)),
            );
            sentOwners.add(jsonDecode(claims)['sub'] as String);
            return json({'outcome': 'applied'});
          }),
        );
        addTearDown(client.dispose);
        await client.auth.signInWithPassword(
          email: 'original@example.test',
          password: 'fixture',
        );
        expect(client.auth.currentSession!.isExpired, isTrue);
        final outcome = SupabaseTaskSyncRemote(client)
            .apply({'kind': 'review_answer'})
            .then<Object?>((_) => null, onError: (Object error) => error);
        await refreshing.future.timeout(const Duration(seconds: 3));
        if (replaceLogin) {
          await client.auth.recoverSession(jsonEncode(session('next')));
        }
        released.complete();
        final error = await outcome;
        expect(sentOwners, replaceLogin ? isEmpty : ['original']);
        expect(error, replaceLogin ? isA<StateError>() : isNull);
      },
    );
  }

  for (final switchBack in [false, true]) {
    test(
      'a waiting check-in cannot transfer to a new login, same account: $switchBack',
      () async {
        remote.seed('sibling');
        await repository.loadTasks('sibling');
        owner = 'user-b';
        repository.scopeChanged();
        await repository.loadTasks('child');
        await repository.loadTasks('sibling');
        owner = 'user-a';
        repository.scopeChanged();
        await repository.loadTasks('child');
        remote.online = false;
        final reading = Completer<void>(), release = Completer<void>();
        measured.afterSummary = () async {
          reading.complete();
          await release.future;
        };
        final wallet = repository
            .loadWallet('child')
            .then<void>((_) {}, onError: (Object _) {});
        await reading.future;
        final click = expectLater(
          repository.startWithOrigin('task-child', TaskStartOrigin.childMode),
          throwsStateError,
        );
        owner = null;
        repository.scopeChanged();
        owner = switchBack ? 'user-a' : 'user-b';
        repository.scopeChanged();
        final newHome = repository.synchronize('child');
        measured.afterSummary = null;
        release.complete();
        await wallet;
        await newHome;
        await click;
        expect(await store.commands('user-a'), isEmpty);
        expect(await store.commands('user-b'), isEmpty);
        await repository.start('task-child');
        expect((await store.commands(owner!)).single['child_id'], 'child');
      },
    );
  }

  test(
    'a waiting action stays cancelled after switching away and back to the same child',
    () async {
      remote.seed('sibling');
      await repository.loadTasks('sibling');
      await repository.loadTasks('child');
      remote.online = false;
      final reading = Completer<void>(), release = Completer<void>();
      measured.afterSummary = () async {
        reading.complete();
        await release.future;
      };
      final wallet = repository.loadWallet('child');
      await reading.future;
      final click = expectLater(
        repository.start('task-child'),
        throwsStateError,
      );
      final sibling = repository.loadTasks('sibling');
      final back = repository.loadTasks('child');
      measured.afterSummary = null;
      release.complete();
      await wallet;
      await sibling;
      await back;
      await click;
      expect(await store.commands(owner!), isEmpty);
      await repository.start('task-child');
      expect((await store.commands(owner!)).single['task_id'], 'task-child');
    },
  );

  for (final operation in ['start', 'pause', 'resume', 'complete', 'abandon']) {
    test(
      'a child switch during the SQLite write rolls back only the pending $operation',
      () async {
        remote.seed('sibling');
        await repository.loadTasks('sibling');
        await repository.loadTasks('child');
        await offline();
        final task = 'task-child';
        if (operation == 'pause' ||
            operation == 'resume' ||
            operation == 'complete') {
          await repository.start(task);
        }
        if (operation == 'resume') await repository.pause(task);
        final before = await store.commands(owner!);
        final inserted = Completer<void>(), release = Completer<void>();
        measured.afterEnqueue = () async {
          inserted.complete();
          await release.future;
        };
        final click = expectLater(switch (operation) {
          'start' => repository.start(task),
          'pause' => repository.pause(task),
          'resume' => repository.resume(task),
          'complete' => repository.complete(task),
          _ => repository.abandon(task),
        }, throwsStateError);
        await inserted.future;
        final newHome = repository.loadTasks('sibling');
        measured.afterEnqueue = null;
        release.complete();
        await click;
        await newHome;
        expect(await store.commands(owner!), before);
        await repository.start('task-sibling');
        expect(
          (await store.commands(owner!, childId: 'sibling')).single['task_id'],
          'task-sibling',
        );
        remote.online = true;
        await repository.synchronize('sibling');
        expect(await store.commands(owner!), isEmpty);
        for (final command in before) {
          expect(
            remote.requests.where(
              (r) => r['command_id'] == command['command_id'],
            ),
            hasLength(1),
          );
        }
      },
    );
  }

  test(
    'late snapshot after account switch cannot populate either account cache',
    () async {
      remote.seed('late');
      remote.snapshotBarrier = Completer<void>();
      final future = repository.loadTasks('late');
      final assertion = expectLater(future, throwsStateError);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      owner = 'user-b';
      repository.scopeChanged();
      remote.snapshotBarrier!.complete();
      await assertion;
      expect(await store.read('user-a', 'tasks:late'), isNull);
      expect(await store.read('user-b', 'tasks:late'), isNull);
    },
  );

  test(
    'authorization errors purge stale cache rather than reporting offline success',
    () async {
      remote.forbidden = true;
      await expectLater(
        repository.synchronize('child'),
        throwsA(isA<PostgrestException>()),
      );
      expect(await store.read('user-a', 'tasks:child'), isNull);
      expect(repository.state.phase, TaskSyncPhase.conflict);
      await expectLater(
        repository.loadTasks('child'),
        throwsA(isA<PostgrestException>()),
      );
    },
  );

  test(
    'cached reads and durable clicks do not wait for a stalled network request',
    () async {
      remote.snapshotBarrier = Completer<void>();
      final pending = repository.synchronize('child');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        (await repository
                .loadTasks('child')
                .timeout(const Duration(milliseconds: 500)))
            .single
            .status,
        TaskStatus.ready,
      );
      await repository
          .start('task-child')
          .timeout(const Duration(milliseconds: 500));
      await repository
          .complete('task-child')
          .timeout(const Duration(milliseconds: 500));
      expect((await store.commands('user-a')).length, 2);
      remote.snapshotBarrier!.complete();
      await pending;
      expect((await repository.loadWallet('child')).coins, 110);
    },
  );

  test(
    'child deletion rejects a late sync response and stops its pending commands',
    () async {
      await offline();
      await repository.start('task-child');
      remote.online = true;
      remote.snapshotBarrier = Completer();
      final started = repository.changes.firstWhere(
        (state) => state.phase == TaskSyncPhase.syncing,
      );
      final pending = repository.synchronize('child');
      await started;
      await repository.forgetChild('child');
      remote.snapshotBarrier!.complete();
      await pending;
      expect(await store.read('user-a', 'tasks:child'), isNull);
      expect(await store.commands('user-a', childId: 'child'), isEmpty);
      expect(remote.requests, isEmpty);
      await expectLater(repository.loadTasks('child'), throwsStateError);
    },
  );

  test(
    'server denial plus a deletion marker clears stale review data on reconnect',
    () async {
      await repository.dispose();
      final client = SupabaseClient(
        'https://example.test',
        'test-key',
        httpClient: MockClient((request) async {
          expect(request.url.path, '/rest/v1/child_deletion_tombstones');
          return http.Response(
            jsonEncode({'child_id': 'child'}),
            200,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(client.dispose);
      repository = OfflineTaskRepository(
        store: store,
        remote: remote,
        live: SupabaseTaskRepository(client),
        accountId: () => 'user-a',
        clock: () => now,
        autoSync: false,
      );
      await store.write('user-a', 'review-questions:child', {
        'items': ['private'],
      });
      remote.forbidden = true;
      final removed = repository.remoteDeletions.first;
      await repository.synchronize('child');
      expect(await removed, 'child');
      expect(await store.isChildDeleted('child'), true);
      expect(await store.read('user-a', 'review-questions:child'), isNull);
      expect(await store.read('user-a', 'tasks:child'), isNull);
    },
  );

  test(
    'expired cache cannot enqueue activity or invent next-day review completion',
    () async {
      await offline();
      now = now.add(const Duration(days: 8));
      await expectLater(repository.start('task-child'), throwsStateError);
      expect(await store.commands('user-a'), isEmpty);
      now = DateTime.utc(2026, 9, 16, 8);
      remote.online = true;
      remote.tasks['task-child']!['source_type'] = 'automatic_wrong_review';
      await repository.synchronize('child');
      await expectLater(repository.start('task-child'), throwsStateError);
      expect(await store.commands('user-a'), isEmpty);
    },
  );

  test(
    'cached family date advances in family timezone, not device timezone',
    () async {
      await offline();
      now = DateTime.utc(2026, 9, 16, 16, 1);
      expect(await repository.today('child'), DateTime(2026, 9, 17));
    },
  );

  test('the home date follows a UTC family across offline midnight', () async {
    remote.timezone = 'UTC';
    now = DateTime.utc(2026, 9, 16, 23, 59);
    await repository.synchronize('child');
    expect(await repository.today('child'), DateTime(2026, 9, 16));
    await offline();
    now = now.add(const Duration(minutes: 2));
    expect(await repository.today('child'), DateTime(2026, 9, 17));
  });

  test(
    'untimed direct completion uses the family date and queues exactly one claim',
    () async {
      remote.tasks['task-child']!.addAll({
        'status': 'scheduled',
        'due_date': '2026-09-17',
      });
      now = DateTime.utc(2026, 9, 16, 15, 59);
      await repository.synchronize('child');
      await offline();
      await expectLater(repository.complete('task-child'), throwsStateError);
      expect(await store.commands('user-a'), isEmpty);
      now = DateTime.utc(2026, 9, 16, 16);
      await Future.wait([
        repository.complete('task-child'),
        repository.complete('task-child'),
      ]);
      final command = (await store.commands('user-a')).single['command'] as Map;
      expect(command['kind'], 'complete');
      expect(command.containsKey('start_origin'), isFalse);
      expect(command['predecessor_id'], isNull);
      final saved = (await repository.loadTasks('child')).single;
      expect(
        (saved.status, saved.accumulatedSeconds, saved.activeStartedAt),
        (TaskStatus.completed, 0, null),
      );
      expect((await repository.loadWallet('child')).coins, 100);
      remote.online = true;
      remote.failAfterCommit = true;
      await repository.synchronize('child');
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect(remote.receipts.length, 1);
      final wallet = await repository.loadWallet('child');
      expect((wallet.coins, wallet.xp), (110, 220));
    },
  );

  test(
    'minimum duration, invalid transitions and clock reversal enqueue nothing',
    () async {
      remote.tasks['task-child']!['minimum_seconds'] = 60;
      await repository.synchronize('child');
      await offline();
      await expectLater(repository.pause('task-child'), throwsStateError);
      await expectLater(repository.complete('task-child'), throwsStateError);
      await repository.start('task-child');
      await expectLater(repository.complete('task-child'), throwsStateError);
      now = now.subtract(const Duration(hours: 1));
      await expectLater(repository.pause('task-child'), throwsStateError);
      expect((await store.commands('user-a')).length, 1);
    },
  );

  test(
    'simultaneous complete clicks create only one durable completion command',
    () async {
      await offline();
      await repository.start('task-child');
      await Future.wait([
        repository.complete('task-child'),
        repository.complete('task-child'),
      ]);
      expect((await store.commands('user-a')).length, 2);
    },
  );

  test(
    'online recovery resets exponential backoff and syncs queues across children',
    () async {
      remote.seed('second');
      await repository.loadTasks('second');
      remote.online = false;
      await repository.synchronize('second');
      await repository.start('task-second');
      await repository.complete('task-second');
      await repository.loadTasks('child');
      await repository.start('task-child');
      final first = (await store.commands('user-a')).first;
      await store.retry(
        'user-a',
        first['command_id'] as String,
        10,
        now.add(const Duration(hours: 1)),
        'offline',
      );
      remote.online = true;
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect((await repository.loadWallet('second')).coins, 110);
      expect(
        (await repository.loadTasks('child')).single.status,
        TaskStatus.inProgress,
      );
    },
  );

  test('automatic foreground poll retries without user refresh', () async {
    await repository.dispose();
    repository = make(automatic: true);
    await offline();
    await repository.start('task-child');
    await repository.complete('task-child');
    final done = repository.changes.firstWhere(
      (state) => state.phase == TaskSyncPhase.synced && state.pending == 0,
    );
    remote.online = true;
    await done.timeout(const Duration(seconds: 5));
    expect(remote.wallets['child']!['coin_balance'], 110);
  });

  test(
    'resuming across midnight fetches a new task and wallet snapshot after an old in-flight response',
    () async {
      await repository.dispose();
      final delayed = _HeldSnapshotReply(() => now)..seed('child');
      remote = delayed;
      repository = make()..setForeground(false);
      expect(
        (await repository.loadTasks('child')).single.status,
        TaskStatus.ready,
      );
      repository.setForeground(true);
      await delayed.captured.future;
      final waitingWallet = repository
          .synchronize('child')
          .then((_) => store.read('user-a', 'tasks:child'));
      repository.setForeground(false);

      // The other device completes yesterday's task. The new family day also has
      // a review task. The first response already contains the previous state.
      now = now.add(const Duration(hours: 9));
      remote.tasks['task-child']!['status'] = 'completed';
      remote.wallets['child']!['coin_balance'] = 110;
      remote.tasks['today-review'] = {
        ...remote.tasks['task-child']!,
        'id': 'today-review',
        'source_type': 'automatic_wrong_review',
        'status': 'ready',
        'due_date': '2026-09-17',
      };
      var syncedSnapshots = 0;
      final refreshed = repository.changes
          .where((state) => state.phase == TaskSyncPhase.synced)
          .asyncMap((_) {
            syncedSnapshots++;
            return store.read('user-a', 'tasks:child');
          })
          .firstWhere((row) => row?['wallet']['coin_balance'] == 110)
          .timeout(const Duration(seconds: 3));
      repository.setForeground(true);
      delayed.deliver.complete();

      // Polling is disabled. The foreground transition itself must refetch.
      await refreshed;
      expect((await waitingWallet)?['wallet']['coin_balance'], 110);
      expect(delayed.snapshots, 2);
      expect(syncedSnapshots, 1);
      final tasks = await repository.loadTasks('child');
      expect(
        tasks.singleWhere((item) => item.id == 'task-child').status,
        TaskStatus.completed,
      );
      expect(tasks.where((item) => item.id == 'today-review'), hasLength(1));
      expect((await repository.loadWallet('child')).coins, 110);
      expect(await repository.today('child'), DateTime(2026, 9, 17));
      expect(remote.requests, isEmpty);
    },
  );

  test(
    'cold start retries an unacknowledged completion after a device clock correction',
    () async {
      final serverTime = now;
      remote = FakeTaskRemote(() => serverTime)..seed('child');
      await repository.dispose();
      now = serverTime.add(const Duration(days: 1));
      repository = make()..setForeground(false);
      await repository.synchronize('child');
      await repository.start('task-child');
      await repository.synchronize('child');
      await repository.complete('task-child');
      remote.failAfterCommit = true;
      await repository.synchronize('child');
      final pending = (await store.commands('user-a')).single;
      expect(pending['next_attempt'], greaterThan(now.millisecondsSinceEpoch));
      expect(remote.wallets['child']!['coin_balance'], 110);

      await repository.dispose();
      now = serverTime;
      repository = make()..setForeground(false);
      await repository.synchronize('child');
      expect(await store.commands('user-a'), isEmpty);
      expect(remote.requests.last['command_id'], pending['command_id']);
      expect((await repository.loadWallet('child')).coins, 110);
    },
  );

  test(
    'family cache allows offline entry but never hides a known permission denial',
    () async {
      await store.write('user-a', 'families', {
        'items': [
          {
            'id': 'family',
            'name': '家庭',
            'timezone': 'Asia/Shanghai',
            'children': [
              {
                'id': 'child',
                'family_id': 'family',
                'nickname': '孩子',
                'grade': 1,
              },
            ],
          },
        ],
      });
      var denied = false;
      final client = SupabaseClient(
        'https://example.test',
        'test-key',
        httpClient: MockClient((request) async {
          if (!denied) throw const SocketException('Offline');
          return http.Response(
            jsonEncode({'code': '42501', 'message': 'Access required'}),
            403,
            headers: {'content-type': 'application/json'},
            request: request,
            reasonPhrase: 'Forbidden',
          );
        }),
      );
      try {
        final families = OfflineFamilyRepository(client, store, () => owner);
        expect(
          (await families.loadFamilies()).single.children.single.nickname,
          '孩子',
        );
        owner = 'user-b';
        await expectLater(
          families.loadFamilies(),
          throwsA(isA<SocketException>()),
        );
        owner = 'user-a';
        denied = true;
        await expectLater(
          families.loadFamilies(),
          throwsA(isA<PostgrestException>()),
        );
        expect(await store.read('user-a', 'families'), isNull);
      } finally {
        await client.dispose();
      }
    },
  );

  test(
    'parent manual completion is never queued for later PIN bypass',
    () async {
      await offline();
      await expectLater(
        repository.manualComplete('task-child', 'reason'),
        throwsStateError,
      );
      expect(await store.commands('user-a'), isEmpty);
    },
  );

  test(
    'network classification retries transient failures, not permission or business errors',
    () {
      expect(isNetworkFailure(const SocketException('offline')), isTrue);
      expect(isNetworkFailure(TimeoutException('timeout')), isTrue);
      expect(
        isNetworkFailure(
          const PostgrestException(message: 'unavailable', code: '503'),
        ),
        isTrue,
      );
      expect(
        isNetworkFailure(
          const PostgrestException(message: 'PIN required', code: '42501'),
        ),
        isFalse,
      );
      expect(
        isNetworkFailure(
          const PostgrestException(message: 'minimum', code: 'P0001'),
        ),
        isFalse,
      );
    },
  );

  testWidgets(
    'sync banner distinguishes locally saved actions and confirmed wallet',
    (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            taskRepositoryProvider.overrideWithValue(repository),
            taskSyncStateProvider.overrideWith(
              (ref) => Stream.value(
                const TaskSyncState(
                  phase: TaskSyncPhase.offline,
                  pending: 2,
                  pendingTaskIds: {'task-child'},
                ),
              ),
            ),
          ],
          child: MaterialApp(
            theme: ThemeData(splashFactory: InkRipple.splashFactory),
            home: const Scaffold(body: TaskSyncBanner(childId: 'child')),
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('离线 · 联网后自动同步'), findsOneWidget);
      expect(find.textContaining('本账号2项待同步'), findsOneWidget);
      expect(find.textContaining('钱包仅显示服务端已确认余额'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}

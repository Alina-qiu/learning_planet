import 'dart:async';
import 'dart:io';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' hide Family;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:learning_planet/features/auth_family/application/auth_providers.dart';
import 'package:learning_planet/features/auth_family/application/family_providers.dart';
import 'package:learning_planet/features/auth_family/domain/family.dart';
import 'package:learning_planet/features/notifications/data/parent_notification_device.dart';
import 'package:learning_planet/features/tasks/data/notification_scheduler.dart';
import 'package:learning_planet/features/tasks/data/schedule_repository.dart';
import 'package:learning_planet/core/offline/offline_store.dart';
import 'package:learning_planet/features/tasks/data/offline_task_repository.dart';
import 'package:learning_planet/features/tasks/data/task_sync_remote.dart';
import 'package:learning_planet/features/tasks/application/task_providers.dart';
import 'package:learning_planet/features/tasks/domain/task_item.dart';
import 'package:learning_planet/features/wrong_questions/data/review_reminder_repository.dart';
import 'package:learning_planet/features/wrong_questions/domain/review_reminder.dart';
import 'package:learning_planet/features/wrong_questions/presentation/review_reminder_dialog.dart';
import 'package:learning_planet/features/wrong_questions/presentation/review_hub_screen.dart';
import 'package:learning_planet/features/wrong_questions/data/review_repository.dart';
import 'support/mock_supabase.dart';
import 'support/task_push.dart' as task_push;
import 'scheduling_and_notifications_test.dart'
    show FakeNotifications, reminder, schedulerFor;
import 'widget_test.dart' show FakeTaskRepository;
import 'review_module_test.dart' show FakeReviewRepository;

class NoTaskRemote extends Fake implements TaskSyncRemote {}

class ReminderCacheTasks extends OfflineTaskRepository {
  ReminderCacheTasks(OfflineStore store, String? Function() account)
    : super(
        store: store,
        remote: NoTaskRemote(),
        live: FakeTaskRepository(),
        accountId: account,
        autoSync: false,
      );
  @override
  Future<List<TaskItem>> loadReminderTasks(String childId) async => [];
}

Map<String, dynamic> stateJson({
  int revision = 0,
  bool enabled = true,
  bool allowed = true,
  String? at,
}) => {
  'revision': revision,
  'enabled': enabled,
  'allowed': allowed,
  'remind_at': at,
  'remind_local': at == null ? null : '11-05 12:30 Asia/Shanghai',
};

class FakeReminders extends Fake implements ReviewReminderRepository {
  var state = ReviewReminder.fromJson(stateJson());
  final calls = <({int minutes, int revision, String id})>[];
  bool loseReply = false;
  Object? loadError, setError;
  @override
  Future<ReviewReminder> load(String taskId) async {
    if (loadError case final error?) throw error;
    return state;
  }

  @override
  Future<ReviewReminder> set(
    String taskId,
    int minutes,
    int revision,
    String id,
  ) async {
    calls.add((minutes: minutes, revision: revision, id: id));
    if (setError case final error?) throw error;
    state = ReviewReminder.fromJson(
      stateJson(
        revision: revision + 1,
        at: minutes == 0
            ? null
            : DateTime.now()
                  .add(Duration(minutes: minutes))
                  .toUtc()
                  .toIso8601String(),
      ),
    );
    if (loseReply) {
      loseReply = false;
      throw const SocketException('reply lost');
    }
    return state;
  }
}

class FakeSchedules extends Fake implements ScheduleRepository {
  FakeSchedules(this.reminders);
  final FakeReminders reminders;
  List<Map<String, dynamic>> Function()? rows;
  @override
  Future<T> changeReminders<T>(String childId, Future<T> Function() action) =>
      action();
  @override
  Future<List<Map<String, dynamic>>> loadReminders(String childId) async =>
      rows?.call() ??
      [
        if (reminders.state.at != null)
          {
            'remind_at': reminders.state.at!.toIso8601String(),
            'tasks': [
              {'task_id': 'task'},
            ],
          },
      ];
}

class FakeScheduler extends Fake implements TaskReminderPlanScheduler {
  bool granted = true, failSync = false;
  int syncs = 0;
  List<Map<String, dynamic>> lastPlan = [];
  final scopes = <String?>[];
  Future<void> Function()? applying;
  @override
  Future<bool> requestPermission() async => granted;
  @override
  Future<void> setScope(String? childId) async {
    scopes.add(childId);
  }

  @override
  Future<void> synchronize(
    String child,
    List<Map<String, dynamic>> rows,
  ) async {
    await synchronizePlan(child, rows);
  }

  @override
  Future<List<Map<String, dynamic>>?> synchronizePlan(
    String child,
    List<Map<String, dynamic>> rows,
  ) async {
    syncs++;
    if (failSync) throw StateError('native unavailable');
    await applying?.call();
    lastPlan = rows;
    return lastPlan;
  }
}

void main() {
  const family = Family(
    id: 'family',
    name: '家庭',
    timezone: 'UTC',
    children: [
      ChildProfile(id: 'child', familyId: 'family', nickname: '小星', grade: 3),
      ChildProfile(id: 'other', familyId: 'family', nickname: '小月', grade: 2),
    ],
  );
  test(
    'reminder changes retire cached plans and fence late replies across repository restarts',
    () async {
      final backend = MockSupabase();
      addTearDown(backend.close);
      await backend.signIn();
      final store = OfflineStore(NativeDatabase.memory());
      addTearDown(store.close);
      final tasks = ReminderCacheTasks(
        store,
        () => backend.client.auth.currentUser?.id,
      );
      addTearDown(tasks.dispose);
      final repo = ScheduleRepository(backend.client, offline: tasks);
      await store.write(MockSupabase.firstUser, 'reminders:child', {
        'items': [
          {'reminder_key': 'old'},
        ],
      });
      final entered = Completer<void>(), release = Completer<void>();
      backend.handle = (request) async {
        entered.complete();
        await release.future;
        return MockSupabase.json(request, [
          {'reminder_key': 'old'},
        ]);
      };
      final pending = repo.loadReminders('child'),
          rejected = expectLater(pending, throwsStateError);
      await entered.future;
      await expectLater(
        repo.changeReminders('child', () async {
          await expectLater(repo.loadReminders('child'), throwsStateError);
          throw const SocketException('write reply lost');
        }),
        throwsA(isA<SocketException>()),
      );
      release.complete();
      await rejected;
      expect(
        await store.read(MockSupabase.firstUser, 'reminders:child'),
        isNull,
      );
      final restarted = ScheduleRepository(backend.client, offline: tasks);
      backend.handle = (_) => throw const SocketException('offline');
      await expectLater(
        restarted.loadReminders('child'),
        throwsA(isA<SocketException>()),
      );
      backend.handle = (request) => MockSupabase.json(request, [
        {'reminder_key': 'new'},
      ]);
      expect(
        (await restarted.loadReminders('child')).single['reminder_key'],
        'new',
      );
      backend.handle = (_) => throw const SocketException('offline');
      expect(
        (await restarted.loadReminders('child')).single['reminder_key'],
        'new',
      );
      await store.removeChildData('child');
      expect(
        await store.read(MockSupabase.firstUser, 'reminder-version:child'),
        isNull,
      );
    },
  );
  test('review reminder response validates version, flags and timestamp', () {
    final state = ReviewReminder.fromJson(
      stateJson(revision: 3, at: '2026-11-05T04:30:00Z'),
    );
    expect(state.revision, 3);
    expect(state.at, DateTime.utc(2026, 11, 5, 4, 30));
    for (final invalid in [
      {'revision': -1},
      {'revision': '1'},
      {'enabled': null},
      {'allowed': 'yes'},
      {'remind_at': 'bad'},
      {'remind_at': 2},
      {'remind_local': {}},
    ]) {
      expect(
        () => ReviewReminder.fromJson({...stateJson(), ...invalid}),
        throwsFormatException,
      );
    }
  });
  test(
    'real SDK sends explicit reminder intent and rejects changed account or privacy scope',
    () async {
      final backend = MockSupabase();
      addTearDown(backend.close);
      await backend.signIn();
      var privacy = 1;
      final repo = SupabaseReviewReminderRepository(
        backend.client,
        privacyGeneration: () => privacy,
      );
      backend.handle = (request) => MockSupabase.json(request, stateJson());
      expect((await repo.load('task')).revision, 0);
      await repo.set('task', 30, 2, 'request');
      expect(MockSupabase.body(backend.calls.last), {
        'target_task_id': 'task',
        'delay_minutes': 30,
        'expected_revision': 2,
        'command_id': 'request',
      });
      expect(() => repo.set('task', 1, 0, 'request'), throwsArgumentError);
      expect(() => repo.set('task', 15, -1, 'request'), throwsArgumentError);
      expect(() => repo.set('task', 15, 0, ''), throwsArgumentError);
      final entered = Completer<void>(), release = Completer<void>();
      backend.handle = (request) async {
        entered.complete();
        await release.future;
        return MockSupabase.json(request, stateJson());
      };
      final pending = repo.load('task');
      final rejected = expectLater(pending, throwsStateError);
      await entered.future;
      privacy++;
      release.complete();
      await rejected;
      backend.handle = (request) async {
        await backend.signIn(MockSupabase.secondUser);
        return MockSupabase.json(request, stateJson());
      };
      await expectLater(repo.load('task'), throwsStateError);
      await backend.client.auth.signOut();
      await expectLater(repo.load('task'), throwsStateError);
    },
  );
  Future<void> show(
    WidgetTester tester,
    FakeReminders repo,
    NotificationScheduler scheduler, {
    double scale = 1,
    FakeSchedules? schedules,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authAccountIdProvider.overrideWithValue('owner'),
          familiesProvider.overrideWith((_) => [family]),
          reviewReminderRepositoryProvider.overrideWithValue(repo),
          notificationSchedulerProvider.overrideWithValue(scheduler),
          parentNotificationDeviceProvider.overrideWithValue(null),
          scheduleRepositoryProvider.overrideWithValue(
            schedules ?? FakeSchedules(repo),
          ),
        ],
        child: MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: const Scaffold(
            body: ReviewReminderDialog(
              childId: 'child',
              familyId: 'family',
              taskId: 'task',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    'a booking stays unconfirmed if notification permission is revoked after saving',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final plugin = FakeNotifications();
      final repo = FakeReminders();
      final schedules = FakeSchedules(repo)
        ..rows = () {
          plugin.android.enabled = false;
          return [
            {
              ...reminder('appointment', 30),
              'remind_at': repo.state.at!.toIso8601String(),
              'tasks': [
                {'task_id': 'task'},
              ],
            },
          ];
        };
      await show(tester, repo, schedulerFor(plugin), schedules: schedules);
      await tester.tap(find.text('约 30 分钟后'));
      await tester.pumpAndSettle();
      expect(repo.calls, hasLength(1));
      expect(plugin.pending, isEmpty);
      expect(find.text('重试本机提醒'), findsOneWidget);
    },
  );
  testWidgets(
    'reminder failures show family guidance without raw error details',
    (tester) async {
      const privateId = 'b1d97210-480f-4edc-aef6-32809a516276';
      final repo = FakeReminders()
        ..loadError = FormatException('invalid task_instances $privateId');
      final scheduler = FakeScheduler();
      await show(tester, repo, scheduler);
      expect(find.text('读取失败。请点“重新核对”查看最新预约。'), findsOneWidget);
      expect(find.textContaining(privateId), findsNothing);
      repo.loadError = null;
      await tester.tap(find.text('重新核对'));
      await tester.pumpAndSettle();
      for (final (error, guidance) in [
        (
          const PostgrestException(
            message: '该时点处于安静时段，请选择其他时间',
            code: 'P0001',
            details: privateId,
          ),
          '这个时间是家庭安静时段，请选其他时间。',
        ),
        (
          const PostgrestException(message: '提醒时间已跨到次日，请选择更早的时间'),
          '这个时间已到第二天，请选今天更早的时间。',
        ),
        (
          const PostgrestException(
            message: '提醒已在其他设备更新，请刷新后再选择',
            code: '40001',
            hint: privateId,
          ),
          '预约已在其他设备上更改，请点“重新核对”后再选择。',
        ),
        (
          const PostgrestException(
            message: 'permission denied for table $privateId',
            code: '42501',
          ),
          '当前账号无法访问这次复习，请重新打开复习。',
        ),
        (
          const PostgrestException(
            message: '该时点处于安静时段，请选择其他时间 $privateId',
            details: privateId,
          ),
          '请点“重新核对”查看最新预约。',
        ),
      ]) {
        repo.setError = error;
        await tester.tap(find.text('约 15 分钟后'));
        await tester.pumpAndSettle();
        expect(find.text('未能设置。$guidance'), findsOneWidget);
        expect(find.textContaining(privateId), findsNothing);
        expect(find.text('重试原请求'), findsNothing);
      }
      repo.setError = null;
      scheduler.applying = () async => throw PlatformException(
        code: 'native_$privateId',
        message: 'DB $privateId',
        details: {'id': privateId},
      );
      await tester.tap(find.text('约 15 分钟后'));
      await tester.pumpAndSettle();
      expect(find.text('预约已保存，本机提醒同步失败。请稍后点“重试本机提醒”。'), findsOneWidget);
      await tester.tap(find.text('重试本机提醒'));
      await tester.pumpAndSettle();
      expect(find.text('本机提醒同步失败。请稍后点“重试本机提醒”。'), findsOneWidget);
      expect(find.textContaining(privateId), findsNothing);
      scheduler.applying = () async => throw const SocketException(privateId);
      await tester.tap(find.text('重新核对'));
      await tester.pumpAndSettle();
      expect(find.text('本机提醒同步失败。请检查网络连接后重试。'), findsOneWidget);
      expect(find.textContaining(privateId), findsNothing);
      expect(repo.calls, hasLength(6));
      await tester.tap(find.text('取消这次预约'));
      await tester.pumpAndSettle();
      expect(find.text('预约已取消，本机提醒同步失败。请检查网络连接后重试。'), findsOneWidget);
      expect(find.text('重试本机提醒'), findsOneWidget);
      expect(find.text('重试原请求'), findsNothing);
      expect(repo.calls.last.minutes, 0);
    },
  );
  test(
    'iPhone receipt matches the native 60 slots, including recently due reminders',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      SharedPreferences.setMockInitialValues({
        'task_notifications_enabled': true,
      });
      final h = task_push.Harness(), plugin = FakeNotifications();
      final scheduler = LocalNotificationScheduler(
        plugin: plugin,
        remoteTaskPush: () => h.push,
      );
      await h.push.initialize();
      await scheduler.setScope(task_push.child);
      final now = DateTime.now().toUtc();
      final slots = [
        for (var i = 0; i < 60; i++)
          {
            ...reminder('recent-$i', 0),
            'remind_at': now
                .subtract(Duration(seconds: 60 - i))
                .toIso8601String(),
          },
        reminder('appointment', 15),
      ];
      final receipt = await scheduler.synchronizePlan(task_push.child, slots);
      expect(receipt, slots.take(60).toList());
      expect(
        h.native.slots.map((row) => row['at']),
        receipt!.map(
          (row) => DateTime.parse(row['remind_at']).millisecondsSinceEpoch,
        ),
      );
      await scheduler.setScope(task_push.sibling);
      expect(await scheduler.synchronizePlan(task_push.child, slots), isNull);
      expect(h.native.slots, isEmpty);
    },
  );
  testWidgets(
    'rescheduling requires this task at the saved instant, including merged slots',
    (tester) async {
      final repo = FakeReminders(), scheduler = FakeScheduler();
      final schedules = FakeSchedules(repo);
      await show(tester, repo, scheduler, schedules: schedules);
      await tester.tap(find.text('约 15 分钟后'));
      await tester.pumpAndSettle();
      final previous = repo.state.at!;
      Map<String, dynamic> slot(DateTime at, List<String> ids) => {
        'remind_at': at.toIso8601String(),
        'tasks': [
          for (final id in ids) {'task_id': id},
        ],
      };
      schedules.rows = () => [
        slot(previous, ['task']),
        slot(repo.state.at!, ['other']),
      ];
      await tester.tap(find.text('约 60 分钟后'));
      await tester.pumpAndSettle();
      expect(find.text('重试本机提醒'), findsOneWidget);
      expect(
        find.text('预约已保存，本机提醒同步失败。这次提醒还没排到这台设备上。请检查通知设置，或等其他提醒减少后重试。'),
        findsOneWidget,
      );
      schedules.rows = () => [
        slot(repo.state.at!, ['other', 'task']),
      ];
      await tester.tap(find.text('重试本机提醒'));
      await tester.pumpAndSettle();
      expect(find.text('重试本机提醒'), findsNothing);
      expect(repo.calls, hasLength(2));
      // The old instant may still carry another legitimate task after cancel.
      schedules.rows = () => [
        slot(previous, ['other']),
      ];
      await tester.tap(find.text('取消这次预约'));
      await tester.pumpAndSettle();
      expect(scheduler.lastPlan, schedules.rows!());
      expect(find.text('重试本机提醒'), findsNothing);
    },
  );
  testWidgets(
    'rechecking an uncertain booking and cancellation reapplies authoritative slots without a second write',
    (tester) async {
      final repo = FakeReminders()..loseReply = true;
      final scheduler = FakeScheduler();
      await show(tester, repo, scheduler);
      await tester.tap(find.text('约 30 分钟后'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新核对'));
      await tester.pumpAndSettle();
      expect(scheduler.lastPlan, hasLength(1));
      expect(repo.calls, hasLength(1));
      repo.loseReply = true;
      await tester.tap(find.text('取消这次预约'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重新核对'));
      await tester.pumpAndSettle();
      expect(scheduler.lastPlan, isEmpty);
      expect(repo.calls, hasLength(2));
      expect(scheduler.syncs, 2);
    },
  );
  testWidgets(
    'child switch during native replacement hides the old booking and preserves the new scope',
    (tester) async {
      final repo = FakeReminders(), scheduler = FakeScheduler();
      await show(tester, repo, scheduler);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ReviewReminderDialog)),
      );
      final applied = Completer<void>();
      scheduler.applying = () => applied.future;
      await tester.tap(find.text('约 15 分钟后'));
      await tester.pump();
      expect(scheduler.syncs, 1);
      container.read(selectedChildIdProvider.notifier).state = 'other';
      applied.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('已预约：'), findsNothing);
      expect(find.text('约 15 分钟后'), findsNothing);
      expect(scheduler.scopes, ['child']);
    },
  );
  testWidgets(
    'lost reply retries same intent, successful booking schedules and cancellation uses next revision',
    (tester) async {
      final repo = FakeReminders()..loseReply = true,
          scheduler = FakeScheduler();
      await show(tester, repo, scheduler);
      await tester.tap(find.text('约 30 分钟后'));
      await tester.pumpAndSettle();
      expect(find.text('重试原请求'), findsOneWidget);
      await tester.tap(find.text('重试原请求'));
      await tester.pumpAndSettle();
      expect(repo.calls[0], repo.calls[1]);
      expect(scheduler.syncs, 1);
      expect(find.textContaining('已预约：'), findsOneWidget);
      await tester.tap(find.text('取消这次预约'));
      await tester.pumpAndSettle();
      expect(repo.calls.last.minutes, 0);
      expect(repo.calls.last.revision, 1);
      expect(find.text('当前没有未来预约'), findsOneWidget);
      expect(scheduler.syncs, 2);
    },
  );
  testWidgets(
    'native scheduling failure is retried without creating another booking',
    (tester) async {
      final repo = FakeReminders(),
          scheduler = FakeScheduler()..failSync = true;
      await show(tester, repo, scheduler);
      await tester.tap(find.text('约 15 分钟后'));
      await tester.pumpAndSettle();
      expect(find.textContaining('预约已保存，本机提醒同步失败'), findsOneWidget);
      scheduler.failSync = false;
      await tester.tap(find.text('重试本机提醒'));
      await tester.pumpAndSettle();
      expect(repo.calls, hasLength(1));
      expect(scheduler.syncs, 2);
      expect(find.text('重试本机提醒'), findsNothing);
    },
  );
  testWidgets(
    'denied system permission and family off switch never book reminders',
    (tester) async {
      final repo = FakeReminders(),
          scheduler = FakeScheduler()..granted = false;
      await show(tester, repo, scheduler);
      await tester.tap(find.text('约 15 分钟后'));
      await tester.pumpAndSettle();
      expect(repo.calls, isEmpty);
      expect(find.textContaining('未取得系统通知权限'), findsOneWidget);
      repo.state = ReviewReminder.fromJson(stateJson(enabled: false));
      await tester.tap(find.text('重新核对'));
      await tester.pumpAndSettle();
      expect(find.text('家长已关闭任务提醒。'), findsOneWidget);
      expect(find.text('约 15 分钟后'), findsNothing);
    },
  );
  testWidgets(
    'review reminder options remain usable at 360px and double text size',
    (tester) async {
      tester.view.physicalSize = const Size(360, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await show(tester, FakeReminders(), FakeScheduler(), scale: 2);
      await tester.ensureVisible(find.text('约 60 分钟后'));
      await tester.tap(find.text('约 60 分钟后'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已预约：'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'review hub exposes later reminder for active online review queues',
    (tester) async {
      final repo = FakeReminders();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authAccountIdProvider.overrideWithValue('owner'),
            familiesProvider.overrideWith((_) => [family]),
            taskRepositoryProvider.overrideWithValue(FakeTaskRepository()),
            reviewOverviewProvider.overrideWith(
              (ref, child) async => {
                'task_id': 'task',
                'due': 2,
                'backlog': 0,
                'reminder': stateJson(),
              },
            ),
            reviewRepositoryProvider.overrideWithValue(FakeReviewRepository()),
            reviewReminderRepositoryProvider.overrideWithValue(repo),
          ],
          child: const MaterialApp(
            home: ReviewHubScreen(childId: 'child', familyId: 'family'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('今日复习'));
      await tester.pumpAndSettle();
      expect(find.text('稍后提醒'), findsOneWidget);
      await tester.tap(find.text('稍后提醒'));
      await tester.pumpAndSettle();
      expect(find.text('稍后提醒我复习'), findsOneWidget);
      expect(find.text('约 15 分钟后'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

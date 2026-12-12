import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/time/family_time_zones.dart';
import '../domain/task_reminder_policy.dart';
import '../domain/task_reminders.dart';
import 'task_alarm_backend.dart';
import 'remote_task_push.dart';
import '../../../core/diagnostics/startup_timings.dart';

final notificationSchedulerProvider = Provider<NotificationScheduler>(
  (ref) => const DisabledNotificationScheduler(),
);
final notificationErrorProvider = StateProvider<String?>((ref) => null);

abstract interface class NotificationScheduler {
  Future<bool> requestPermission();
  Future<void> setScope(String? childId);
  Future<void> synchronize(
    String childId,
    List<Map<String, dynamic>> reminders,
  );
}

abstract interface class TaskReminderPlanScheduler
    implements NotificationScheduler {
  /// Rows actually applied to this child. A superseded scope has no receipt.
  Future<List<Map<String, dynamic>>?> synchronizePlan(
    String childId,
    List<Map<String, dynamic>> reminders,
  );
}

abstract interface class ParentMessageScheduler {
  Future<bool> showParentMessages(String scope, Set<String> kinds);
}

abstract interface class TaskReminderLifecycle {
  void resumed();
}

abstract interface class TaskReminderCancellation {
  /// Retire only the active child's plan; preserve another child's or the
  /// parent's notification scope, including its remote registration.
  Future<void> cancelTaskReminders(String childId);
  Future<void> retainTaskReminders(String childId, ReminderTaskFilter keep);
}

Future<void> cancelDeletedChildReminders(
  NotificationScheduler scheduler,
  String childId, {
  required String? familyId,
  required String? homeChildId,
}) {
  if (scheduler is FamilyReminderCancellation) {
    return (scheduler as FamilyReminderCancellation).cancelDeletedChild(
      childId,
      familyId,
    );
  }
  if (homeChildId != null && homeChildId != childId) return Future.value();
  return scheduler.setScope(null);
}

abstract interface class FamilyReminderCancellation {
  Future<void> cancelDeletedChild(String childId, String? familyId);
  Future<void> cancelFamilyAccess(
    String owner,
    String family,
    Set<String> childIds,
  );
}

class DisabledNotificationScheduler implements NotificationScheduler {
  const DisabledNotificationScheduler();
  @override
  Future<bool> requestPermission() async => false;
  @override
  Future<void> setScope(String? childId) async {}
  @override
  Future<void> synchronize(
    String childId,
    List<Map<String, dynamic>> reminders,
  ) async {}
}

int reminderNotificationId(String value) {
  var hash = 2166136261;
  for (final byte in utf8.encode(value)) {
    hash = ((hash ^ byte) * 16777619) & 0x7fffffff;
  }
  return hash;
}

class LocalNotificationScheduler
    implements
        TaskReminderPlanScheduler,
        ParentMessageScheduler,
        TaskReminderLifecycle,
        TaskReminderCancellation,
        FamilyReminderCancellation {
  LocalNotificationScheduler({
    FlutterLocalNotificationsPlugin? plugin,
    TaskAlarmBackend? taskAlarms,
    this.onScopeChanged,
    this.remoteTaskPush,
  }) : _plugin = plugin ?? FlutterLocalNotificationsPlugin(),
       _taskAlarms = taskAlarms ?? MethodChannelTaskAlarms();
  final TaskAlarmBackend _taskAlarms;
  final Future<void> Function(String?)? onScopeChanged;
  final RemoteTaskPush? Function()? remoteTaskPush;
  final FlutterLocalNotificationsPlugin _plugin;
  @override
  void resumed() => remoteTaskPush?.call()?.resumed();
  Future<void>? _initialization;
  Future<void> _queue = Future.value();
  String? _scope;
  @override
  Future<void> cancelFamilyAccess(
    String owner,
    String family,
    Set<String> childIds,
  ) =>
      _scope == 'parent:$owner:$family' ||
          childIds.contains(_scope) ||
          (_scope == null && !_scopeInitialized)
      ? setScope(null)
      : Future.value();
  bool _scopeInitialized = false;
  bool _hasReceivedScope = false;
  int _version = 0;
  List<Map<String, dynamic>> _appliedTaskRows = const [];
  bool get _supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);
  Future<void> _initialize() => _initialization ??=
      () async {
        if (!_supported) return;
        measureStartupSync(StartupPhase.timezone, ensureFamilyTimeZones);
        await measureStartup(
          StartupPhase.notificationPlugin,
          () => _plugin.initialize(
            settings: const InitializationSettings(
              android: AndroidInitializationSettings('ic_notification'),
              iOS: DarwinInitializationSettings(
                requestAlertPermission: false,
                requestSoundPermission: false,
                requestBadgePermission: false,
              ),
            ),
          ),
        );
      }().catchError((Object error) {
        _initialization = null;
        throw error;
      });
  Future<void> _serialize(Future<void> Function() operation) {
    final result = _queue.then((_) => operation());
    _queue = result.catchError((Object _) {});
    return result;
  }

  Future<void> _clearAll() async {
    _appliedTaskRows = const [];
    await remoteTaskPush?.call()?.disable();
    if (defaultTargetPlatform == TargetPlatform.android) {
      await measureStartup(StartupPhase.taskAlarmClear, _taskAlarms.clear);
    }
    await measureStartup(StartupPhase.notificationClear, _plugin.cancelAll);
  }

  @override
  Future<bool> requestPermission() async {
    if (!_supported) return false;
    await _initialize();
    final granted = defaultTargetPlatform == TargetPlatform.android
        ? await _plugin
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.requestNotificationsPermission()
        : await _plugin
              .resolvePlatformSpecificImplementation<
                IOSFlutterLocalNotificationsPlugin
              >()
              ?.requestPermissions(alert: true, sound: true, badge: false);
    final preferences = await SharedPreferences.getInstance();
    await preferences.setBool('task_notifications_enabled', granted == true);
    if (granted != true) {
      await _serialize(_clearAll);
    }
    return granted == true;
  }

  Future<bool> _permissionGranted() async =>
      (defaultTargetPlatform == TargetPlatform.android
          ? await _plugin
                .resolvePlatformSpecificImplementation<
                  AndroidFlutterLocalNotificationsPlugin
                >()
                ?.areNotificationsEnabled()
          : (await _plugin
                    .resolvePlatformSpecificImplementation<
                      IOSFlutterLocalNotificationsPlugin
                    >()
                    ?.checkPermissions())
                ?.isEnabled) ==
      true;

  @override
  Future<void> setScope(String? childId) {
    if (_scopeInitialized && _scope == childId && childId != null) {
      return Future.value();
    }
    // Startup already suspended native delivery before restoring the account.
    // Its first empty local scope must not erase a valid persisted opt-in.
    final initialEmptyScope = !_hasReceivedScope && childId == null;
    _hasReceivedScope = true;
    _scopeInitialized = true;
    _scope = childId;
    _version++;
    final version = _version;
    final remoteFence = initialEmptyScope
        ? Future<void>.value()
        : onScopeChanged?.call(childId) ?? Future<void>.value();
    // Attach an error handler immediately while another local operation may
    // still own the queue; the queued await below still propagates the error.
    unawaited(remoteFence.catchError((Object _) {}));
    return _serialize(() async {
      await remoteFence;
      if (!_supported) return;
      await _initialize();
      await _clearAll();
    }).catchError((Object error) {
      if (_version == version) _scopeInitialized = false;
      throw error;
    });
  }

  @override
  Future<void> cancelDeletedChild(String childId, String? familyId) {
    final scope = _scope;
    if (scope != null && scope.startsWith('parent:')) {
      // A tombstone may arrive after the family directory has dropped the child.
      // Revalidate an unknown family before allowing any queued parent push.
      if (familyId == null || scope.endsWith(':$familyId')) {
        return setScope(null);
      }
      return Future.value();
    }
    return cancelTaskReminders(childId);
  }

  @override
  Future<void> cancelTaskReminders(String childId) =>
      _scope == childId || (_scope == null && !_scopeInitialized)
      ? setScope(null)
      : Future<void>.value();

  @override
  Future<void> retainTaskReminders(
    String childId,
    ReminderTaskFilter keep,
  ) async {
    if (_scope != childId) {
      if (!_scopeInitialized) await cancelTaskReminders(childId);
      return;
    }
    _version++;
    await _synchronize(childId, const [], receipt: false, keep: keep);
  }

  @override
  Future<void> synchronize(
    String childId,
    List<Map<String, dynamic>> reminders,
  ) async {
    await _synchronize(childId, reminders, receipt: false);
  }

  @override
  Future<List<Map<String, dynamic>>?> synchronizePlan(
    String childId,
    List<Map<String, dynamic>> reminders,
  ) => _synchronize(childId, reminders, receipt: true);

  Future<List<Map<String, dynamic>>?> _synchronize(
    String childId,
    List<Map<String, dynamic>> reminders, {
    required bool receipt,
    ReminderTaskFilter? keep,
  }) async {
    final version = _version;
    List<Map<String, dynamic>>? applied;
    await _serialize(() async {
      if (!_supported || _scope != childId || version != _version) return;
      await _initialize();
      final preferences = await SharedPreferences.getInstance();
      if (preferences.getBool('task_notifications_enabled') != true ||
          !await _permissionGranted()) {
        // A system-settings change can revoke a previously granted permission.
        // Remove persisted alarms so a later grant cannot revive stale plans.
        await _clearAll();
        applied = const [];
        return;
      }
      final now = DateTime.now();
      final desired = <int, Map<String, dynamic>>{};
      // Android schedules future alarms. iOS keeps a bounded receipt allowlist,
      // including just-due slots that can still arrive within the 15-minute TTL.
      // Filter the plan that actually reached this device. Raw server cache can
      // still include tasks the child has already completed offline.
      final rows = keep == null
          ? reminders
          : filterReminderTasks(_appliedTaskRows, keep);
      for (final reminder in rows) {
        final at = DateTime.parse(reminder['remind_at'] as String);
        if (defaultTargetPlatform == TargetPlatform.iOS
            ? !at.isAfter(now.subtract(const Duration(minutes: 15)))
            : !at.isAfter(now)) {
          continue;
        }
        var id = reminderNotificationId('$childId:${reminder['reminder_key']}');
        while (desired.containsKey(id)) {
          id = (id + 1) & 0x7fffffff;
        }
        desired[id] = reminder;
        if (desired.length == 60) break;
      }
      if (_scope != childId || version != _version) return;
      List<Map<String, Object>> alarms;
      try {
        alarms = [
          for (final entry in desired.entries)
            taskAlarmPayload(entry.key, entry.value),
        ];
      } catch (_) {
        await _clearAll();
        rethrow;
      }
      if (_scope != childId || version != _version) return;
      _appliedTaskRows = const [];
      if (defaultTargetPlatform == TargetPlatform.android) {
        await _taskAlarms.replace(alarms);
        _appliedTaskRows = desired.values.toList(growable: false);
        if (!receipt || _scope != childId || version != _version) return;
        final pending = await _taskAlarms.pending();
        if (_scope != childId || version != _version) return;
        final instants = {for (final alarm in alarms) alarm['id']: alarm['at']};
        if (pending.any(
          (alarm) =>
              alarm['at'] is! int || instants[alarm['id']] != alarm['at'],
        )) {
          throw StateError('本机仍有未核对的旧提醒，请重试');
        }
        applied = [for (final alarm in pending) desired[alarm['id']]!];
      } else {
        final remote = remoteTaskPush?.call();
        if (remote != null) {
          await remote.setScope(childId);
          if (_scope != childId || version != _version) return;
          if (!await remote.synchronize(childId, alarms)) return;
        } else if (alarms.isNotEmpty) {
          throw StateError('此版本尚未配置 iPhone 远程任务提醒，应用内提醒仍可使用。');
        }
        _appliedTaskRows = desired.values.toList(growable: false);
        if (receipt) applied = _appliedTaskRows;
      }
    });
    return _scope == childId && version == _version ? applied : null;
  }

  @override
  Future<bool> showParentMessages(String scope, Set<String> kinds) async {
    const messages = {
      'redemption': '有兑换申请待审批，请打开应用查看家长消息。',
      'weekly': '上周学习报告可以查看了，请打开应用查看家长消息。',
      'sync': '本机有同步问题需要关注，请打开同步中心查看。',
    };
    if (kinds.isEmpty || !kinds.every(messages.containsKey)) return false;
    final version = _version;
    var shown = false;
    await _serialize(() async {
      if (!_supported || _scope != scope || version != _version) return;
      await _initialize();
      final preferences = await SharedPreferences.getInstance();
      if (preferences.getBool('task_notifications_enabled') != true) return;
      for (final kind in kinds) {
        if (!await _permissionGranted()) return;
        if (_scope != scope || version != _version) return;
        await _plugin.show(
          id: reminderNotificationId('parent:$scope:$kind'),
          title: '学习星球 · 家长消息',
          body: messages[kind],
          notificationDetails: const NotificationDetails(
            android: AndroidNotificationDetails(
              'learning_parents',
              '家长消息',
              channelDescription: '兑换申请、同步异常和周报',
              onlyAlertOnce: true,
              visibility: NotificationVisibility.private,
            ),
            iOS: DarwinNotificationDetails(),
          ),
          payload: 'parent_messages',
        );
      }
      shown = _scope == scope && version == _version;
    });
    return shown;
  }
}

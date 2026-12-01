import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:uuid/uuid.dart';
import '../../../core/offline/network_failure.dart';
import '../../auth_family/application/auth_providers.dart';
import '../../auth_family/application/family_providers.dart';
import '../../notifications/data/parent_notification_device.dart';
import '../../tasks/data/notification_scheduler.dart';
import '../../tasks/data/schedule_repository.dart';
import '../data/review_reminder_repository.dart';
import '../domain/review_reminder.dart';

enum _ReminderIssue implements Exception {
  scopeChanged('当前孩子或提醒设置已变化，请重新打开复习。'),
  parentMode('这台设备正在接收家长提醒，请先到家长消息里切换为孩子任务提醒。'),
  unavailable('这台设备暂时无法设置任务提醒，可以在应用内查看复习任务。'),
  permission('未取得系统通知权限，请在手机设置中允许通知，再回来重试。'),
  passed('刚才预约的时间已经过去，请选一个新的提醒时间。'),
  notScheduled('这次提醒还没排到这台设备上。请检查通知设置，或等其他提醒减少后重试。');

  const _ReminderIssue(this.guidance);
  final String guidance;
}

String _reminderGuidance(Object error, {bool syncing = false}) {
  if (error is _ReminderIssue) return error.guidance;
  if (isNetworkFailure(error)) return '请检查网络连接后重试。';
  final fallback = syncing ? '请稍后点“重试本机提醒”。' : '请点“重新核对”查看最新预约。';
  // Only known reminder errors become family-facing text. SDK messages, hints
  // and native details may include private record identifiers.
  return switch (error) {
    PostgrestException(message: '该时点处于安静时段，请选择其他时间') => '这个时间是家庭安静时段，请选其他时间。',
    PostgrestException(message: '提醒时间已跨到次日，请选择更早的时间') => '这个时间已到第二天，请选今天更早的时间。',
    PostgrestException(message: '提醒已在其他设备更新，请刷新后再选择') =>
      '预约已在其他设备上更改，请点“重新核对”后再选择。',
    PostgrestException(message: '家长已关闭任务提醒') => '家长已关闭任务提醒。请和家长确认提醒设置。',
    PostgrestException(message: '这次复习已结束，请刷新查看今日任务') => '这次复习已结束，请返回查看今天的任务。',
    PostgrestException(message: 'Authentication required') ||
    StateError(message: '请先登录') => '请重新登录后再打开复习。',
    PostgrestException(code: '42501') => '当前账号无法访问这次复习，请重新打开复习。',
    StateError(
      message: '账号或孩子数据已变化，请重新打开复习' ||
          '提醒账号或孩子数据已变化' ||
          '账号或孩子数据已变化，请刷新提醒' ||
          '任务提醒范围已变化，请刷新。',
    ) ||
    PlatformException(
      code: 'alarm_scope_changed',
    ) => _ReminderIssue.scopeChanged.guidance,
    StateError(
      message: '此设备暂不支持远程任务提醒。' || '此版本尚未配置 iPhone 远程任务提醒，应用内提醒仍可使用。',
    ) =>
      _ReminderIssue.unavailable.guidance,
    StateError(message: '暂未取得 iPhone 远程提醒授权，请重试。') =>
      '这台 iPhone 还没启用远程提醒，请检查通知设置后重试。',
    _ => fallback,
  };
}

String _syncFailure(Object error) =>
    '本机提醒同步失败。${_reminderGuidance(error, syncing: true)}';

class ReviewReminderDialog extends ConsumerStatefulWidget {
  const ReviewReminderDialog({
    required this.childId,
    required this.familyId,
    required this.taskId,
    super.key,
  });
  final String childId, familyId, taskId;
  @override
  ConsumerState<ReviewReminderDialog> createState() =>
      _ReviewReminderDialogState();
}

class _ReviewReminderDialogState extends ConsumerState<ReviewReminderDialog> {
  ReviewReminder? _state;
  ({String id, int minutes, int revision})? _pending;
  bool _busy = true, _needsSync = false;
  String? _error;
  late final String? _owner;
  @override
  void initState() {
    super.initState();
    _owner = ref.read(authAccountIdProvider);
    _load();
  }

  bool get _current {
    if (!mounted ||
        _owner == null ||
        ref.read(signingOutProvider) ||
        ref.read(authAccountIdProvider) != _owner) {
      return false;
    }
    final directory = ref.read(familiesProvider);
    if (directory.hasError) return false;
    final children = directory.valueOrNull?.expand((family) => family.children);
    final selected = ref.read(selectedChildIdProvider);
    final child =
        children?.where((child) => child.id == selected).firstOrNull ??
        children?.firstOrNull;
    return child?.id == widget.childId && child?.familyId == widget.familyId;
  }

  Future<void> _load({bool reconcile = false}) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(familiesProvider.future);
      if (!_current) return;
      final state = await ref
          .read(reviewReminderRepositoryProvider)
          .load(widget.taskId);
      if (!_current) return;
      setState(() {
        _state = state;
        _pending = null;
        if (reconcile) _needsSync = true;
      });
      if (reconcile) {
        try {
          await _sync();
        } catch (error) {
          if (_current) setState(() => _error = _syncFailure(error));
        }
      }
    } catch (error) {
      if (mounted) setState(() => _error = '读取失败。${_reminderGuidance(error)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _checkDevice() async {
    if (!_current) throw _ReminderIssue.scopeChanged;
    final device = ref.read(parentNotificationDeviceProvider);
    if (device != null && await device.isParentMode(widget.familyId)) {
      throw _ReminderIssue.parentMode;
    }
    if (!_current) throw _ReminderIssue.scopeChanged;
  }

  Future<void> _sync() async {
    await _checkDevice();
    final scheduler = ref.read(notificationSchedulerProvider);
    final rows = await ref
        .read(scheduleRepositoryProvider)
        .loadReminders(widget.childId);
    await _checkDevice();
    await scheduler.setScope(widget.childId);
    await _checkDevice();
    if (scheduler is! TaskReminderPlanScheduler) {
      throw _ReminderIssue.unavailable;
    }
    final applied = await scheduler.synchronizePlan(widget.childId, rows);
    await _checkDevice();
    if (applied == null) throw _ReminderIssue.scopeChanged;
    final at = _state?.at;
    if (at != null && !at.isAfter(DateTime.now())) throw _ReminderIssue.passed;
    if (at != null &&
        !applied.any(
          (row) =>
              DateTime.tryParse(
                    row['remind_at'] as String? ?? '',
                  )?.isAtSameMomentAs(at) ==
                  true &&
              (row['tasks'] as List? ?? []).any(
                (task) => task is Map && task['task_id'] == widget.taskId,
              ),
        )) {
      throw _ReminderIssue.notScheduled;
    }
    if (mounted) setState(() => _needsSync = false);
  }

  Future<void> _submit(int minutes) async {
    if (_busy || !_current || _state == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _checkDevice();
      if (minutes > 0) {
        if (!await ref
            .read(notificationSchedulerProvider)
            .requestPermission()) {
          throw _ReminderIssue.permission;
        }
        await _checkDevice();
      }
      if (!_current) return;
      _pending ??= (
        id: const Uuid().v4(),
        minutes: minutes,
        revision: _state!.revision,
      );
      final request = _pending!;
      final state = await ref.read(scheduleRepositoryProvider).changeReminders(
        widget.childId,
        () async {
          await _checkDevice();
          return ref
              .read(reviewReminderRepositoryProvider)
              .set(
                widget.taskId,
                request.minutes,
                request.revision,
                request.id,
              );
        },
      );
      if (!_current) return;
      setState(() {
        _state = state;
        _pending = null;
        _needsSync = true;
      });
      ref.invalidate(remindersProvider(widget.childId));
      try {
        await _sync();
      } catch (error) {
        final result = minutes == 0 ? '预约已取消' : '预约已保存';
        if (mounted) setState(() => _error = '$result，${_syncFailure(error)}');
      }
    } catch (error) {
      if (!isNetworkFailure(error)) _pending = null;
      if (mounted) {
        setState(
          () => _error = _pending == null
              ? '未能设置。${_reminderGuidance(error)}'
              : '结果尚未确认，请重试原请求或重新核对。',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _retrySync() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _sync();
    } catch (error) {
      if (mounted) setState(() => _error = _syncFailure(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(authAccountIdProvider);
    ref.watch(signingOutProvider);
    ref.watch(familiesProvider);
    ref.watch(selectedChildIdProvider);
    return AlertDialog(
      title: const Text('稍后提醒我复习'),
      content: !_current
          ? const Text('当前账号、家庭或孩子已变化，请重新打开复习。')
          : SizedBox(
              width: 360,
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('为今天的复习队列预约一次提醒。题目和复测日期保持不变，仍可随时开始。'),
                    const SizedBox(height: 12),
                    if (_busy) const LinearProgressIndicator(),
                    if (_state case final state?) ...[
                      Text(
                        state.at == null
                            ? '当前没有未来预约'
                            : '已预约：${state.local ?? state.at!.toLocal()}',
                      ),
                      if (!state.allowed)
                        const Text('这次复习已结束，不能再预约提醒。')
                      else if (!state.enabled)
                        const Text('家长已关闭任务提醒。')
                      else
                        Wrap(
                          spacing: 8,
                          children: [
                            for (final minutes in [15, 30, 60])
                              OutlinedButton(
                                onPressed: _busy || _pending != null
                                    ? null
                                    : () => _submit(minutes),
                                child: Text('约 $minutes 分钟后'),
                              ),
                          ],
                        ),
                      if (state.at != null)
                        TextButton(
                          onPressed: _busy || _pending != null
                              ? null
                              : () => _submit(0),
                          child: const Text('取消这次预约'),
                        ),
                    ],
                    if (_error != null) Text(_error!, semanticsLabel: _error),
                    if (_pending != null)
                      TextButton(
                        onPressed: _busy
                            ? null
                            : () => _submit(_pending!.minutes),
                        child: const Text('重试原请求'),
                      ),
                    if (_needsSync)
                      TextButton(
                        onPressed: _busy ? null : _retrySync,
                        child: const Text('重试本机提醒'),
                      ),
                    TextButton(
                      onPressed: _busy ? null : () => _load(reconcile: true),
                      child: const Text('重新核对'),
                    ),
                  ],
                ),
              ),
            ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('完成'),
        ),
      ],
    );
  }
}

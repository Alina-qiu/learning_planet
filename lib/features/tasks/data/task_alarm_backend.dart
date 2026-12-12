import 'package:flutter/services.dart';

/// Android owns delivery-time checks; no child identity or task text is sent.
abstract interface class TaskAlarmBackend {
  Future<void> clear();
  Future<void> replace(List<Map<String, Object>> alarms);
  Future<List<Map<String, dynamic>>> pending();
}

class MethodChannelTaskAlarms implements TaskAlarmBackend {
  static const channel = MethodChannel('learning_planet/task_alarms');
  int? _revision;
  @override
  Future<void> clear() async {
    _revision = await channel.invokeMethod<int>('clear');
    if (_revision == null) throw StateError('本机提醒范围未能清理');
  }

  @override
  Future<void> replace(List<Map<String, Object>> alarms) async {
    if (_revision == null) await clear();
    try {
      await channel.invokeMethod<void>('replace', {
        'revision': _revision,
        'alarms': alarms,
      });
    } on PlatformException {
      // Native replacement failures also retire the previous policy.
      _revision = null;
      rethrow;
    }
  }

  @override
  Future<List<Map<String, dynamic>>> pending() async {
    final rows = await channel.invokeListMethod<dynamic>('pending');
    if (rows == null) throw StateError('未收到本机提醒清单，请重试');
    return rows.map((row) => Map<String, dynamic>.from(row as Map)).toList();
  }
}

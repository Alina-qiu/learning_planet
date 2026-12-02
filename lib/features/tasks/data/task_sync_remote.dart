import 'package:supabase_flutter/supabase_flutter.dart';

abstract interface class TaskSyncRemote {
  Future<Map<String, dynamic>> snapshot(String childId);
  Future<Map<String, dynamic>> apply(Map<String, dynamic> command);
}

abstract interface class ReviewTaskSyncRemote {
  Future<Map<String, dynamic>> reviewSnapshot(String taskId);
}

class SupabaseTaskSyncRemote implements TaskSyncRemote, ReviewTaskSyncRemote {
  SupabaseTaskSyncRemote(this.client);
  final SupabaseClient client;

  @override
  Future<Map<String, dynamic>> reviewSnapshot(String taskId) => client
      .rpc<Map<String, dynamic>>(
        'load_review_task',
        params: {'target_task_id': taskId},
      )
      .timeout(const Duration(seconds: 10));

  @override
  Future<Map<String, dynamic>> snapshot(String childId) async =>
      Map<String, dynamic>.from(
        await client
            .rpc<Map<String, dynamic>>(
              'task_sync_snapshot',
              params: {'target_child_id': childId},
            )
            .timeout(const Duration(seconds: 10)),
      );

  @override
  Future<Map<String, dynamic>> apply(Map<String, dynamic> command) async {
    var request = client.rpc<Map<String, dynamic>>(
      'apply_task_command',
      params: {'command': command},
    );
    final original = client.accessToken == null
        ? client.auth.currentSession
        : null;
    if (original != null) {
      // GoTrue may return the next login's token when a refresh overlaps logout.
      final session = original.isExpired
          ? await client.auth.getSession().timeout(const Duration(seconds: 10))
          : original;
      if (session == null ||
          session.user.id != original.user.id ||
          client.auth.currentUser?.id != original.user.id) {
        throw StateError('登录账号已变化，请重新打开任务');
      }
      request = request.setHeader(
        'Authorization',
        'Bearer ${session.accessToken}',
      );
    }
    return Map<String, dynamic>.from(
      await request.timeout(const Duration(seconds: 10)),
    );
  }
}

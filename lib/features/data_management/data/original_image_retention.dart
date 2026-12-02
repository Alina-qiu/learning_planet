import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../tasks/application/task_providers.dart';
import '../../tasks/data/offline_task_repository.dart';

const originalRetentionDays = [30, 90, 365];

class OriginalImageRetention {
  const OriginalImageRetention(
    this.familyId,
    this.days,
    this.version,
    this.canEdit,
  );
  final String familyId;
  final int? days;
  final int version;
  final bool canEdit;
}

final originalImageRetentionRepositoryProvider = Provider((ref) {
  final client = taskSupabaseClient(ref.watch(taskRepositoryProvider));
  if (client == null) throw StateError('请先连接家庭服务');
  return OriginalImageRetentionRepository(client);
});

class OriginalImageRetentionRepository {
  const OriginalImageRetentionRepository(this.client);
  final SupabaseClient client;

  Future<OriginalImageRetention> _request(
    String name,
    String family,
    Map<String, dynamic> params,
  ) async {
    final result = await client
        .rpc<Map<String, dynamic>>(
          name,
          params: {'target_family_id': family, ...params},
        )
        .timeout(const Duration(seconds: 15));
    final days = result['retention_days'];
    if (result['family_id'] != family ||
        !result.containsKey('retention_days') ||
        (days != null &&
            (days is! int || !originalRetentionDays.contains(days))) ||
        result['version'] is! int ||
        (result['version'] as int) < 0 ||
        result['can_edit'] is! bool) {
      throw const FormatException('服务端原图设置回执不匹配');
    }
    return OriginalImageRetention(
      family,
      days as int?,
      result['version'] as int,
      result['can_edit'] as bool,
    );
  }

  Future<OriginalImageRetention> load(String family) =>
      _request('get_original_image_retention', family, {});

  Future<OriginalImageRetention> save(
    OriginalImageRetention previous,
    int? days,
  ) async {
    final saved = await _request(
      'set_original_image_retention',
      previous.familyId,
      {'retention_days': days, 'expected_version': previous.version},
    );
    final expectedVersion = previous.version + (days == previous.days ? 0 : 1);
    if (saved.days != days ||
        !saved.canEdit ||
        saved.version != expectedVersion) {
      throw const FormatException('保存结果需重新核对');
    }
    return saved;
  }
}

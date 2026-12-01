import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../tasks/application/task_providers.dart';
import '../../tasks/data/offline_task_repository.dart';

/// Restores the labels of preselected questions without paging through the catalog.
final worksheetQuestionTitlesProvider = FutureProvider.autoDispose
    .family<
      Map<String, String>,
      ({String child, String family, List<String> ids})
    >((ref, selection) async {
      final ids = selection.ids.toSet();
      if (ids.isEmpty) return {};
      if (ids.length > 100) throw ArgumentError('每份练习卷最多选择 100 题');
      final client = taskSupabaseClient(ref.watch(taskRepositoryProvider));
      final owner = client?.auth.currentUser?.id;
      if (client == null || owner == null) throw StateError('请先登录再读取已选题目');

      final rows = await client
          .from('wrong_questions')
          .select('id,child_id,final_text,children!inner(family_id)')
          .eq('child_id', selection.child)
          .eq('children.family_id', selection.family)
          .eq('deleting', false)
          .inFilter('id', ids.toList())
          .timeout(const Duration(seconds: 15));
      if (client.auth.currentUser?.id != owner) throw StateError('登录账号已变化');
      final titles = <String, String>{};
      for (final row in rows) {
        final id = row['id'];
        final child = row['children'];
        if (id is! String ||
            !ids.contains(id) ||
            row['child_id'] != selection.child ||
            child is! Map ||
            child['family_id'] != selection.family ||
            row['final_text'] is! String) {
          throw StateError('返回的已选题目与当前家庭或孩子不符');
        }
        titles[id] = row['final_text'] as String;
      }
      return titles;
    });

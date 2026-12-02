import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/offline/network_failure.dart';
import '../../auth_family/application/family_providers.dart';
import '../data/economy_repository.dart';
import '../domain/review_reward_statement.dart';

typedef ReviewStatementScope = ({
  String child,
  String family,
  String entryId,
  String taskId,
});
final reviewRewardStatementProvider = FutureProvider.autoDispose
    .family<ReviewRewardStatement, ReviewStatementScope>((ref, scope) {
      final repository = ref.watch(economyRepositoryProvider);
      ref.watch(parentAuthorizationRevisionProvider);
      if (ref.watch(activeParentFamilyProvider) != scope.family ||
          repository is! ReviewStatementRepository) {
        throw StateError('请返回首页重新验证家长PIN');
      }
      return repository.reviewRewardStatement(
        scope.child,
        scope.family,
        scope.entryId,
        scope.taskId,
      );
    });

class ReviewRewardStatementScreen extends ConsumerWidget {
  const ReviewRewardStatementScreen({required this.scope, super.key});
  final ReviewStatementScope scope;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final authorized = ref.watch(activeParentFamilyProvider) == scope.family;
    return Scaffold(
      appBar: AppBar(title: const Text('复习奖励明细')),
      body: SafeArea(
        child: !authorized
            ? const Center(child: Text('家长授权已结束，请返回首页重新验证PIN。'))
            : ref
                  .watch(reviewRewardStatementProvider(scope))
                  .when(
                    skipLoadingOnRefresh: false,
                    skipLoadingOnReload: false,
                    loading: () =>
                        const Center(child: CircularProgressIndicator()),
                    error: (error, _) => Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              isNetworkFailure(error)
                                  ? '复习奖励明细需联网读取。请连接网络后重试。'
                                  : '暂时无法读取复习奖励明细。请重试或返回首页重新验证家长PIN。',
                            ),
                            const SizedBox(height: 16),
                            FilledButton(
                              onPressed: () => ref.invalidate(
                                reviewRewardStatementProvider(scope),
                              ),
                              child: const Text('重试'),
                            ),
                          ],
                        ),
                      ),
                    ),
                    data: (detail) {
                      final totals = detail.totals,
                          styles = Theme.of(context).textTheme;
                      return ListView(
                        padding: const EdgeInsets.all(20),
                        children: [
                          Text(
                            detail.task['title'] as String,
                            style: styles.titleLarge,
                          ),
                          Text('任务日期 ${detail.task['due_date']}'),
                          const SizedBox(height: 16),
                          Text(
                            '整次应得 ${totals['earned_coins']} 金币 · ${totals['earned_xp']} XP',
                            style: styles.titleMedium,
                          ),
                          Text(
                            '已到账 ${totals['credited_coins']} 金币 · ${totals['credited_xp']} XP',
                          ),
                          Text('待家长确认 ${totals['pending_coins']} 金币'),
                          if (totals['rejected_coins']! > 0)
                            Text('家长已拒绝 ${totals['rejected_coins']} 金币'),
                          const Divider(height: 32),
                          Text('逐题奖励', style: styles.titleMedium),
                          if (detail.task['review_reward_policy'] == 1)
                            const Text('这次复习只记录了整次奖励，逐题金额未保存。'),
                          if (detail.items.isEmpty)
                            const Text('这次复习的逐题记录已不可用。')
                          else if (detail.hasMissingItems)
                            const Text('部分逐题记录已不可用，整次金额仍按原结算显示。'),
                          for (final item in detail.items) ...[
                            const SizedBox(height: 12),
                            Text(
                              "${item['sequence']}. ${(item['prompt'] as String?)?.trim().isNotEmpty == true ? item['prompt'] : '历史题干未保存'}",
                              style: styles.titleSmall,
                            ),
                            Text(switch (item['result']) {
                              true => '答对',
                              false => '答错',
                              _ => '作答结果未保存',
                            }),
                            if (item['reward_coins'] != null)
                              Text(
                                '本题应得 ${item['reward_coins']} 金币 · ${item['reward_xp']} XP',
                              ),
                          ],
                        ],
                      );
                    },
                  ),
      ),
    );
  }
}

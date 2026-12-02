import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/offline/network_failure.dart';
import '../../auth_family/application/family_providers.dart';
import '../data/economy_repository.dart';
import '../domain/redemption_ledger_details.dart';
import 'economy_text.dart';

typedef RedemptionLedgerScope = ({
  String child,
  String family,
  String entryId,
  String? sourceId,
});

final redemptionLedgerProvider = FutureProvider.autoDispose
    .family<RedemptionLedgerDetails, RedemptionLedgerScope>((ref, scope) async {
      ref.watch(parentAuthorizationRevisionProvider);
      if (ref.watch(activeParentFamilyProvider) != scope.family) {
        throw StateError('请重新验证家长 PIN');
      }
      final repository = ref.watch(economyRepositoryProvider);
      if (repository is! RedemptionLedgerRepository) {
        throw StateError('兑换服务不可用');
      }
      final data = await ref.watch(
        economyDataProvider((
          childId: scope.child,
          familyId: scope.family,
        )).future,
      );
      if (data['offline'] != true) {
        try {
          return await repository.redemptionDetails(
            scope.child,
            scope.family,
            scope.entryId,
            scope.sourceId,
          );
        } catch (error) {
          if (!isNetworkFailure(error)) rethrow;
        }
      }
      return repository.cachedRedemptionDetails(
        scope.child,
        scope.family,
        scope.entryId,
        scope.sourceId,
      );
    });

class RedemptionLedgerScreen extends ConsumerWidget {
  const RedemptionLedgerScreen({required this.scope, super.key});
  final RedemptionLedgerScope scope;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final details = ref.watch(redemptionLedgerProvider(scope));
    return Scaffold(
      appBar: AppBar(title: const Text('兑换流水明细')),
      body: SafeArea(
        child: details.when(
          skipLoadingOnRefresh: false,
          skipLoadingOnReload: false,
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(switch (error) {
                    UncachedLedgerEntry() => '本机尚未保存这笔流水的明细，请联网后重试。',
                    _ when isNetworkFailure(error) => '连接中断，请联网后重试。',
                    _ => '暂时无法读取这笔兑换，请返回账本刷新或重新验证家长 PIN。',
                  }),
                  TextButton(
                    onPressed: () =>
                        ref.invalidate(redemptionLedgerProvider(scope)),
                    child: const Text('重试'),
                  ),
                ],
              ),
            ),
          ),
          data: (value) {
            final time = EconomyTime(value.timezone);
            final r = value.redemption, e = value.entry;
            return ListView(
              padding: const EdgeInsets.all(20),
              children: [
                Text(
                  r?['reward_title'] ?? e['reward_title'] ?? '历史兑换',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: 12),
                Text(economySourceLabel(e['source_type'])),
                Text(ledgerChangeLabel(e)),
                Text('入账时间　${time.format(e['created_at'])}'),
                Text(time.label),
                const Divider(height: 32),
                if (value.cachedAt != null)
                  Text('离线记录 · 上次读取 ${time.format(value.cachedAt)}'),
                if (r == null)
                  Text(
                    value.cachedAt == null
                        ? '这笔流水的历史兑换申请已不可用。'
                        : '本机尚未保存对应申请，联网刷新账本后可再查看。',
                  )
                else ...[
                  Text('申请状态　${redemptionLabels[r['status']]}'),
                  Text('申请时冻结　${r['frozen_amount']} 金币'),
                  Text('申请时间　${time.format(r['created_at'])}'),
                  if (r['reward_rules'] is String &&
                      (r['reward_rules'] as String).trim().isNotEmpty)
                    Text('申请时规则　${r['reward_rules']}'),
                  if (r['status'] == 'requested' || r['status'] == 'approved')
                    Text('到期时间　${time.format(r['expires_at'])}'),
                  if (r['fulfilled_at'] != null)
                    Text('兑现时间　${time.format(r['fulfilled_at'])}'),
                  if (r['decision_reason'] is String &&
                      (r['decision_reason'] as String).trim().isNotEmpty)
                    Text('处理说明　${r['decision_reason']}'),
                  const SizedBox(height: 12),
                  SelectableText('申请编号　${r['id']}'),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}

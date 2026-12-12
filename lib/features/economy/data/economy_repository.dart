import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../tasks/application/task_providers.dart';
import '../../tasks/data/offline_task_repository.dart';
import '../../tasks/domain/task_sync_state.dart';
import '../../../core/offline/offline_store.dart';
import '../../auth_family/application/family_providers.dart';
import '../domain/economy_page.dart';
import 'economy_snapshots.dart';
import '../domain/wallet_adjustment_details.dart';
import '../domain/redemption_ledger_details.dart';
import '../domain/review_reward_statement.dart';

abstract interface class EconomyRepository {
  Future<Map<String, dynamic>> load(String childId, String familyId);
  Future<void> saveReward(
    String familyId,
    Map<String, dynamic> config, {
    String? rewardId,
  });
  Future<void> request(
    String childId,
    String rewardId,
    String key,
    int version,
  );
  Future<void> transition(String id, String operation, String reason);
  Future<void> adjust(String childId, Map<String, dynamic> command);
  Future<void> limit(String childId, int limit);
  Future<void> decide(String id, bool approve, String reason);
  Future<void> reconcile(String childId);
}

final economyRepositoryProvider = Provider<EconomyRepository>((ref) {
  final tasks = ref.watch(taskRepositoryProvider);
  final client = taskSupabaseClient(tasks);
  final parentFamily = ref.watch(activeParentFamilyProvider);
  ref.watch(parentAuthorizationRevisionProvider);
  if (client == null) throw StateError('请配置 Supabase');
  final repository = SupabaseEconomyRepository(
    client,
    store: tasks is OfflineTaskRepository ? tasks.store : null,
    includeInactive: (family) => parentFamily == family,
    authorizationRevision: () => ref.read(parentAuthorizationRevisionProvider),
  );
  ref.onDispose(repository.dispose);
  return repository;
});
final economyDataProvider = FutureProvider.autoDispose
    .family<Map<String, dynamic>, ({String childId, String familyId})>((
      ref,
      scope,
    ) {
      ref.listen(taskSyncStateProvider, (_, next) {
        if (next.valueOrNull?.phase == TaskSyncPhase.synced &&
            ref.state.valueOrNull?['offline'] == true) {
          ref.invalidateSelf();
        }
      });
      return ref
          .watch(economyRepositoryProvider)
          .load(scope.childId, scope.familyId);
    });

abstract interface class PagedEconomyRepository implements EconomyRepository {
  Future<EconomyPage> page(
    String childId,
    String familyId,
    String section, {
    Map<String, dynamic>? after,
  });
}

final parentRedemptionPageProvider = FutureProvider.autoDispose
    .family<
      EconomyPage,
      ({String childId, String familyId, RedemptionQueue queue})
    >((ref, scope) {
      ref.watch(parentAuthorizationRevisionProvider);
      if (ref.watch(activeParentFamilyProvider) != scope.familyId) {
        throw StateError('请验证家长 PIN');
      }
      final repository = ref.watch(economyRepositoryProvider);
      if (repository is! PagedEconomyRepository) throw StateError('无法读取兑换待办');
      return repository.page(scope.childId, scope.familyId, scope.queue.name);
    });

abstract interface class AuditedEconomyRepository implements EconomyRepository {
  Future<WalletAdjustmentDetails> adjustmentDetails(
    String child,
    String family,
    String entryId,
  );
}

abstract interface class RedemptionLedgerRepository
    implements EconomyRepository {
  Future<RedemptionLedgerDetails> redemptionDetails(
    String child,
    String family,
    String entryId,
    String? sourceId,
  );

  Future<RedemptionLedgerDetails> cachedRedemptionDetails(
    String child,
    String family,
    String entryId,
    String? sourceId,
  );
}

abstract interface class ReviewStatementRepository
    implements EconomyRepository {
  Future<ReviewRewardStatement> reviewRewardStatement(
    String child,
    String family,
    String entryId,
    String taskId,
  );
}

class SupabaseEconomyRepository
    implements
        PagedEconomyRepository,
        AuditedEconomyRepository,
        RedemptionLedgerRepository,
        ReviewStatementRepository {
  SupabaseEconomyRepository(
    this.client, {
    this.store,
    bool Function(String)? includeInactive,
    this.authorizationRevision = _defaultRevision,
  }) : includeInactive = includeInactive ?? ((_) => false);
  final SupabaseClient client;
  final OfflineStore? store;
  final bool Function(String) includeInactive;
  static int _defaultRevision() => 0;
  final int Function() authorizationRevision;
  bool _closed = false;
  late final snapshots = EconomySnapshots(
    accountId: () => client.auth.currentUser?.id,
    isCurrent: () => !_closed,
    store: store,
  );
  void dispose() => _closed = true;
  @override
  Future<WalletAdjustmentDetails> adjustmentDetails(
    String child,
    String family,
    String entryId,
  ) => _parentLedgerDetail(
    child,
    family,
    entryId,
    'wallet_adjustment_details',
    (data, owner) => WalletAdjustmentDetails.fromJson(
      data,
      owner: owner,
      child: child,
      family: family,
      entryId: entryId,
    ),
  );

  @override
  Future<RedemptionLedgerDetails> redemptionDetails(
    String child,
    String family,
    String entryId,
    String? sourceId,
  ) => _parentLedgerDetail(
    child,
    family,
    entryId,
    'redemption_ledger_details',
    (data, owner) {
      if (data['owner_id'] != owner ||
          data['family_id'] != family ||
          data['child_id'] != child ||
          data['family_timezone'] is! String ||
          data['entry'] is! Map ||
          !data.containsKey('redemption') ||
          data['redemption'] != null && data['redemption'] is! Map) {
        throw const FormatException('兑换记录范围不正确');
      }
      return RedemptionLedgerDetails.fromRows(
        entry: Map<String, dynamic>.from(data['entry'] as Map),
        redemption: (data['redemption'] as Map?)?.cast<String, dynamic>(),
        entryId: entryId,
        child: child,
        sourceId: sourceId,
        timezone: data['family_timezone'] as String,
      );
    },
  );

  @override
  Future<ReviewRewardStatement> reviewRewardStatement(
    String child,
    String family,
    String entryId,
    String taskId,
  ) => _parentLedgerDetail(
    child,
    family,
    entryId,
    'review_reward_statement',
    (data, owner) => ReviewRewardStatement.fromJson(
      data,
      owner: owner,
      family: family,
      child: child,
      entryId: entryId,
      taskId: taskId,
    ),
  );

  Future<T> _parentLedgerDetail<T>(
    String child,
    String family,
    String entryId,
    String rpc,
    T Function(Map<String, dynamic> data, String owner) parse,
  ) async {
    final owner = client.auth.currentUser?.id,
        privacy = store?.privacyGeneration;
    final revision = authorizationRevision();
    if (owner == null) throw StateError('请先登录');
    Future<void> check() async {
      await _check(owner, child, family, privacy);
      if (!includeInactive(family) || authorizationRevision() != revision) {
        throw StateError('请返回首页重新验证家长PIN');
      }
    }

    await check();
    final Map<String, dynamic> data;
    try {
      data = await client
          .rpc<Map<String, dynamic>>(
            rpc,
            params: {'target_child_id': child, 'target_ledger_id': entryId},
          )
          .timeout(const Duration(seconds: 15));
    } catch (_) {
      await check();
      rethrow;
    }
    await check();
    return parse(data, owner);
  }

  @override
  Future<RedemptionLedgerDetails> cachedRedemptionDetails(
    String child,
    String family,
    String entryId,
    String? sourceId,
  ) async {
    final revision = authorizationRevision();
    final data = await snapshots.load(
      child: child,
      family: family,
      parent: true,
      currentParent: () =>
          includeInactive(family) && authorizationRevision() == revision,
      checkAccess: (owner, privacy) => _check(owner, child, family, privacy),
    );
    final entry = (data['ledger'] as List)
        .cast<Map<String, dynamic>>()
        .where((e) => e['id'] == entryId)
        .firstOrNull;
    if (entry == null) throw const UncachedLedgerEntry();
    final redemption = (data['redemptions'] as List)
        .cast<Map<String, dynamic>>()
        .where((r) => r['id'] == entry['source_id'] && r['child_id'] == child)
        .firstOrNull;
    return RedemptionLedgerDetails.fromRows(
      entry: entry,
      redemption: redemption,
      entryId: entryId,
      child: child,
      sourceId: sourceId,
      timezone: data['family_timezone'] as String?,
      cachedAt: data['fetched_at'] as String,
    );
  }

  @override
  Future<void> reconcile(String childId) => snapshots.change(
    () => client.rpc<void>(
      'reconcile_wallet',
      params: {'target_child_id': childId},
    ),
  );
  Future<void> _check(
    String owner,
    String child,
    String family,
    int? privacy,
  ) async {
    void guard() {
      if (_closed ||
          client.auth.currentUser?.id != owner ||
          store?.privacyGeneration != privacy) {
        throw StateError('账号或资料已变化，请重新打开奖励页面');
      }
    }

    guard();
    if (store != null &&
        (await store!.accountDeletionJob(owner) != null ||
            await store!.isChildDeleted(child) ||
            await store!.familyAccessRevoked(
              owner,
              familyId: family,
              childId: child,
            ))) {
      throw StateError('该孩子已不可访问');
    }
    guard();
  }

  @override
  Future<EconomyPage> page(
    String childId,
    String familyId,
    String section, {
    Map<String, dynamic>? after,
  }) async {
    final owner = client.auth.currentUser?.id,
        privacy = store?.privacyGeneration;
    if (owner == null) throw StateError('请先登录');
    final parentQueue = RedemptionQueue.values.any(
      (queue) => queue.name == section,
    );
    if (!parentQueue &&
        !const [
          'rewards',
          'redemptions',
          'pending',
          'ledger',
        ].contains(section)) {
      throw ArgumentError('Invalid section');
    }
    final inactive = includeInactive(familyId);
    if (parentQueue && !inactive) throw StateError('请验证家长 PIN');
    await _check(owner, childId, familyId, privacy);
    final data = await client
        .rpc<Map<String, dynamic>>(
          parentQueue ? 'parent_redemption_page' : 'economy_page',
          params: {
            'target_child_id': childId,
            'target_family_id': familyId,
            if (parentQueue) 'target_status': section else 'section': section,
            'page_size': 50,
            'after_created_at': after?['created_at'],
            'after_id': after?['id'],
            if (!parentQueue) 'include_inactive': inactive,
          },
        )
        .timeout(const Duration(seconds: 15));
    await _check(owner, childId, familyId, privacy);
    if (inactive != includeInactive(familyId)) throw StateError('显示范围已变化，请刷新');
    return EconomyPage.fromJson(
      data,
      owner: owner,
      child: childId,
      family: familyId,
      section: section,
      includeInactive: inactive,
      after: after,
    );
  }

  @override
  Future<Map<String, dynamic>> load(String childId, String familyId) async {
    return snapshots.load(
      child: childId,
      family: familyId,
      parent: includeInactive(familyId),
      currentParent: () => includeInactive(familyId),
      checkAccess: (owner, privacy) =>
          _check(owner, childId, familyId, privacy),
      fetch: () => _loadOnline(childId, familyId),
    );
  }

  Future<Map<String, dynamic>> _loadOnline(
    String childId,
    String familyId,
  ) async {
    final owner = client.auth.currentUser?.id,
        privacy = store?.privacyGeneration;
    if (owner == null) throw StateError('请先登录');
    await _check(owner, childId, familyId, privacy);
    final parent = includeInactive(familyId);
    final snapshot = await client
        .rpc<Map<String, dynamic>>(
          'economy_snapshot',
          params: {
            'target_child_id': childId,
            'target_family_id': familyId,
            'include_inactive': parent,
          },
        )
        .timeout(const Duration(seconds: 15));
    await _check(owner, childId, familyId, privacy);
    if (parent != includeInactive(familyId)) throw StateError('显示范围已变化，请刷新');
    final overview = snapshot['overview'];
    if (overview is! Map<String, dynamic> || overview['child_id'] != childId) {
      throw const FormatException('钱包归属不匹配');
    }
    const sections = ['rewards', 'redemptions', 'pending', 'ledger'];
    final receipts = snapshot['pages'];
    if (receipts is! Map ||
        sections.any((s) => receipts[s] is! Map<String, dynamic>)) {
      throw const FormatException('奖励或账本记录不完整');
    }
    final pages = [
      for (final section in sections)
        EconomyPage.fromJson(
          receipts[section] as Map<String, dynamic>,
          owner: owner,
          child: childId,
          family: familyId,
          section: section,
          includeInactive: parent,
        ),
    ];
    if (pages.any((page) => page.familyToday != pages.first.familyToday)) {
      throw const FormatException('家庭日期已变化，请刷新奖励记录');
    }
    if (pages.any(
      (page) => page.familyTimezone != pages.first.familyTimezone,
    )) {
      throw const FormatException('家庭时区已变化，请刷新奖励记录');
    }
    final fetchedAt = pages.first.fetchedAt;
    if (fetchedAt == null ||
        DateTime.tryParse(fetchedAt) == null ||
        pages.any((page) => page.fetchedAt != fetchedAt)) {
      throw const FormatException('奖励记录的读取时间不一致，请刷新');
    }
    return {
      'fetched_at': fetchedAt,
      'family_timezone': pages.first.familyTimezone,
      'overview': overview,
      for (var i = 0; i < sections.length; i++) sections[i]: pages[i].items,
      'cursors': {
        for (var i = 0; i < sections.length; i++)
          sections[i]: pages[i].nextCursor,
      },
      'page_days': {
        for (var i = 0; i < sections.length; i++)
          sections[i]: pages[i].familyToday,
      },
    };
  }

  @override
  Future<void> saveReward(
    String familyId,
    Map<String, dynamic> config, {
    String? rewardId,
  }) => snapshots.change(
    () => client.rpc<void>(
      'save_reward',
      params: {
        'target_family_id': familyId,
        'config': config,
        'target_reward_id': rewardId,
      },
    ),
  );
  @override
  Future<void> request(
    String childId,
    String rewardId,
    String key,
    int version,
  ) => snapshots.change(
    () => client.rpc<void>(
      'request_reward',
      params: {
        'target_child_id': childId,
        'target_reward_id': rewardId,
        'command_id': key,
        'expected_version': version,
      },
    ),
  );
  @override
  Future<void> transition(String id, String operation, String reason) =>
      snapshots.change(
        () => client.rpc<void>(
          'transition_redemption',
          params: {
            'target_redemption_id': id,
            'operation': operation,
            'reason': reason,
          },
        ),
      );
  @override
  Future<void> adjust(String childId, Map<String, dynamic> command) =>
      snapshots.change(
        () => client.rpc<void>(
          'adjust_wallet',
          params: {'target_child_id': childId, ...command},
        ),
      );
  @override
  Future<void> limit(String childId, int limit) => snapshots.change(
    () => client.rpc<void>(
      'set_daily_coin_limit',
      params: {'target_child_id': childId, 'daily_limit': limit},
    ),
  );
  @override
  Future<void> decide(String id, bool approve, String reason) =>
      snapshots.change(
        () => client.rpc<void>(
          'decide_pending_coins',
          params: {'target_award_id': id, 'approve': approve, 'reason': reason},
        ),
      );
}

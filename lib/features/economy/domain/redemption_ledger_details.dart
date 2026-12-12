class UncachedLedgerEntry implements Exception {
  const UncachedLedgerEntry();
}

const redemptionLedgerSources = {
  'redemption_freeze',
  'redemption_refund',
  'redemption_spend',
};

class RedemptionLedgerDetails {
  const RedemptionLedgerDetails._(
    this.entry,
    this.redemption,
    this.timezone,
    this.cachedAt,
  );
  final Map<String, dynamic> entry;
  final Map<String, dynamic>? redemption;
  final String? timezone, cachedAt;

  factory RedemptionLedgerDetails.fromRows({
    required Map<String, dynamic> entry,
    required Map<String, dynamic>? redemption,
    required String entryId,
    required String child,
    required String? sourceId,
    required String? timezone,
    String? cachedAt,
  }) {
    bool timestamp(dynamic value) =>
        value is String && DateTime.tryParse(value) != null;
    if (entry['id'] != entryId ||
        entry['child_id'] != child ||
        !redemptionLedgerSources.contains(entry['source_type']) ||
        entry['asset_type'] != 'coin' ||
        entry['amount'] is! int ||
        entry['frozen_delta'] is! int ||
        entry['reward_title'] != null && entry['reward_title'] is! String ||
        !timestamp(entry['created_at']) ||
        sourceId != null && sourceId != entry['source_id']) {
      throw const FormatException('兑换流水归属或格式不正确');
    }
    if (redemption != null &&
        (redemption['id'] is! String ||
            redemption['id'] != entry['source_id'] ||
            redemption['child_id'] != child ||
            redemption['frozen_amount'] is! int ||
            redemption['reward_title'] != null &&
                redemption['reward_title'] is! String ||
            !redemptionLabels.containsKey(redemption['status']) ||
            !timestamp(redemption['created_at']))) {
      throw const FormatException('兑换申请与流水不匹配');
    }
    return RedemptionLedgerDetails._(entry, redemption, timezone, cachedAt);
  }
}

const redemptionLabels = {
  'requested': '待审批',
  'approved': '待履约',
  'rejected': '已拒绝',
  'fulfilled': '已兑现',
  'cancelled': '已取消',
  'expired': '已过期退款',
};

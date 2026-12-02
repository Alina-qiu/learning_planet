class ReviewRewardStatement {
  const ReviewRewardStatement._(
    this.entry,
    this.task,
    this.totals,
    this.items,
    this.timezone,
  );
  final Map<String, dynamic> entry, task;
  final Map<String, int> totals;
  final List<Map<String, dynamic>> items;
  final String timezone;

  bool get hasMissingItems {
    if (items.isEmpty) return true;
    if (items.last['sequence'] != items.length) return true;
    if (task['review_reward_policy'] == 1) return false;
    int recorded(String key) =>
        items.fold(0, (sum, item) => sum + (item[key] as int));
    return recorded('reward_coins') < totals['earned_coins']! ||
        recorded('reward_xp') < totals['earned_xp']!;
  }

  factory ReviewRewardStatement.fromJson(
    Map<String, dynamic> data, {
    required String owner,
    required String child,
    required String family,
    required String entryId,
    required String taskId,
  }) {
    final entry = data['entry'],
        task = data['task'],
        totals = data['totals'],
        items = data['items'];
    if (data['owner_id'] != owner ||
        data['child_id'] != child ||
        data['family_id'] != family ||
        data['family_timezone'] is! String ||
        task is! Map ||
        task['id'] != taskId ||
        task['title'] is! String ||
        task['due_date'] is! String ||
        DateTime.tryParse(task['due_date'] as String) == null ||
        ![1, 2].contains(task['review_reward_policy']) ||
        entry is! Map ||
        entry['id'] != entryId ||
        !['coin', 'xp'].contains(entry['asset_type']) ||
        !_amount(entry['amount']) ||
        !(entry['source_type'] == 'task_completion' &&
                entry['source_id'] == taskId ||
            entry['source_type'] == 'coin_approval' &&
                entry['asset_type'] == 'coin' &&
                entry['source_id'] is String &&
                (entry['source_id'] as String).isNotEmpty)) {
      throw const FormatException('复习奖励记录范围或格式不正确');
    }
    const fields = [
      'earned_coins',
      'earned_xp',
      'credited_coins',
      'credited_xp',
      'pending_coins',
      'rejected_coins',
    ];
    if (totals is! Map ||
        fields.any((key) => !_amount(totals[key])) ||
        items is! List) {
      throw const FormatException('复习奖励汇总格式不正确');
    }
    final retained = <Map<String, dynamic>>[];
    var lastSequence = 0;
    for (final item in items) {
      if (item is! Map ||
          item['sequence'] is! int ||
          (item['sequence'] as int) <= lastSequence ||
          item['prompt'] != null && item['prompt'] is! String ||
          item['result'] != null && item['result'] is! bool ||
          (task['review_reward_policy'] == 2
              ? !_amount(item['reward_coins']) || !_amount(item['reward_xp'])
              : item['reward_coins'] != null || item['reward_xp'] != null)) {
        throw const FormatException('逐题奖励记录格式不正确');
      }
      lastSequence = item['sequence'] as int;
      retained.add(Map<String, dynamic>.from(item));
    }
    return ReviewRewardStatement._(
      Map<String, dynamic>.from(entry),
      Map<String, dynamic>.from(task),
      {for (final key in fields) key: totals[key] as int},
      retained,
      data['family_timezone'] as String,
    );
  }

  static bool _amount(dynamic value) => value is int && value >= 0;
}

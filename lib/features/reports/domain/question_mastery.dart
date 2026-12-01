class QuestionMastery {
  const QuestionMastery._({
    required this.total,
    required this.unmastered,
    required this.practicing,
    required this.due,
    required this.mastered,
    required this.masteredDuringPeriod,
  });

  final int total, unmastered, practicing, due, mastered, masteredDuringPeriod;

  factory QuestionMastery.fromJson(Object? value, Object? today) {
    if (value is! Map ||
        value['version'] != 'mastery-v1' ||
        today is! String ||
        value['as_of_date'] != today) {
      throw const FormatException('错题掌握统计的日期或版本无效');
    }
    final current = value['current'], period = value['period'];
    if (current is! Map || period is! Map) {
      throw const FormatException('缺少错题掌握统计');
    }
    final result = QuestionMastery._(
      total: _count(current['total']),
      unmastered: _count(current['unmastered']),
      practicing: _count(current['practicing']),
      due: _count(current['review_due']),
      mastered: _count(current['mastered']),
      masteredDuringPeriod: _count(period['mastered_questions']),
    );
    if (result.total !=
        result.unmastered + result.practicing + result.due + result.mastered) {
      throw const FormatException('错题掌握统计与题库总数不符');
    }
    return result;
  }

  static int _count(Object? value) {
    if (value is int && value >= 0) return value;
    throw const FormatException('错题数无效');
  }
}

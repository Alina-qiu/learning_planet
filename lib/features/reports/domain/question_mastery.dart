typedef MasteryCounts = ({
  int total,
  int unmastered,
  int practicing,
  int due,
  int mastered,
});
typedef KnowledgePointMastery = ({
  String subject,
  String point,
  MasteryCounts counts,
});

class QuestionMastery {
  const QuestionMastery._(this.current, this.masteredDuringPeriod, this.points);

  final MasteryCounts current;
  final int masteredDuringPeriod;
  final List<KnowledgePointMastery> points;

  factory QuestionMastery.fromJson(
    Object? value,
    Object? today, {
    Object? byPoint,
  }) {
    if (value is! Map ||
        value['version'] != 'mastery-v1' ||
        today is! String ||
        value['as_of_date'] != today) {
      throw const FormatException('错题掌握统计的日期或版本无效');
    }
    final period = value['period'];
    if (period is! Map) throw const FormatException('缺少错题掌握统计');
    final current = _counts(value['current']);
    return QuestionMastery._(
      current,
      _count(period['mastered_questions']),
      byPoint == null ? const [] : _points(byPoint, today, current),
    );
  }

  static int _count(Object? value) {
    if (value is int && value >= 0) return value;
    throw const FormatException('错题数无效');
  }

  static MasteryCounts _counts(Object? value) {
    if (value is! Map) throw const FormatException('缺少错题掌握统计');
    final counts = (
      total: _count(value['total']),
      unmastered: _count(value['unmastered']),
      practicing: _count(value['practicing']),
      due: _count(value['review_due']),
      mastered: _count(value['mastered']),
    );
    if (counts.total !=
        counts.unmastered + counts.practicing + counts.due + counts.mastered) {
      throw const FormatException('错题掌握统计与题库总数不符');
    }
    return counts;
  }

  static List<KnowledgePointMastery> _points(
    Object value,
    String today,
    MasteryCounts current,
  ) {
    if (value is! Map ||
        value['version'] != 'knowledge-mastery-v1' ||
        value['as_of_date'] != today ||
        value['points'] is! List) {
      throw const FormatException('知识点掌握统计的日期或版本无效');
    }
    final points = <KnowledgePointMastery>[];
    final seen = <(String, String)>{};
    for (final row in value['points'] as List) {
      if (row is! Map ||
          row['subject'] is! String ||
          row['knowledge_point'] is! String) {
        throw const FormatException('知识点分组无效');
      }
      final subject = row['subject'] as String,
          point = row['knowledge_point'] as String;
      final counts = _counts(row);
      if (counts.total == 0 || !seen.add((subject, point))) {
        throw const FormatException('知识点分组为空或重复');
      }
      points.add((subject: subject, point: point, counts: counts));
    }
    int sum(int Function(MasteryCounts) count) =>
        points.fold(0, (total, point) => total + count(point.counts));
    if (sum((c) => c.mastered) != current.mastered ||
        sum((c) => c.due) != current.due ||
        sum((c) => c.practicing) != current.practicing ||
        sum((c) => c.unmastered) != current.unmastered) {
      throw const FormatException('各知识点的掌握统计与当前题库不符');
    }
    return List.unmodifiable(points);
  }
}

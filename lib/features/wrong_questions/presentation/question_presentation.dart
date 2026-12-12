import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:timezone/timezone.dart' as tz;

import '../../../core/time/family_time_zones.dart';
import '../../auth_family/application/family_providers.dart';
import '../../auth_family/presentation/child_profile_fields.dart'
    show textbookSubjects;

const questionMasteryLabels = {
  'unmastered': '未掌握',
  'practicing': '练习中',
  'review_due': '待复习',
  'mastered': '已掌握',
};

String questionSubjectLabel(Object? value) =>
    textbookSubjects[value] ?? '学科待确认';
String questionMasteryLabel(Object? value) =>
    questionMasteryLabels[value] ?? '状态待确认';

final reviewLocationProvider = Provider.autoDispose
    .family<tz.Location?, String>((ref, familyId) {
      final zone = ref.watch(
        familiesProvider.select(
          (families) => families.valueOrNull
              ?.where((f) => f.id == familyId)
              .firstOrNull
              ?.timezone,
        ),
      );
      if (zone == null) return null;
      ensureFamilyTimeZones();
      try {
        return tz.getLocation(zone);
      } on tz.LocationNotFoundException {
        return null;
      }
    });

final _reviewTimeFormat = DateFormat('yyyy-MM-dd HH:mm');

String questionReviewTime(
  Map<String, dynamic> question,
  tz.Location? location,
) {
  if (question['archived'] == true) return '已归档，暂停复习';
  final value = question['review_due_at'];
  if (value == null) return '暂无安排';
  final instant = value is String ? DateTime.tryParse(value) : null;
  if (instant == null || !instant.isUtc) return '复习时间待确认';
  if (location == null) return '家庭时区待确认';
  final local = tz.TZDateTime.from(instant, location);
  return '${_reviewTimeFormat.format(local)}（家庭时间）';
}
